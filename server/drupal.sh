# Deploy of a Drupal website. Runs on the server as the website's user:
# bin/deploy sends it after common.sh and the DEPLOY_* variables, and calls
# main. Everything stays inside functions so that bash has read the whole
# script before a command could read from the same input.
#
# bin/deploy runs it twice on each website. With DEPLOY_PHASE=check it
# fetches the commit and runs the checks that need no change, on every
# website before the first one changes; with DEPLOY_PHASE=deploy it runs the
# quick ones again and deploys.
#
# The checkout is updated in place. A failed deploy leaves the site in
# maintenance mode (where that is on) and names the failed step. Two marks in
# .git/ remember what a run cannot see from the files:
#   deploy-new         cloned by a deploy, Drupal not installed yet
#   deploy-unfinished  a deploy began to change the checkout and did not
#                      finish: the next one forces its checkout
# In ~/.deploy, <name>.revision says what runs and <name>.history lists the
# deploys (see record_deploy); <name>.config-status keeps the configuration
# that differed from the export when the last deploy ended.

drush() {
  limit drush vendor/bin/drush "$@"
}

# Drupal write-protects each site folder (a folder of sites/ with a
# settings.php) and its settings files. git and Composer write there during
# a deploy, so the deploy lifts the protection for that time, like
# "chmod u+w" before and "chmod a-w" after, and sets it again also when it
# stops with an error. $1 is u+w or a-w.
site_permissions() {
  local sites="$HOME/$DEPLOY_PATH/$DEPLOY_DOCROOT/sites" folder file
  for folder in "$sites"/*/; do
    folder=${folder%/}
    # Also a folder whose settings.php the commit adds (the server's own was
    # moved away): git has to write it.
    [ -f "$folder/settings.php" ] || { [ "$1" = u+w ] &&
      git -C "$HOME/$DEPLOY_PATH" cat-file -e "$DEPLOY_SHA:$DEPLOY_DOCROOT/sites/${folder##*/}/settings.php" 2>/dev/null; } ||
      continue
    if [ "$1" = u+w ]; then
      chmod u+w "$folder"
    fi
    for file in settings.php settings.local.php services.yml; do
      if [ -f "$folder/$file" ]; then
        chmod "$1" "$folder/$file"
      fi
    done
    if [ "$1" = a-w ]; then
      chmod a-w "$folder"
    fi
  done
}

# Runs when the deploy ends, also after an error (see on_exit), with the
# exit code: write protection again, and the record of a deploy that changed
# something.
after_release() {
  local runs=0
  if [ "${DEPLOY_UNPROTECTED:-0}" = 1 ]; then
    site_permissions a-w
  fi
  if [ "${DEPLOY_CHANGED:-0}" = 1 ]; then
    # A deploy of the running commit that stopped before its checkout
    # leaves the record of the deploy that brought it.
    if [ "${DEPLOY_CHECKED_OUT:-0}" = 1 ] &&
      [ "$(git -C "$HOME/$DEPLOY_PATH" rev-parse --verify -q HEAD 2>/dev/null)" = "$DEPLOY_SHA" ]; then
      runs=1
    fi
    record_deploy "$1" "$runs"
  fi
}

# The folder of the database dumps, readable by this user only, and the
# start of the dumps' names: two checkouts of one user keep apart.
dumps_dir() {
  mkdir -p "$HOME/db-dumps"
  chmod 700 "$HOME/db-dumps"
  echo "$HOME/db-dumps"
}
dump_prefix() {
  echo "$DEPLOY_ENVIRONMENT-${DEPLOY_PATH//\//-}"
}

# Maintenance mode on where set (not with $1 = no-maintenance), then a
# database dump, checked before it counts. When the dump fails before the
# checkout, the site stays as it was: maintenance mode goes off again,
# unless a failed deploy had left it on.
before_changes() {
  local dumps name problem was_on=1
  DEPLOY_CHANGED=1
  if [ "$DEPLOY_MAINTENANCE" = 1 ] && [ "${1:-}" != no-maintenance ]; then
    step "Maintenance mode on"
    if [ "$(drush state:get system.maintenance_mode 2>/dev/null || true)" != 1 ]; then
      was_on=0
    fi
    drush maint:set 1
  fi
  step "Database dump"
  dumps=$(dumps_dir)
  name="$(dump_prefix)-$(date -u +%Y%m%dT%H%M%SZ)-${DEPLOY_SHA:0:7}.sql"
  # Written under a temporary name: a dump cut off (a full disk) never
  # counts as one, also not when old dumps are pruned.
  rm -f "$dumps/.partial-$(dump_prefix)-"*
  if ! limit dump vendor/bin/drush sql:dump --gzip --result-file="$dumps/.partial-$name"; then
    rm -f "$dumps/.partial-$name.gz"
    dump_failed "$was_on" "The database dump failed."
  fi
  problem=$(dump_problem "$dumps/.partial-$name.gz")
  # Before an import, a database that holds next to nothing (an import that
  # was cut off) has nothing to keep.
  if [ "$DEPLOY_RESTORE_DUMP" = 1 ] && [[ $problem == "it has "*" bytes only" ]]; then
    echo "::warning::The dump of the database before the import is near empty ($problem): the database held next to nothing. The import goes on."
    problem=""
  fi
  if [ -n "$problem" ]; then
    rm -f "$dumps/.partial-$name.gz"
    dump_failed "$was_on" "The database dump is not usable: $problem."
  fi
  mv "$dumps/.partial-$name.gz" "$dumps/$name.gz"
  DEPLOY_DUMP_NAME="$name.gz"
  echo "~/db-dumps/$name.gz, $(du -h "$dumps/$name.gz" | cut -f1)."
}

# Stops after a failed dump. Before the checkout, nothing was changed, and
# $1 = 0 lifts the maintenance mode that this deploy set. $2 the message.
dump_failed() {
  if [ "${DEPLOY_CHECKED_OUT:-0}" = 1 ]; then
    fail "$2 The checkout is at ${DEPLOY_SHA:0:7}, the database as it was."
  fi
  if [ "$1" = 0 ]; then
    drush maint:set 0 || true
    fail "$2 Nothing was changed: maintenance mode is off again."
  fi
  fail "$2 Nothing was changed."
}

# Prints what is wrong with the gzipped dump $1, nothing when it is fine:
# gzip reads it to its end, it is not near empty, and a dump of mysqldump
# (MySQL, MariaDB) or pg_dump ends with the line they write last. A dump
# without their first comment lines (comments switched off) is taken as it
# is.
dump_problem() {
  local file=$1 size first last
  size=$(wc -c <"$file" | tr -d ' ')
  if [ "$size" -lt 1024 ]; then
    echo "it has $size bytes only"
    return 0
  fi
  # pg_dump ends with comment lines, an empty one and (since 17.6)
  # \unrestrict after its last word.
  if ! last=$(gzip -dc -- "$file" | tail -n 8); then
    echo "gzip cannot read it to its end"
    return 0
  fi
  first=$(gzip -dc -- "$file" 2>/dev/null | head -n 8 || true)
  case "$first" in
    *"MySQL dump"* | *"MariaDB dump"*)
      grep -q '^-- Dump completed' <<<"$last" || echo "it lacks the last line of mysqldump (-- Dump completed): it was cut off"
      ;;
    *"PostgreSQL database dump"*)
      grep -q '^-- PostgreSQL database dump complete' <<<"$last" || echo "it lacks the last line of pg_dump: it was cut off"
      ;;
  esac
}

# The first fields of the lines of $1, the first five joined, with how many
# there are in all.
summary() {
  local count
  count=$(grep -c . <<<"$1" || true)
  printf '%s' "$(cut -f1 <<<"$1" | head -n 5 | paste -sd ',' - | sed 's/,/, /g')"
  if [ "$count" -gt 5 ]; then
    printf ' and %s more' "$((count - 5))"
  fi
}

# Before any change: whether this server's PHP and its extensions meet what
# the commit's composer.json and the packages of its composer.lock require
# (composer check-platform-reqs reads the lock file where it finds no
# vendor/). A new PHP requirement shows here rather than in the middle of
# composer install.
check_platform() {
  local tmp="$HOME/.deploy/platform"
  local -a args=(check-platform-reqs --no-interaction --no-plugins)
  if [ "$DEPLOY_COMPOSER_DEV" != 1 ]; then
    args+=(--no-dev)
  fi
  rm -rf "$tmp"
  mkdir -p "$tmp"
  git show "$DEPLOY_SHA:composer.json" >"$tmp/composer.json"
  # bin/deploy has refused a commit without composer.lock.
  git show "$DEPLOY_SHA:composer.lock" >"$tmp/composer.lock"
  local output code=0
  output=$(cd "$tmp" && limit composer composer "${args[@]}" 2>&1) || code=$?
  rm -rf "$tmp"
  if [ "$code" != 0 ]; then
    # The requirements that are met stay out: a list of 30 lines hides the
    # one that matters.
    grep -vE '[[:space:]]success([[:space:]]|$)|^No vendor dir present' <<<"$output" || true
    fail "PHP on this server does not meet what $short requires (above): set the PHP version or add the extensions at the hoster first. Nothing was changed."
  fi
  local version
  version=$(sed -n 's/^php[[:space:]]\{1,\}\([^[:space:]]\{1,\}\).*/\1/p' <<<"$output" | head -n 1)
  echo "PHP${version:+ $version} and its extensions meet what composer.lock requires."
}

# The configuration that differs between the database and the export in
# the checkout: "name<TAB>state" lines, sorted. Fails when Drush cannot
# tell.
config_status() {
  local output
  output=$(drush config:status --format=tsv --fields=name,state 2>/dev/null) || return 1
  printf '%s\n' "$output" | grep -v '^[[:space:]]*$' | LC_ALL=C sort || true
}

# Before any change: configuration that was changed on the site since the
# last deploy, which drush deploy would overwrite. It differs from the
# export of the running commit, and did not differ when the last deploy
# ended (~/.deploy/<name>.config-status): Drupal's own changes during a
# deploy, such as translations of configuration from locale:update, do not
# count. config_changes says whether it stops the deploy or warns.
check_config_changes() {
  local now known="" changed file
  file="$HOME/.deploy/$(record_name).config-status"
  if ! now=$(config_status); then
    echo "::warning::drush config:status failed on ~/$DEPLOY_PATH: configuration changed on the site was not checked."
    return 0
  fi
  if [ -f "$file" ]; then
    known=$(cat "$file")
  fi
  changed=$(LC_ALL=C comm -13 <(printf '%s\n' "$known") <(printf '%s\n' "$now") | grep -v '^$' || true)
  if [ -z "$changed" ]; then
    echo "No configuration was changed on the site since the last deploy."
    return 0
  fi
  echo "Changed on the site since the last deploy:"
  printf '%s\n' "$changed" | head -n 30
  if [ "$DEPLOY_CONFIG_CHANGES" = stop ]; then
    fail "Configuration was changed on the site since the last deploy, and drush deploy would overwrite it: $(summary "$changed"). Export it into the project, or set config_changes to warn. Nothing was changed."
  fi
  echo "::warning::Configuration was changed on ~/$DEPLOY_PATH since the last deploy; drush deploy overwrites it: $(summary "$changed")."
}

# The titles of the errors in Drupal's status report, sorted. Fails when
# Drush cannot tell.
status_errors() {
  local output
  output=$(drush core:requirements --severity=2 --field=title --format=list 2>/dev/null) || return 1
  printf '%s\n' "$output" | grep -v '^[[:space:]]*$' | LC_ALL=C sort -u || true
}

# The ID of the newest entry of Drupal's database log: 0 when the log is
# empty, nothing when it is off (no dblog).
newest_log_id() {
  local id
  id=$(drush watchdog:show --count=1 --fields=wid --format=list 2>/dev/null) || return 0
  id=$(head -n 1 <<<"$id")
  if [[ $id =~ ^[0-9]+$ ]]; then
    echo "$id"
  else
    echo 0
  fi
}

# Before the changes, for the checks after the deploy: the errors of the
# status report and the newest log entry.
drupal_baseline() {
  if [ "$DEPLOY_STATUS_REPORT" != ignore ]; then
    if status_before=$(status_errors); then
      status_known=1
    else
      status_before=""
    fi
  fi
  log_mark=$(newest_log_id)
}

# After the deploy: the configuration that differs from the export now
# (kept for the next deploy's check), errors logged since the deploy began,
# development modules that are on, and errors of the status report that it
# did not have before: status_report: stop fails the deploy then (the site
# runs the new code), warn warns.
checks_after() {
  local file after new logged modules dev
  if [ "$DEPLOY_CONFIG_CHANGES" != ignore ]; then
    file="$HOME/.deploy/$(record_name).config-status"
    if config_status >"$file.new"; then
      mv -f "$file.new" "$file"
    else
      rm -f "$file.new"
    fi
  fi
  if [ -n "$log_mark" ]; then
    # Error, Critical and Alert by their numbers: Drush gives the names in
    # the site's language. (Emergency, 0, Drupal itself does not log.)
    logged=$(for level in 1 2 3; do
      drush watchdog:show --severity="$level" --count=100 --fields=wid,type,message --format=tsv 2>/dev/null || true
    done | awk -F'\t' -v mark="$log_mark" '$1 + 0 > mark + 0' | LC_ALL=C sort -n || true)
    if [ -n "$logged" ]; then
      printf '%s\n' "$logged" | cut -c1-300 | head -n 20
      local count
      count=$(grep -c . <<<"$logged")
      echo "::warning::$count $([ "$count" = 1 ] && echo "error was" || echo "errors were") logged on ~/$DEPLOY_PATH during the deploy (above; drush watchdog:show --severity=Error, also Critical and Alert)."
    else
      echo "No errors were logged during the deploy."
    fi
  fi
  if [ -n "$DEPLOY_DEV_MODULES" ]; then
    modules=$(drush pm:list --status=enabled --type=module --field=name 2>/dev/null || true)
    dev=$(LC_ALL=C comm -12 <(tr ' ' '\n' <<<"$DEPLOY_DEV_MODULES" | grep -v '^$' | LC_ALL=C sort -u) \
      <(printf '%s\n' "$modules" | LC_ALL=C sort -u) || true)
    if [ -n "$dev" ]; then
      echo "::warning::Development modules are on in $DEPLOY_ENVIRONMENT (~/$DEPLOY_PATH): $(summary "$dev"). Keep them out of this environment, such as with Config Split."
    fi
  fi
  [ "$DEPLOY_STATUS_REPORT" != ignore ] || return 0
  if ! after=$(status_errors); then
    echo "::warning::drush core:requirements failed on ~/$DEPLOY_PATH: the status report was not checked."
    return 0
  fi
  new=$(LC_ALL=C comm -13 <(printf '%s\n' "$status_before") <(printf '%s\n' "$after") | grep -v '^$' || true)
  if [ -z "$new" ]; then
    echo "Drupal's status report has no new errors."
    return 0
  fi
  if [ "$status_known" = 1 ] && [ "$DEPLOY_STATUS_REPORT" = stop ]; then
    fail "Drupal's status report on ~/$DEPLOY_PATH has errors it did not have before the deploy: $(summary "$new"). The site runs $short: see /admin/reports/status."
  fi
  echo "::warning::Drupal's status report on ~/$DEPLOY_PATH has errors$([ "$status_known" = 1 ] && echo " it did not have before the deploy"): $(summary "$new")."
}

# For restore-dump: the dump to import, as the history names it, preferably
# the one taken when the website last left the commit it goes back to (the
# newest line whose from is that commit): the database as it was under
# that code. Else the one taken before the deploy that brought the running
# commit (the newest line whose commit runs now and whose from is another
# one). When the website runs the commit already, a rollback to it that
# failed (also during its import) leaves its dump for this one. Sets
# DEPLOY_RESTORE_FILE, or stops.
find_restore_dump() {
  local history found="" name from commit ended problem said
  history="$HOME/.deploy/$(record_name).history"
  if [ -z "$DEPLOY_FROM" ]; then
    fail "restore-dump: ~/$DEPLOY_PATH runs no commit yet: there is no deploy to undo. Nothing was changed."
  fi
  if [ "$DEPLOY_FROM" = "$DEPLOY_SHA" ]; then
    found=$(awk -F'\t' -v sha="$DEPLOY_SHA" '!/^#/ && NF >= 9 { last = $0 }
      END { split(last, f, "\t"); if (f[3] == "rollback" && f[5] == sha && f[4] != "ok" && f[9] != "") print f[9] "\t" f[4] }' \
      "$history" 2>/dev/null || true)
    [ -n "$found" ] ||
      fail "restore-dump: ~/$DEPLOY_PATH runs $short already: there is no deploy to undo. Nothing was changed."
    name=${found%%$'\t'*}
    ended=${found#*$'\t'}
    said="the dump of the last rollback to $short, which $ended"
  else
    found=$(awk -F'\t' -v sha="$DEPLOY_SHA" -v running="$DEPLOY_FROM" '
      !/^#/ && $8 != "" && $5 != $7 && $7 == sha { left = $8 "\t" $7 "\t" $5 }
      !/^#/ && $8 != "" && $5 != $7 && $5 == running { brought = $8 "\t" $7 "\t" $5 }
      END { if (left != "") print left; else if (brought != "") print brought }' "$history" 2>/dev/null || true)
    [ -n "$found" ] ||
      fail "restore-dump: ~/.deploy/$(record_name).history names no dump taken when ~/$DEPLOY_PATH left $short, nor one from before ${DEPLOY_FROM:0:7} was deployed. Restore one of ~/db-dumps by hand (drush sql:drop, then gzip -dc <dump> | drush sql:cli). Nothing was changed."
    IFS=$'\t' read -r name from commit <<<"$found"
    said="taken before ~/$DEPLOY_PATH went from ${from:0:7} to ${commit:0:7}"
  fi
  DEPLOY_RESTORE_FILE="$(dumps_dir)/$name"
  if [ ! -f "$DEPLOY_RESTORE_FILE" ]; then
    fail "restore-dump: ~/db-dumps/$name, $said, is gone (dumps_keep). Nothing was changed."
  fi
  if [ "$DEPLOY_PHASE" = check ]; then
    problem=$(dump_problem "$DEPLOY_RESTORE_FILE")
    if [ -n "$problem" ]; then
      fail "restore-dump: ~/db-dumps/$name is not usable: $problem. Nothing was changed."
    fi
    echo "restore-dump: imports ~/db-dumps/$name, $said, before drush deploy."
  fi
}

# The rollback's restore-dump: replaces the database with the dump from
# before the deploy that it undoes. What the database held until now is in
# this deploy's own dump.
restore_dump() {
  step "Restore ~/db-dumps/${DEPLOY_RESTORE_FILE##*/}"
  if [ -n "${DEPLOY_DUMP_NAME:-}" ]; then
    echo "The database until now is in ~/db-dumps/$DEPLOY_DUMP_NAME."
  fi
  # Recorded before the import: a rollback that stops during it leaves the
  # name for the next one (find_restore_dump).
  DEPLOY_RESTORED=${DEPLOY_RESTORE_FILE##*/}
  drush sql:drop --yes
  # Not sql:query --file: Drush unpacks a .sql.gz in place there, and the
  # dump would lose the name that the history and the removal of old dumps
  # know it by.
  gzip -dc "$DEPLOY_RESTORE_FILE" | limit dump vendor/bin/drush sql:cli
}

# Whether the database answers, also when Drupal fails to start:
# sql:query starts Drupal only as far as its settings.
database_answers() {
  drush sql:query 'SELECT 1' >/dev/null 2>&1
}

# Whether the database holds a Drupal site that fails to start: drush status
# fails while Drupal starts and throws (an empty database lets it pass), or
# Drupal's key_value table is there.
database_holds_drupal() {
  ! drush status --field=bootstrap >/dev/null 2>&1 ||
    drush sql:query 'SELECT 1 FROM key_value LIMIT 1' >/dev/null 2>&1
}

# How many tables the database holds; nothing when that cannot be told.
database_tables() {
  local query
  case "$(drush status --field=db-driver 2>/dev/null || true)" in
    mysql) query="SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = DATABASE()" ;;
    pgsql) query="SELECT COUNT(*) FROM information_schema.tables WHERE table_schema = current_schema()" ;;
    sqlite) query="SELECT COUNT(*) FROM sqlite_master WHERE type = 'table'" ;;
    *) return 0 ;;
  esac
  # Drush 13 ends the output with an empty line.
  drush sql:query "$query" 2>/dev/null | grep -E '^[0-9]+$' | tail -n 1 || true
}

# Whether Drupal of this checkout reaches its database.
drupal_installed() {
  [ -x vendor/bin/drush ] || return 1
  local bootstrap
  bootstrap=$(drush status --field=bootstrap 2>/dev/null) || return 1
  [[ $bootstrap == *Successful* ]]
}

# A new checkout in $1: an empty repository with both marks, moved into the
# folder in one step. The folder may exist, for example with a
# settings.local.php in it.
new_checkout() {
  local tmp="$HOME/.deploy/new-checkout"
  rm -rf "$tmp"
  git -c init.defaultBranch=main init --quiet "$tmp"
  touch "$tmp/.git/deploy-new" "$tmp/.git/deploy-unfinished"
  mkdir -p "$1"
  mv "$tmp/.git" "$1/.git"
  rmdir "$tmp"
}

# $1 quoted for sh: in single quotes, each ' as '\''. The two in variables:
# bash versions read quotes inside ${1//…} differently.
sh_quote() {
  local quote="'" escaped="'\\''"
  printf "'%s'" "${1//$quote/$escaped}"
}

# The command $1 of a job as cron runs it: in the checkout, in a login shell
# (the environment values of its profile reach it), with vendor/bin in PATH,
# like the deploy's commands. A job that starts while a deploy changes the
# checkout does nothing. Its output comes out only when it fails, so that
# cron's mail or log carries failures alone. The script's words hold no [ or
# * and match no file name: a hoster's cron shell may split the line and
# evaluate it again.
cron_command() {
  local script='cd "$1" || exit; test -e .git/deploy-unfinished && exit 0; PATH="$1/vendor/bin:$PATH"; output=$(eval "$2" 2>&1) && exit 0; code=$?; echo "$output"; echo "Exit code $code: $2"; exit "$code"'
  printf 'bash -lc %s cron %s %s' "$(sh_quote "$script")" "$(sh_quote "$HOME/$DEPLOY_PATH")" "$(sh_quote "$1")"
}

# Whether the file $1 is a web root's .htaccess that a deploy wrote: a line
# of it is a mark that names the action (helga-agentur/deploy up to v0.2.0)
# and the routing file (in conf/ up to v0.5.0, and in a rollback to a commit
# from before deploy/).
routing_written() {
  grep -qE '^# Written by helga-agentur/(drupal-)?deploy from (conf|deploy)/routing\.htaccess( |$)' "$1"
}

# Prints this user's crontab; nothing when there is none. Fails when it
# cannot be read.
read_crontab() {
  local errors="$HOME/.deploy/crontab-errors" code=0
  crontab -l 2>"$errors" || code=$?
  if [ "$code" != 0 ] && ! grep -qi 'no crontab' "$errors"; then
    cat "$errors" >&2
    rm -f "$errors"
    return 1
  fi
  rm -f "$errors"
}

# Prints the first lines of the web root's .htaccess for the port of the app
# (DEPLOY_APP_PORT): the mark, and outside a rollback to a commit with conf/
# also v0.5.0's, which v0.3.0 to v0.5.0 look for on any line: a rollback to
# one of their tags accepts the file then.
routing_head() {
  local files_dir=${DEPLOY_FILES:-deploy}
  echo "# Written by helga-agentur/drupal-deploy from $files_dir/routing.htaccess with port $DEPLOY_APP_PORT; changes are overwritten."
  if [ "$files_dir" != conf ]; then
    echo "# For v0.3.0 to v0.5.0: # Written by helga-agentur/drupal-deploy from conf/routing.htaccess"
  fi
}

# Reads this user's crontab for the jobs of deploy/crontab (DEPLOY_CRON,
# read by bin/deploy; in conf/ in a commit from before v0.6.0). Sets $cron_current to the crontab, $cron_kept to it
# without the lines between this checkout's marks, and $cron_work to 1 when
# there is something to write: jobs, or marked lines to remove. A project
# that never had jobs leaves the crontab untouched. Fails, with $1 at the
# end of the message, when the jobs cannot be written. The marks of v0.2.0
# name the action helga-agentur/deploy: they count as well.
cron_read() {
  local begin="# BEGIN helga-agentur/drupal-deploy: ~/$DEPLOY_PATH,"
  local end="# END helga-agentur/drupal-deploy: ~/$DEPLOY_PATH"
  local old_begin="# BEGIN helga-agentur/deploy: ~/$DEPLOY_PATH,"
  local old_end="# END helga-agentur/deploy: ~/$DEPLOY_PATH"
  cron_current="" cron_kept="" cron_work=0
  if [ -n "$DEPLOY_CRON" ]; then
    command -v crontab >/dev/null 2>&1 || fail "${DEPLOY_FILES:-deploy}/crontab has jobs, but this server has no crontab command. $1"
    cron_current=$(read_crontab) || fail "The crontab could not be read. $1"
  else
    command -v crontab >/dev/null 2>&1 || return 0
    cron_current=$(read_crontab 2>/dev/null) || return 0
  fi
  # A start mark without its end would take the lines after it along.
  cron_kept=$(awk -v begin="$begin" -v end="$end" -v old_begin="$old_begin" -v old_end="$old_end" '
    index($0, begin) == 1 || index($0, old_begin) == 1 { if (inside) { exit 2 } inside = 1; next }
    inside && ($0 == end || $0 == old_end) { inside = 0; next }
    !inside { print }
    END { if (inside) { exit 2 } }' <<<"$cron_current") ||
    fail "The crontab has a start mark of ~/$DEPLOY_PATH (\"# BEGIN helga-agentur/…: ~/$DEPLOY_PATH, …\") without its end (\"# END helga-agentur/…: ~/$DEPLOY_PATH\"): put it in order with crontab -e. $1"
  if [ -n "$DEPLOY_CRON" ] || [ "$cron_kept" != "$cron_current" ]; then
    cron_work=1
  fi
}

# Writes the jobs of deploy/crontab into this user's crontab, between two
# marks of this checkout. The rest of the crontab stays as it is, such as a
# SHELL line of the hoster and the jobs of another checkout. Without jobs,
# the marked lines go.
cron_jobs() {
  local new schedule command file="$HOME/.deploy/crontab"
  local cron_current cron_kept cron_work
  cron_read "The crontab is as it was."
  [ "$cron_work" = 1 ] || return 0
  step "Cron jobs"
  new=$cron_kept
  if [ -n "$DEPLOY_CRON" ]; then
    new+="${new:+$'\n'}# BEGIN helga-agentur/drupal-deploy: ~/$DEPLOY_PATH, from ${DEPLOY_FILES:-deploy}/crontab; each deploy overwrites these lines."$'\n'
    while IFS=$'\t' read -r schedule command; do
      [ -n "$schedule" ] || continue
      new+="$schedule $(cron_command "$command")"$'\n'
      echo "$schedule $command"
    done <<<"$DEPLOY_CRON"
    new+="# END helga-agentur/drupal-deploy: ~/$DEPLOY_PATH"
  else
    echo "${DEPLOY_FILES:-deploy}/crontab has no jobs any more: its lines leave the crontab."
  fi
  if [ "$new" = "$cron_current" ]; then
    echo "The crontab holds these jobs already."
    return
  fi
  printf '%s\n' "$new" >"$file"
  crontab "$file" || fail "crontab refused the new jobs; the crontab is as it was."
  rm -f "$file"
  echo "The crontab of $(id -un) is written."
}

# Stops when files that git does not know are where the commit puts its own:
# untracked and ignored ones (such as a settings.php that the former deploy
# scripts wrote), or a file or link where the commit needs a folder. git
# would replace them without asking. Compared with the index, so what an
# unfinished checkout wrote does not count. $1 = 1: the checkout is forced,
# so a file that holds the commit's content already may stay.
files_in_way() {
  local forced=$1 file part step in_way="" other linked list="$HOME/.deploy/changed"
  local -a steps
  local -A seen=() below_link=() reported=()
  git diff --cached -z --name-only --no-renames --diff-filter=D "$DEPLOY_SHA" >"$list" ||
    fail "git cannot compare the checkout with $short. This deploy changed nothing."
  while IFS= read -r -d '' file; do
    # The folders on the way first. Below a link that git tracks and the
    # commit turns into a folder, git replaces the link: nothing is in the
    # way there, also not what the link leads to.
    linked=0
    if [[ $file == */* ]]; then
      part=""
      IFS=/ read -r -a steps <<<"${file%/*}"
      for step in "${steps[@]}"; do
        part=${part:+$part/}$step
        if [ -z "${seen[$part]:-}" ]; then
          seen[$part]=1
          below_link[$part]=$linked
          if [ "$linked" = 0 ]; then
            if [ -L "$part" ] && [ "$(git ls-files -s -- "$part" | awk 'NR == 1 { print $1 }')" = 120000 ]; then
              below_link[$part]=1
            elif { [ -L "$part" ] || { [ -e "$part" ] && [ ! -d "$part" ]; }; } &&
              ! git cat-file -e ":$part" 2>/dev/null; then
              reported[$part]=1
              in_way+="  $part"$'\n'
            fi
          fi
        fi
        linked=${below_link[$part]}
      done
    fi
    [ "$linked" = 0 ] || continue
    if [ -d "$file" ] && [ ! -L "$file" ] && [ -n "$(git ls-files -- "$file/" | head -n 1)" ]; then
      # A tracked folder that the commit turns into a file or link: only
      # what git does not track in it is in the way.
      while IFS= read -r -d '' other; do
        in_way+="  $other"$'\n'
      done < <(git ls-files -z --others -- "$file/")
    elif [ -e "$file" ] || [ -L "$file" ]; then
      if ! { [ "$forced" = 1 ] && [ -f "$file" ] && [ ! -L "$file" ] &&
        [ "$(git hash-object -- "$file")" = "$(git rev-parse "$DEPLOY_SHA:$file")" ]; }; then
        in_way+="  $file"$'\n'
      fi
    fi
  done <"$list"
  # Where a folder replaced a file or link that git tracks, or a file or
  # link replaced a folder that git tracks (an unfinished deploy skips the
  # check for local changes), a forced checkout would remove what git does
  # not track.
  git diff-files -z --name-only >"$list" || fail "git cannot compare the checkout with $short. This deploy changed nothing."
  while IFS= read -r -d '' file; do
    if [[ $file == */* ]] && git cat-file -e "$DEPLOY_SHA:$file" 2>/dev/null; then
      part=""
      IFS=/ read -r -a steps <<<"${file%/*}"
      for step in "${steps[@]}"; do
        part=${part:+$part/}$step
        if { [ -L "$part" ] || { [ -e "$part" ] && [ ! -d "$part" ]; }; } && ! git cat-file -e ":$part" 2>/dev/null; then
          if [ -z "${reported[$part]:-}" ]; then
            reported[$part]=1
            in_way+="  $part"$'\n'
          fi
          break
        fi
      done
    fi
    if [ -d "$file" ] && [ ! -L "$file" ] && [ "$(git cat-file -t "$DEPLOY_SHA:$file" 2>/dev/null)" = blob ]; then
      while IFS= read -r -d '' other; do
        in_way+="  $other"$'\n'
      done < <(git ls-files -z --others -- "$file/")
    fi
  done <"$list"
  rm -f "$list"
  if [ -n "$in_way" ]; then
    printf '%s' "$in_way" | head -n 20 || true
    fail "Files that git does not track are where $short puts its own: move them away (secrets belong in settings.local.php). This deploy changed nothing."
  fi
}

main() {
  exec </dev/null
  set -euo pipefail
  trap on_exit EXIT

  local dir="$HOME/$DEPLOY_PATH"
  local docroot=$DEPLOY_DOCROOT
  local short=${DEPLOY_SHA:0:7}
  local installed=0 unfinished=0 adds_settings=0 restored=0
  # The files for the servers: deploy/, or conf/ in a commit from before it.
  local files_dir=${DEPLOY_FILES:-deploy}
  # For the checks after the deploy (drupal_baseline).
  local status_before="" status_known=0 log_mark=""

  cd "$HOME"
  lock
  DEPLOY_STARTED=$(utc_now)

  step "Fetch $DEPLOY_REF ($short)"
  if [ ! -d "$dir/.git" ]; then
    new_checkout "$dir"
  fi
  cd "$dir"
  # The history is the website user's alone, whatever the server's umask.
  chmod 700 .git
  if [ -f .git/deploy-unfinished ]; then
    unfinished=1
  fi
  if [ "$unfinished" = 0 ]; then
    local changes
    changes=$(git status --porcelain --untracked-files=no)
    if [ -n "$changes" ]; then
      echo "$changes"
      fail "The checkout in ~/$DEPLOY_PATH has local changes. Nothing was changed."
    fi
  fi
  # The commit that runs; none in a checkout where Drupal was never seen
  # installed.
  DEPLOY_FROM=""
  if [ ! -f .git/deploy-new ]; then
    DEPLOY_FROM=$(git rev-parse --verify -q HEAD || true)
  fi
  # Also when the commit is here: a fetch that was cut off can leave it
  # without all its files. The ref tells the next fetch what is here.
  limit fetch with_git_token git fetch --quiet --no-tags "$(remote_url)" "+$DEPLOY_SHA:refs/deploy/release"
  check_order "$DEPLOY_FROM" "~/$DEPLOY_PATH"
  # The upkeep that the fetch left out, without the token.
  git gc --auto --quiet 9>&- || true
  if [ "$unfinished" = 1 ] && [ ! -f .git/deploy-new ]; then
    echo "The last deploy did not finish: its checkout is forced."
  fi
  files_in_way "$unfinished"
  # A site that gets its tracked settings.php now cannot reach its database
  # before the checkout: the old one was moved away.
  if git diff --cached -z --name-only --no-renames --diff-filter=D "$DEPLOY_SHA" -- "$docroot/sites/*/settings.php" | grep -qz .; then
    adds_settings=1
  fi

  # A web root that leads into the checkout (a link from the time before the
  # project was decoupled) would get the routing in Drupal's own folder.
  local checkout_real webroot_real
  checkout_real=$(readlink -m "$dir")
  webroot_real=$(readlink -m "$HOME/$DEPLOY_WEBROOT")
  if [ "$DEPLOY_DECOUPLED" = 1 ] && { [ "$webroot_real" = "$checkout_real" ] || [[ $webroot_real == "$checkout_real"/* ]]; }; then
    fail "~/$DEPLOY_WEBROOT leads into the checkout: make it a folder of its own (the routing to the app goes there). Nothing was changed."
  fi
  if [ "$DEPLOY_DECOUPLED" = 1 ] && { [ -L "$HOME/$DEPLOY_WEBROOT" ] || [ -e "$HOME/$DEPLOY_WEBROOT" ]; } && [ ! -d "$HOME/$DEPLOY_WEBROOT" ]; then
    fail "~/$DEPLOY_WEBROOT is no folder (a file, or a link that leads nowhere): make it a folder of its own (the routing to the app goes there). Nothing was changed."
  fi
  if [ "$DEPLOY_DECOUPLED" = 1 ] && [ -e "$HOME/$DEPLOY_WEBROOT/.htaccess" ] &&
    ! routing_written "$HOME/$DEPLOY_WEBROOT/.htaccess"; then
    fail "~/$DEPLOY_WEBROOT/.htaccess was not written by a deploy: move it away (a password or other rules belong into $files_dir/routing.htaccess or the hoster's settings). Nothing was changed."
  fi
  if [ "$DEPLOY_DECOUPLED" = 1 ] && [ -e "$HOME/$DEPLOY_WEBROOT/cms" ] && [ ! -L "$HOME/$DEPLOY_WEBROOT/cms" ]; then
    fail "~/$DEPLOY_WEBROOT/cms exists and is not a link: move it away. Nothing was changed."
  fi

  # Whether the cron jobs can be written at the end; they are written once
  # the site is out of maintenance mode.
  local cron_current cron_kept cron_work
  cron_read "Nothing was changed."

  if drupal_installed; then
    installed=1
    # In the deploy pass: there, too, the checkout counts as new until now.
    if [ "$DEPLOY_PHASE" = deploy ]; then
      rm -f .git/deploy-new
    fi
  elif [ "$unfinished" = 0 ] && [ ! -f .git/deploy-new ] && [ "$adds_settings" = 0 ]; then
    # A deploy saw Drupal installed. When the database answers, or Drush
    # itself does not run (a new PHP version, a broken vendor/), the code
    # is broken and this commit may hold the fix: it goes on, and its dump
    # comes after Composer. Otherwise the database is down or the settings
    # are wrong. (A new checkout takes every commit until a deploy sees
    # Drupal installed: a fix may be needed to install it.)
    if ! database_answers && drush version >/dev/null 2>&1; then
      fail "Drush cannot reach Drupal's database; run drush status on the server. Nothing was changed."
    fi
    if [ "$DEPLOY_PHASE" = check ]; then
      echo "::warning::Drupal does not start with the code on ~/$DEPLOY_PATH. The deploy goes on; maintenance mode and the dump follow composer install."
    fi
  fi

  if [ "$DEPLOY_PHASE" = check ]; then
    step "Checks before any change"
    show_revision
    check_platform
    if [ -n "$DEPLOY_THEME" ]; then
      check_node "$DEPLOY_THEME"
    fi
    if [ -n "$DEPLOY_COMMANDS" ] && git cat-file -e "$DEPLOY_SHA:.nvmrc" 2>/dev/null; then
      check_node .
    fi
    if [ "$DEPLOY_CONFIG_CHANGES" = ignore ]; then
      :
    elif [ "$DEPLOY_RESTORE_DUMP" = 1 ]; then
      echo "Configuration changed on the site is not checked: restore-dump replaces the database."
    elif [ "$installed" = 1 ] && [ "$unfinished" = 0 ]; then
      check_config_changes
    else
      echo "Configuration changed on the site is not checked: $([ "$installed" = 1 ] && echo "the last deploy did not finish" || echo "Drupal does not start here")."
    fi
    if [ "$DEPLOY_RESTORE_DUMP" = 1 ]; then
      find_restore_dump
    fi
    echo "::endgroup::"
    echo "~/$DEPLOY_PATH is ready for $DEPLOY_REF ($short)."
    return 0
  fi

  if [ "$DEPLOY_RESTORE_DUMP" = 1 ]; then
    find_restore_dump
  fi
  if [ "$installed" = 1 ]; then
    drupal_baseline
    before_changes
  fi

  step "Checkout"
  DEPLOY_CHANGED=1
  touch .git/deploy-unfinished
  DEPLOY_UNPROTECTED=1
  site_permissions u+w
  if [ "$unfinished" = 1 ]; then
    git checkout --quiet --force --detach "$DEPLOY_SHA"
  else
    git checkout --quiet --detach "$DEPLOY_SHA"
  fi
  DEPLOY_CHECKED_OUT=1
  [ "$(git rev-parse HEAD)" = "$DEPLOY_SHA" ] || fail "The checkout did not reach $DEPLOY_SHA."
  # git can end a checkout with success and still leave a file it could not
  # replace.
  if [ -n "$(git status --porcelain --untracked-files=no)" ]; then
    git status --short --untracked-files=no
    fail "The checkout left files that differ from $short."
  fi

  step "Composer install"
  local composer_args=(install --no-interaction --no-progress --optimize-autoloader)
  if [ "$DEPLOY_COMPOSER_DEV" != 1 ]; then
    composer_args+=(--no-dev)
  fi
  COMPOSER_MEMORY_LIMIT=-1 limit composer with_composer_token composer "${composer_args[@]}"
  # Their last use: Drupal, npm and the commands run in this shell.
  unset DEPLOY_GITHUB_TOKEN DEPLOY_COMPOSER_TOKEN

  if [ "$installed" = 0 ]; then
    if drupal_installed; then
      # After a deploy that stopped halfway, the new code may reach the
      # database where the old one could not.
      installed=1
      rm -f .git/deploy-new
      drupal_baseline
      before_changes
    elif [ "$DEPLOY_RESTORE_DUMP" = 1 ] && [ ! -f .git/deploy-new ] && database_answers; then
      # The import may be what lets the site start again (a deploy that
      # stopped halfway through its update hooks): first the dump of the
      # database as it is, without maintenance mode, which a site that does
      # not start cannot take.
      before_changes no-maintenance
      restore_dump
      restored=1
      drupal_installed ||
        fail "Drupal does not start after the import of ~/db-dumps/$DEPLOY_RESTORED either; run drush status on the server."
      installed=1
      drupal_baseline
      if [ "$DEPLOY_MAINTENANCE" = 1 ]; then
        step "Maintenance mode on"
        drush maint:set 1
      fi
    elif [ -f .git/deploy-new ]; then
      # The checkout is complete. Each stop of a new checkout leaves the site
      # folder writable for the settings and the installer.
      rm -f .git/deploy-unfinished
      DEPLOY_UNPROTECTED=0
      # Installing over a database that holds a site would drop its tables:
      # only an empty database is reported as not installed.
      if ! drush version >/dev/null 2>&1; then
        fail "Drush does not run in the new checkout (the PHP version on the command line?); run vendor/bin/drush status on the server."
      fi
      local tables=""
      if database_answers; then
        if database_holds_drupal; then
          fail "The database holds a Drupal site, but Drupal does not start with this checkout; run drush status on the server."
        fi
        tables=$(database_tables)
        if [ "$tables" != 0 ]; then
          fail "The database holds ${tables:-an unknown number of} tables, but no Drupal site that starts here. Install only into an empty database (drush site:install drops every table in it): check the database in settings.local.php."
        fi
      fi
      if [ "$tables" = 0 ]; then
        fail "Drupal is not installed in this environment yet, and its database is empty. Install it once (see the README of helga-agentur/drupal-deploy), then run the deploy again."
      fi
      fail "Drush reaches no database here. A new site: put the database into settings.local.php and run the deploy again; it tells whether the database is empty and Drupal can be installed (see the README of helga-agentur/drupal-deploy). An installed one: check its database."
    else
      fail "Drupal does not start or cannot reach its database after composer install; run drush status on the server."
    fi
  fi

  if [ "$DEPLOY_RESTORE_DUMP" = 1 ] && [ "$restored" = 0 ]; then
    restore_dump
    # The imported log numbers its entries anew: errors count from here.
    log_mark=$(newest_log_id)
  fi

  step "drush deploy"
  limit drush_deploy vendor/bin/drush deploy --yes
  if [ "$DEPLOY_CONFIG_CHANGES" != ignore ]; then
    local left
    if left=$(config_status) && [ -n "$left" ]; then
      printf '%s\n' "$left" | head -n 30
      echo "::warning::After drush deploy, configuration on ~/$DEPLOY_PATH still differs from the export: $(summary "$left")."
    fi
  fi

  if [ "$DEPLOY_DECOUPLED" = 1 ]; then
    step "drush turbo-core:setup"
    drush turbo-core:setup
  fi

  local modules
  modules=$(drush pm:list --status=enabled --type=module --field=name)
  if grep -qx locale <<<"$modules"; then
    step "Interface translations"
    # localize.drupal.org being down must not keep the site in maintenance.
    if ! { drush locale:check && drush locale:update; }; then
      echo "::warning::The interface translations could not be updated. Run drush locale:check and locale:update later."
    fi
  fi
  if [ "$DEPLOY_DECOUPLED" = 1 ]; then
    step "Routing to the app"
    [ -f "$files_dir/routing.htaccess" ] || fail "$files_dir/routing.htaccess is missing."
    [ -n "$DEPLOY_APP_PORT" ] || fail "deploy.yml names no port of the app."
    local webroot="$HOME/$DEPLOY_WEBROOT"
    mkdir -p "$webroot"
    {
      routing_head
      sed "s#127\.0\.0\.1:3000#127.0.0.1:$DEPLOY_APP_PORT#g" "$files_dir/routing.htaccess"
    } >"$webroot/.htaccess.new"
    grep -q "127\.0\.0\.1:$DEPLOY_APP_PORT" "$webroot/.htaccess.new" ||
      fail "$files_dir/routing.htaccess has no proxy to 127.0.0.1:3000 whose port could be set."
    mv -f "$webroot/.htaccess.new" "$webroot/.htaccess"
    ln -sfn "$dir/$docroot" "$webroot/cms"
    echo "~/$DEPLOY_WEBROOT/.htaccess sends everything outside /cms to port $DEPLOY_APP_PORT."
  fi

  if [ -n "$DEPLOY_LINKS" ]; then
    step "Links"
    local link target
    while IFS=$'\t' read -r link target; do
      [ -n "$link" ] || continue
      [ -e "$dir/$target" ] || fail "$target is missing in the checkout."
      mkdir -p "$(dirname "$HOME/$link")"
      if [ -e "$HOME/$link" ] && [ ! -L "$HOME/$link" ]; then
        local keep="$link.before-deploy"
        if [ -e "$HOME/$keep" ] || [ -L "$HOME/$keep" ]; then
          keep+="-$(date -u +%Y%m%dT%H%M%SZ)"
        fi
        mv -T "$HOME/$link" "$HOME/$keep"
        echo "Kept the former ~/$link as ~/$keep."
      fi
      ln -sfn "$dir/$target" "$HOME/$link"
      echo "~/$link -> $target"
    done <<<"$DEPLOY_LINKS"
  fi

  if [ -n "$DEPLOY_THEME" ]; then
    step "Theme build"
    (
      cd "$DEPLOY_THEME"
      use_node .
      limit theme npm ci --no-audit --no-fund --include=dev
      limit theme npm run "$DEPLOY_THEME_SCRIPT"
    )
  fi

  if [ -n "$DEPLOY_COMMANDS" ]; then
    step "Project commands"
    load_node "$dir"
    local command
    while IFS= read -r command; do
      [ -n "$command" ] || continue
      echo "+ $command"
      # No input: the loop's lines would be read by a command that reads.
      PATH="$dir/vendor/bin:$PATH" limit commands bash -c "$command" </dev/null
    done <<<"$DEPLOY_COMMANDS"
  fi

  step "Write protection"
  site_permissions a-w
  DEPLOY_UNPROTECTED=0

  # Also when an earlier, failed deploy turned it on.
  if [ "$DEPLOY_MAINTENANCE" = 1 ]; then
    step "Maintenance mode off"
    drush maint:set 0
  fi
  step "Cache rebuild"
  drush cache:rebuild

  cron_jobs

  step "Old dumps"
  if [ "$unfinished" = 1 ]; then
    # Its dumps may hold a half-changed database: the dump from before the
    # failed deploy has to stay.
    echo "This deploy took up an unfinished one: every dump stays."
  elif [ "$DEPLOY_ROLLBACK" = 1 ]; then
    echo "A rollback removes no dump."
  else
    local keep=$DEPLOY_DUMPS_KEEP dumps
    dumps=$(dumps_dir)
    # The time stamp keeps a checkout "web" from matching "web-preview".
    find "$dumps" -maxdepth 1 -name "$(dump_prefix)-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z-*.sql.gz" -printf '%T@ %p\n' 2>/dev/null \
      | sort -rn | tail -n "+$((keep + 1))" | cut -d' ' -f2- | xargs -r rm -f --
    echo "Kept the newest $keep dumps of this checkout in ~/db-dumps."
  fi

  rm -f .git/deploy-unfinished
  step "Checks after the deploy"
  checks_after
  echo "::endgroup::"
  echo "Deployed $DEPLOY_REF ($short) to ~/$DEPLOY_PATH."
}
