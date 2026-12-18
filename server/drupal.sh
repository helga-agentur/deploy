# Deploy of a Drupal website. Runs on the server as the website's user:
# bin/deploy sends it after common.sh and the DEPLOY_* variables, and calls
# main. Everything but the assignment of constants stays inside functions so
# that bash has read the whole script before a command could read from the
# same input.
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
# and the ref refs/deploy/scaffold-from the commit for which Composer's
# scaffold wrote the files, until the copies that the new commit no longer
# maps are removed (see remove_stale_scaffold); a ref keeps the commit from
# git gc.
# In ~/.deploy, <name>.revision says what runs and <name>.history lists the
# deploys (see record_deploy); <name>.config-status keeps the configuration
# that differed from the export when the last deploy ended.

drush() {
  limit drush vendor/bin/drush "$@"
}

# Drupal's status report write-protects each site folder (a folder of
# sites/ with a settings.php) and in it settings.php, settings.local.php and
# services.yml. Composer's scaffold writes the site folder's files from
# assets/scaffold/ during a deploy, so the deploy lifts the protection for
# that time, like "chmod u+w" before and "chmod a-w" after, and sets it
# again also when it stops with an error. $1 is u+w or a-w.
site_permissions() {
  local sites="$HOME/$DEPLOY_PATH/$DEPLOY_DOCROOT/sites" folder file
  for folder in "$sites"/*/; do
    folder=${folder%/}
    [ -f "$folder/settings.php" ] || continue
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

# Stops after a failed dump. Before the checkout, nothing was changed but
# the files of ~/cnf, and $1 = 0 lifts the maintenance mode that this deploy
# set. $2 the message.
dump_failed() {
  local nothing="Nothing was changed"
  if [ "${DEPLOY_CHECKED_OUT:-0}" = 1 ]; then
    fail "$2 The checkout is at ${DEPLOY_SHA:0:7}, the database as it was."
  fi
  if [ -n "${DEPLOY_CNF_APPLIED:-}" ]; then
    nothing="Only $DEPLOY_CNF_APPLIED of ${DEPLOY_SHA:0:7} applies already"
  fi
  if [ "$1" = 0 ]; then
    drush maint:set 0 || true
    fail "$2 $nothing: maintenance mode is off again."
  fi
  fail "$2 $nothing."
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

# Before any change: whether this server's PHP and its extensions, with the
# ~/cnf/php.ini that the deploy writes, meet what the commit's composer.json
# and the packages of its composer.lock require (composer
# check-platform-reqs reads the lock file where it finds no vendor/). A new
# PHP requirement shows here rather than in the middle of composer install.
check_platform() {
  settle_php
  echo "PHP${DEPLOY_PHP_VERSION:+ $DEPLOY_PHP_VERSION} and its extensions meet what composer.lock requires."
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

# The files that Composer's scaffold writes from a file of the project in
# the commit $1, as "<path>\t<source>" per line, both below the checkout:
# the keys of extra.drupal-scaffold.file-mapping in its composer.json,
# below its web root (locations.web-root, ./ by default) or its project
# root, with the file each is copied from. Left out: append and prepend,
# which add to a package's file; false, "mode": "skip" and "overwrite":
# false, which may leave a file the scaffold did not write; absolute paths
# and paths with "." or "..". With $2 = mapped, every path that the
# scaffold writes or changes, without its source and without leaving any
# out. Fails when the commit's
# composer.json is missing or not JSON. Read with PHP: the servers have no
# jq.
scaffold_files() {
  # shellcheck disable=SC2016  # PHP's variables
  git show "$1:composer.json" 2>/dev/null | php -r '
    $json = json_decode(stream_get_contents(STDIN), true);
    if (!is_array($json)) {
      exit(1);
    }
    $scaffold = $json["extra"]["drupal-scaffold"] ?? [];
    $scaffold = is_array($scaffold) ? $scaffold : [];
    $web = $scaffold["locations"]["web-root"] ?? "./";
    $web = trim(preg_replace("#^(\./)+#", "", (is_string($web) ? $web : "./") . "/"), "/");
    $map = $scaffold["file-mapping"] ?? [];
    foreach (is_array($map) ? $map : [] as $key => $value) {
      $key = (string) $key;
      if ($argv[1] === "mapped") {
        if ($value === false || (is_array($value) && ($value["mode"] ?? "") === "skip")) {
          continue;
        }
        $source = "";
      }
      elseif (is_string($value)) {
        $source = $value;
      }
      elseif (is_array($value) && is_string($value["path"] ?? NULL) && !isset($value["append"]) && !isset($value["prepend"])
        && ($value["mode"] ?? "replace") === "replace" && ($value["overwrite"] ?? TRUE) !== FALSE) {
        $source = $value["path"];
      }
      else {
        continue;
      }
      if (strpos($key, "[web-root]/") === 0) {
        $path = ($web === "" ? "" : "$web/") . substr($key, strlen("[web-root]/"));
      }
      elseif (strpos($key, "[project-root]/") === 0) {
        $path = substr($key, strlen("[project-root]/"));
      }
      else {
        continue;
      }
      if ($argv[1] === "mapped") {
        // What protects a file: also as the scaffold resolves "./".
        echo $path, "\n", preg_replace("#(^|/)(\./)+#", "$1", $path), "\n";
        continue;
      }
      $source = preg_replace("#^(\./)+#", "", $source);
      foreach ([$path, $source] as $name) {
        if ($name === "" || $name[0] === "/" || preg_match("#(^|/)\.\.?(/|$)#", $name) || strpbrk($name, "\t\n\r") !== FALSE) {
          continue 2;
        }
      }
      echo "$path\t$source\n";
    }
  ' "${2:-whole}"
}

# Removes, after composer install, each file that Composer's scaffold wrote
# from a file of the project for the commit $1 and that the commit checked
# out no longer maps: the scaffold writes files but never removes one, and
# settings.php loads each services file it lists that exists. Only a copy
# that still holds what it was copied from goes; a file that git tracks, a
# link and a file that a package's scaffold wrote again stay. When the
# commit's composer.json cannot be read, nothing is removed.
remove_stale_scaffold() {
  local before=$1 mapped path source
  [ -n "$before" ] && [ "$before" != "$DEPLOY_SHA" ] && git cat-file -e "$before^{commit}" 2>/dev/null || return 0
  mapped=$(scaffold_files "$DEPLOY_SHA" mapped) || return 0
  while IFS=$'\t' read -r path source; do
    [ -n "$path" ] || continue
    if grep -qxF -- "$path" <<<"$mapped" || [ ! -f "$path" ] || [ -L "$path" ] ||
      git cat-file -e ":$path" 2>/dev/null || ! git show "$before:$source" 2>/dev/null | cmp -s - "$path"; then
      continue
    fi
    rm -f -- "$path"
    echo "Removed $path: Composer's scaffold wrote it from $source for $(git rev-parse --short "$before"), and composer.json no longer maps it."
  done < <(scaffold_files "$before" || true)
}

# A new checkout in $1: an empty repository with both marks, moved into the
# folder in one step. The folder may exist already.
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

# The mark that starts the web root's .htaccess that a deploy writes.
routing_mark="# Written by helga-agentur/drupal-deploy from deploy/apache-decoupled/routing.htaccess"

# Whether the file $1 is a web root's .htaccess that a deploy wrote: its
# first line is a mark of the deploy's, from whichever file of the project.
routing_written() {
  local first=""
  IFS= read -r first <"$1" || [ -n "$first" ] || return 1
  [[ $first == "# Written by helga-agentur/drupal-deploy from "*" with port "* ]]
}

# Drupal picks the settings of its environment by DRUPAL_ENVIRONMENT, which
# the website's environment gives the web server's PHP and the login shell
# that Drush and the cron jobs run in. Fails unless the shell exports it
# (Drush and the cron jobs, its children, see only that), not empty, with the
# name of the environment the deploy goes to.
check_environment() {
  local value=""
  value=$(printenv DRUPAL_ENVIRONMENT) || true
  if [ -z "$value" ]; then
    fail "DRUPAL_ENVIRONMENT is missing in the login shell of $(id -un), which Drush and the cron jobs run in, and Drupal picks its settings by it: set it to $DEPLOY_ENVIRONMENT in the website's environment, where the web server's PHP and the login shell see it (on Ops One: see the README's section on Ops One). Nothing was changed."
  elif [ "$value" != "$DEPLOY_ENVIRONMENT" ]; then
    fail "DRUPAL_ENVIRONMENT is \"$value\" for $(id -un), but the deploy goes to $DEPLOY_ENVIRONMENT: is the website in the right environment of deploy.yml? Nothing was changed."
  fi
}

# On Ops One's Managed Server the deploy writes ~/cnf/waf.conf from
# deploy/modsecurity/waf.conf and ~/cnf/php.ini from deploy/php/php.ini,
# each with a first line that marks it as the deploy's. PHP reads every *.ini in ~/cnf
# (PHP_INI_SCAN_DIR), the website's PHP after a reload; Ops One's waf-apply
# tests Apache's whole configuration with the firewall's rules before it
# applies them.
cnf_mark_php="; Written by helga-agentur/drupal-deploy from deploy/php/php.ini and composer.lock: the next deploy replaces it."
cnf_mark_waf="# Written by helga-agentur/drupal-deploy from deploy/modsecurity/waf.conf: the next deploy replaces it."

# The file of the commit that ~/cnf/$1 comes from: deploy/ has a folder for
# each program.
cnf_source() {
  case $1 in
    waf.conf) echo deploy/modsecurity/waf.conf ;;
    php.ini) echo deploy/php/php.ini ;;
  esac
}

# The command that applies ~/cnf/$1, as the website's user may run it
# through sudo.
apply_command() {
  case $1 in
    waf.conf) echo "/usr/local/vzscripts/waf-apply" ;;
    php.ini) echo "/usr/sbin/service ${PHP_VERSION:-}-$(id -un) reload" ;;
  esac
}

# Whether the first line of ~/cnf/$1 marks it as the deploy's.
cnf_written() {
  local first=""
  [ -f "$HOME/cnf/$1" ] || return 1
  IFS= read -r first <"$HOME/cnf/$1" || [ -n "$first" ] || return 1
  [[ $first == [\;#]" Written by helga-agentur/drupal-deploy "* ]]
}

# Whether the website's PHP reads ~/cnf, as on Ops One.
php_reads_cnf() {
  local scan=":${PHP_INI_SCAN_DIR:-}:"
  [[ $scan == *":$HOME/cnf:"* || $scan == *":$HOME/cnf/:"* ]]
}

# Writes to $1 the ~/cnf/php.ini of the commit: the mark, deploy/php/php.ini,
# and a line for each extension in $2.
write_php_ini() {
  local extension
  {
    echo "$cnf_mark_php"
    git show "$DEPLOY_SHA:$(cnf_source php.ini)" 2>/dev/null || true
    if [ -n "$2" ]; then
      printf '\n; What composer.lock requires and Ops One has installed but does not load:\n'
      for extension in $2; do
        echo "extension = $extension.so"
      done
    fi
  } >"$1"
}

# Puts the php.ini $1 with ~/cnf's other *.ini files into ~/.deploy/php-ini
# and sets DEPLOY_PHP_SCAN to PHP_INI_SCAN_DIR with that folder in place of
# ~/cnf: for the PHP that the deploy leaves.
next_scan_dir() {
  local dir="$HOME/.deploy/php-ini" file scan from
  rm -rf "$dir"
  mkdir -p "$dir"
  for file in "$HOME"/cnf/*.ini; do
    if [ -f "$file" ] && [ "${file##*/}" != php.ini ]; then
      cp "$file" "$dir/"
    fi
  done
  cp "$1" "$dir/php.ini"
  scan=":$PHP_INI_SCAN_DIR:"
  for from in ":$HOME/cnf/:" ":$HOME/cnf:"; do
    scan=${scan//"$from"/":$dir:"}
  done
  scan=${scan#:}
  DEPLOY_PHP_SCAN=${scan%:}
}

# Stops when PHP, with the PHP_INI_SCAN_DIR $1, says anything as it starts:
# a line it cannot read or an extension it cannot load, which it leaves out
# and goes on.
php_starts() {
  local said
  said=$(PHP_INI_SCAN_DIR=$1 php -r '' 2>&1 | sed "s#$HOME/.deploy/php-ini/php.ini#~/cnf/php.ini#g" || true)
  if [ -n "$said" ]; then
    echo "$said"
    fail "PHP does not start cleanly with what it would read after the deploy (above): the ~/cnf/php.ini that the deploy writes (its first line is the mark, deploy/php/php.ini follows), the other *.ini files of ~/cnf and the hoster's. Nothing was changed."
  fi
}

# The modules that PHP loads, with the PHP_INI_SCAN_DIR $1 when given,
# sorted.
php_modules() {
  if [ -n "$1" ]; then
    PHP_INI_SCAN_DIR=$1 php -m 2>/dev/null | grep -v -e '^\[' -e '^$' | sort -u || true
  else
    php -m 2>/dev/null | grep -v -e '^\[' -e '^$' | sort -u || true
  fi
}

# Runs composer check-platform-reqs for the commit's composer.lock, with the
# PHP_INI_SCAN_DIR $1 when given; prints its output and returns its code.
platform_reqs() {
  local tmp="$HOME/.deploy/platform" code=0
  local -a args=(check-platform-reqs --no-interaction --no-plugins)
  if [ "$DEPLOY_COMPOSER_DEV" != 1 ]; then
    args+=(--no-dev)
  fi
  rm -rf "$tmp"
  mkdir -p "$tmp"
  git show "$DEPLOY_SHA:composer.json" >"$tmp/composer.json"
  # bin/deploy has refused a commit without composer.lock.
  git show "$DEPLOY_SHA:composer.lock" >"$tmp/composer.lock"
  (
    cd "$tmp"
    if [ -n "$1" ]; then
      export PHP_INI_SCAN_DIR=$1
    fi
    limit composer composer "${args[@]}" 2>&1
  ) || code=$?
  rm -rf "$tmp"
  return "$code"
}

# The extensions that the composer check-platform-reqs output $1 names as
# missing and that PHP (with the PHP_INI_SCAN_DIR $2) has in its folder of
# extensions: Ops One installs more than it loads.
loadable_extensions() {
  local dir extension
  dir=$(PHP_INI_SCAN_DIR=$2 php -r 'echo ini_get("extension_dir");' 2>/dev/null) || return 0
  for extension in $(awk '$1 ~ /^ext-/ && $NF == "missing" { print substr($1, 5) }' <<<"$1"); do
    # Xdebug loads as a Zend extension, and has no place on a server.
    if [ "$extension" != xdebug ] && [ -n "$dir" ] && [ -f "$dir/$extension.so" ]; then
      echo "$extension"
    fi
  done
}

# Settles the ~/cnf/php.ini of the commit, at ~/.deploy/php.ini.next: the
# extensions in it are what composer.lock requires and Ops One has installed
# but does not load (DEPLOY_PHP_EXTENSIONS). Stops when PHP does not start
# cleanly with it or does not meet composer.lock (the PHP as it is, where it
# does not read ~/cnf). DEPLOY_PHP_INI=1: the deploy writes ~/cnf/php.ini,
# for deploy/php/php.ini, the extensions, or a ~/cnf/php.ini of a deploy.
settle_php() {
  local next="$HOME/.deploy/php.ini.next" scan="" output code=0 extension
  DEPLOY_PHP_INI=0
  DEPLOY_PHP_EXTENSIONS=""
  if php_reads_cnf; then
    write_php_ini "$next" ""
    next_scan_dir "$next"
    scan=$DEPLOY_PHP_SCAN
    php_starts "$scan"
  elif git cat-file -e "$DEPLOY_SHA:$(cnf_source php.ini)" 2>/dev/null; then
    fail "$(cnf_source php.ini) goes to ~/cnf/php.ini, which PHP here does not read (PHP_INI_SCAN_DIR): the deploy supports websites of Ops One's Managed Server only. Nothing was changed."
  fi
  output=$(platform_reqs "$scan") || code=$?
  if [ "$code" != 0 ] && [ -n "$scan" ]; then
    for extension in $(loadable_extensions "$output" "$scan"); do
      DEPLOY_PHP_EXTENSIONS+="${DEPLOY_PHP_EXTENSIONS:+ }$extension"
    done
    if [ -n "$DEPLOY_PHP_EXTENSIONS" ]; then
      write_php_ini "$next" "$DEPLOY_PHP_EXTENSIONS"
      next_scan_dir "$next"
      scan=$DEPLOY_PHP_SCAN
      php_starts "$scan"
      code=0
      output=$(platform_reqs "$scan") || code=$?
    fi
  fi
  if [ "$code" != 0 ]; then
    rm -rf "$HOME/.deploy/php-ini"
    # The requirements that are met stay out: a list of 30 lines hides the
    # one that matters.
    grep -vE '[[:space:]]success([[:space:]]|$)|^No vendor dir present' <<<"$output" || true
    fail "PHP on this server does not meet what $short requires (above): set the PHP version or add the extensions at the hoster first. Nothing was changed."
  fi
  DEPLOY_PHP_VERSION=$(sed -n 's/^php[[:space:]]\{1,\}\([^[:space:]]\{1,\}\).*/\1/p' <<<"$output" | head -n 1)
  if [ -n "$scan" ] && { git cat-file -e "$DEPLOY_SHA:$(cnf_source php.ini)" 2>/dev/null || [ -n "$DEPLOY_PHP_EXTENSIONS" ] || cnf_written php.ini; }; then
    DEPLOY_PHP_INI=1
    # Taking over a ~/cnf/php.ini that no deploy wrote: an extension it
    # loads by hand, which composer.lock does not require, would be gone.
    if [ -e "$HOME/cnf/php.ini" ] && ! cnf_written php.ini; then
      local lost
      lost=$(comm -23 <(php_modules "") <(php_modules "$scan") | paste -sd ' ' -)
      if [ -n "$lost" ]; then
        rm -rf "$HOME/.deploy/php-ini"
        fail "PHP loads $lost now, and would not with the ~/cnf/php.ini that the deploy writes: require each in composer.json (such as \"ext-${lost%% *}\": \"*\"), and the deploy loads it. Nothing was changed."
      fi
    fi
  fi
  rm -rf "$HOME/.deploy/php-ini"
}

# The files of ~/cnf that the deploy writes for the commit, in the order it
# applies them: the firewall's first, which waf-apply can refuse. After
# settle_php.
cnf_files() {
  if git cat-file -e "$DEPLOY_SHA:$(cnf_source waf.conf)" 2>/dev/null; then
    echo waf.conf
  fi
  if [ "$DEPLOY_PHP_INI" = 1 ]; then
    echo php.ini
  fi
}

# Where ~/cnf/$1 of the commit comes from, for the messages.
cnf_origin() {
  local from="" source
  source=$(cnf_source "$1")
  if git cat-file -e "$DEPLOY_SHA:$source" 2>/dev/null; then
    from="from $source"
  fi
  if [ "$1" = php.ini ] && [ -n "$DEPLOY_PHP_EXTENSIONS" ]; then
    from+="${from:+ }with $DEPLOY_PHP_EXTENSIONS"
  fi
  echo "${from:-with the mark alone: the commit has no $source}"
}

# Writes to $2 the ~/cnf/$1 of the commit.
cnf_content() {
  case $1 in
    waf.conf) { echo "$cnf_mark_waf" && git show "$DEPLOY_SHA:$(cnf_source waf.conf)"; } >"$2" ;;
    php.ini) cp "$HOME/.deploy/php.ini.next" "$2" ;;
  esac
}

# The lines of the firewall's file $1 that waf-apply refuses, as it reads
# them: a line that ends with \ goes on in the next; it takes empty lines,
# comments and lines with ModSecurity's rule directives (no Include, no
# <IfModule>).
waf_refused() {
  local content line
  content=$(cat "$1")
  while IFS= read -r line; do
    case $line in
      "" | "#"*) ;;
      *SecRule* | *SecArgumentsLimit* | *SecRequestBodyLimit* | *SecAction* | *SecRequestBodyAccess* | *SecAuditEngine*) ;;
      *$'\r')
        echo "$line (ends with a carriage return: save the file with Unix line ends)" ;;
      *[![:space:]]*) echo "$line" ;;
      *) echo "(a line of spaces only)" ;;
    esac
  done <<<"${content//\\$'\n'/ }"
}

# The ids that two rules of the firewall's file $1 share; Apache's test
# refuses them.
waf_duplicate_ids() {
  local content line
  content=$(cat "$1")
  while IFS= read -r line; do
    case $line in
      "#"*) ;;
      *) grep -oE "(^|[\"', ])id:[[:space:]]*'?[0-9]+" <<<"$line" | grep -oE '[0-9]+$' || true ;;
    esac
  done <<<"${content//\\$'\n'/ }" | sort | uniq -d | paste -sd ' ' -
}

# Checks before any change that the files of ~/cnf that the commit brings
# can go there and be applied. After settle_php.
check_server_files() {
  local name refused duplicates
  for name in $(cnf_files); do
    if [ ! -d "$HOME/cnf" ] || [ ! -w "$HOME/cnf" ]; then
      fail "The deploy writes ~/cnf/$name for $short ($(cnf_origin "$name")), and this website lacks ~/cnf or cannot write it: the deploy supports websites of Ops One's Managed Server only. Nothing was changed."
    fi
    if [ "$name" = waf.conf ]; then
      cnf_content waf.conf "$HOME/.deploy/waf.conf.next"
      refused=$(waf_refused "$HOME/.deploy/waf.conf.next")
      duplicates=$(waf_duplicate_ids "$HOME/.deploy/waf.conf.next")
      rm -f "$HOME/.deploy/waf.conf.next"
      if [ -n "$refused" ]; then
        echo "$refused"
        fail "waf-apply takes no such lines (above) from $(cnf_source waf.conf): only comments and ModSecurity's rule directives (SecRule, SecAction, SecRuleRemoveById and a few more). Nothing was changed."
      fi
      if [ -n "$duplicates" ]; then
        fail "Rules of $(cnf_source waf.conf) share an id, which Apache's test refuses: $duplicates. Nothing was changed."
      fi
    fi
    if [ "$name" = php.ini ] && [ -z "${PHP_VERSION:-}" ]; then
      fail "PHP_VERSION, by which Ops One names the website's PHP, is missing in the login shell: the deploy needs it to reload PHP after ~/cnf/php.ini. Nothing was changed."
    fi
    # shellcheck disable=SC2046  # the command's words
    sudo -n -l $(apply_command "$name") >/dev/null 2>&1 ||
      fail "The website's user may not run \"sudo $(apply_command "$name")\", which applies ~/cnf/$name on Ops One. Nothing was changed."
  done
  if [ -n "$DEPLOY_PHP_EXTENSIONS" ]; then
    echo "~/cnf/php.ini loads what composer.lock requires and Ops One has installed but does not load: $DEPLOY_PHP_EXTENSIONS."
  fi
}

# The services files of the commit that Drupal reads in this environment
# (see the README): project.services.yml and <environment>.services.yml in
# assets/scaffold/, which Composer's scaffold writes into the site folder.
# A link is left out: git keeps its target's name, not the file.
services_files() {
  git -c core.quotePath=false ls-tree "$DEPLOY_SHA" -- assets/scaffold/project.services.yml \
    "assets/scaffold/$DEPLOY_ENVIRONMENT.services.yml" 2>/dev/null |
    awk -F'\t' 'index($1, "120000 ") != 1 { print $2 }'
}

# Fails before any change when a services file of this environment would
# stop Drupal right after the checkout: YAML that does not parse (a repeated
# key too), or a file that is no map of parameters and services. Parsed
# with the Symfony YAML of the code that runs here and the flags of the
# commit's Drupal core (constants from 11.5 on); a constant whose class is
# not loaded here is not checked. A checkout without Symfony YAML (a new
# one) is not checked, and what keeps the check from running only warns.
check_services_files() {
  local files tmp="$HOME/.deploy/services" file code=0 said
  files=$(services_files)
  [ -n "$files" ] || return 0
  if [ ! -f vendor/symfony/yaml/Parser.php ]; then
    echo "The services files are not checked: the checkout has no Symfony YAML yet."
    return 0
  fi
  rm -rf "$tmp"
  mkdir -p "$tmp"
  git show "$DEPLOY_SHA:composer.lock" >"$tmp/composer.lock" 2>/dev/null || true
  while IFS= read -r file; do
    mkdir -p "$tmp/$(dirname "$file")"
    git show "$DEPLOY_SHA:$file" >"$tmp/$file"
  done <<<"$files"
  # shellcheck disable=SC2016,SC2086  # PHP's variables; one name per line
  said=$(php -d display_errors=stderr -r '
    spl_autoload_register(function ($class) {
      foreach (["Symfony\\Component\\Yaml\\" => "vendor/symfony/yaml/", "Symfony\\Polyfill\\Ctype\\" => "vendor/symfony/polyfill-ctype/"] as $prefix => $folder) {
        if (strncmp($class, $prefix, strlen($prefix)) === 0) {
          require $folder . str_replace("\\", "/", substr($class, strlen($prefix))) . ".php";
        }
      }
    });
    if (!function_exists("ctype_digit") && is_file("vendor/symfony/polyfill-ctype/bootstrap.php")) {
      require "vendor/symfony/polyfill-ctype/bootstrap.php";
    }
    if (!function_exists("trigger_deprecation")) {
      function trigger_deprecation(...$arguments) {}
    }
    $flags = Symfony\Component\Yaml\Yaml::PARSE_EXCEPTION_ON_INVALID_TYPE | Symfony\Component\Yaml\Yaml::PARSE_CUSTOM_TAGS;
    $lock = json_decode((string) @file_get_contents($argv[1] . "/composer.lock"), true);
    foreach ($lock["packages"] ?? [] as $package) {
      if (($package["name"] ?? "") === "drupal/core" && version_compare(ltrim($package["version"] ?? "", "v"), "11.5.0-dev", ">=")) {
        $flags |= Symfony\Component\Yaml\Yaml::PARSE_CONSTANT;
      }
    }
    $failed = $broken = false;
    foreach (array_slice($argv, 2) as $name) {
      try {
        $content = (new Symfony\Component\Yaml\Parser())->parse(file_get_contents($argv[1] . "/" . $name), $flags);
        if ($content === null) {
          continue;
        }
        if (!is_array($content)) {
          throw new UnexpectedValueException("it holds no map of parameters and services.");
        }
        $other = array_diff(array_keys($content), ["parameters", "services"]);
        if ($other) {
          throw new UnexpectedValueException("Drupal takes only parameters and services at the top, not " . implode(", ", $other) . ".");
        }
        foreach (["parameters", "services"] as $key) {
          if (isset($content[$key]) && !is_array($content[$key])) {
            throw new UnexpectedValueException("$key holds no map.");
          }
        }
      }
      catch (Symfony\Component\Yaml\Exception\ParseException $e) {
        if (preg_match("/^The constant \".*\" is not defined/", $e->getMessage())) {
          echo $name, ": not checked from its constant on, whose class is not loaded here.\n";
          continue;
        }
        echo $name, ": ", $e->getMessage(), "\n";
        $failed = true;
      }
      catch (UnexpectedValueException $e) {
        echo $name, ": ", $e->getMessage(), "\n";
        $failed = true;
      }
      catch (Throwable $e) {
        echo $name, ": ", get_class($e), ": ", $e->getMessage(), "\n";
        $broken = true;
      }
    }
    exit($failed ? 3 : ($broken ? 4 : 0));' -- "$tmp" $files 2>&1) || code=$?
  rm -rf "$tmp"
  case $code in
    0)
      if [ -n "$said" ]; then
        printf '%s\n' "$said"
      fi
      echo "The services files parse: $(paste -sd ' ' - <<<"$files")." ;;
    3)
      printf '%s\n' "$said"
      fail "A services file of $short does not parse as Drupal reads it (above), and Drupal would not start after the checkout. Nothing was changed." ;;
    *)
      printf '%s\n' "$said"
      echo "::warning::The services files of ~/$DEPLOY_PATH could not be checked (above)." ;;
  esac
}

# Runs the command that applies ~/cnf/$1; again, up to 6 times, while
# another runs on the server ("Another configtest is already running.").
apply_cnf() {
  local said code tries=1
  while :; do
    code=0
    # shellcheck disable=SC2046  # the command's words
    said=$(sudo -n $(apply_command "$1") 2>&1) || code=$?
    if [ -n "$said" ]; then
      echo "$said"
    fi
    if [ "$code" = 0 ] || [ "$tries" -ge 6 ] || ! grep -q 'Another configtest is already running' <<<"$said"; then
      return "$code"
    fi
    echo "Another apply runs on the server: again in 10 seconds."
    sleep 10
    tries=$((tries + 1))
  done
}

# Writes the files of ~/cnf that the commit brings and applies each:
# waf.conf always, as waf-apply applies nothing when its rules already run;
# php.ini when it changed, or no deploy saw it applied (a copy of it after
# each reload: a deploy cut off between the two). A file that does not apply
# is put back. A file there that no deploy wrote is kept in ~/.deploy/cnf,
# named with the time. Before any other change.
apply_server_files() {
  local name target before="$HOME/.deploy/cnf-before" reloaded="$HOME/.deploy/php.ini.applied" kept written
  local applied="" stepped=0
  DEPLOY_CNF_APPLIED=""
  settle_php
  for name in $(cnf_files); do
    if [ "$stepped" = 0 ]; then
      step "Files for the server"
      stepped=1
    fi
    target="$HOME/cnf/$name"
    written=0
    rm -f "$target.new" "$before"
    cnf_content "$name" "$target.new"
    if [ -f "$target" ] && [ ! -L "$target" ] && cmp -s "$target.new" "$target"; then
      rm -f "$target.new"
      if [ "$name" = php.ini ] && cmp -s "$target" "$reloaded"; then
        echo "~/cnf/$name is as the commit has it."
        continue
      fi
      echo "~/cnf/$name is as the commit has it$([ "$name" = php.ini ] && echo "; no deploy saw it applied")."
    else
      if [ -e "$target" ] || [ -L "$target" ]; then
        chmod --reference="$target" "$target.new" 2>/dev/null || true
        # The content, also of a link.
        if [ -e "$target" ] && ! cnf_written "$name"; then
          mkdir -p "$HOME/.deploy/cnf"
          kept="$HOME/.deploy/cnf/$name.$(date -u +%Y%m%dT%H%M%SZ)"
          rm -f "$kept"
          cat "$target" >"$kept"
          echo "~/cnf/$name was not written by a deploy: kept as ~/.deploy/cnf/${kept##*/}."
        fi
        cp -P "$target" "$before"
      fi
      mv -f "$target.new" "$target"
      written=1
      DEPLOY_CHANGED=1
      echo "~/cnf/$name written $(cnf_origin "$name")."
    fi
    if ! apply_cnf "$name"; then
      if [ "$written" = 1 ]; then
        if [ -e "$before" ] || [ -L "$before" ]; then
          mv -f "$before" "$target"
        else
          rm -f "$target"
        fi
        # PHP back to the file it had.
        if [ "$name" = php.ini ]; then
          apply_cnf "$name" >/dev/null 2>&1 || true
        fi
      fi
      fail "\"sudo $(apply_command "$name")\" failed: ~/cnf/$name is as it was before${applied:+, and $applied of $short applies already}. Nothing else was changed."
    fi
    rm -f "$before"
    if [ "$name" = php.ini ]; then
      rm -f "$reloaded"
      cp "$target" "$reloaded"
    fi
    if [ "$written" = 1 ]; then
      applied+="${applied:+ and }~/cnf/$name"
      DEPLOY_CNF_APPLIED=$applied
    fi
  done
  rm -f "$HOME/.deploy/php.ini.next"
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

# Reads this user's crontab for the jobs of deploy/cron/crontab (DEPLOY_CRON,
# read by bin/deploy). Sets $cron_current to the crontab, $cron_kept to it
# without the lines between this checkout's marks, and $cron_work to 1 when
# there is something to write: jobs, or marked lines to remove. A project
# that never had jobs leaves the crontab untouched. Fails, with $1 at the
# end of the message, when the jobs cannot be written.
cron_read() {
  local begin="# BEGIN helga-agentur/drupal-deploy: ~/$DEPLOY_PATH,"
  local end="# END helga-agentur/drupal-deploy: ~/$DEPLOY_PATH"
  cron_current="" cron_kept="" cron_work=0
  if [ -n "$DEPLOY_CRON" ]; then
    command -v crontab >/dev/null 2>&1 || fail "deploy/cron/crontab has jobs, but this server has no crontab command. $1"
    cron_current=$(read_crontab) || fail "The crontab could not be read. $1"
  else
    command -v crontab >/dev/null 2>&1 || return 0
    cron_current=$(read_crontab 2>/dev/null) || return 0
  fi
  # A start mark without its end would take the lines after it along.
  cron_kept=$(awk -v begin="$begin" -v end="$end" '
    index($0, begin) == 1 { if (inside) { exit 2 } inside = 1; next }
    inside && $0 == end { inside = 0; next }
    !inside { print }
    END { if (inside) { exit 2 } }' <<<"$cron_current") ||
    fail "The crontab has a start mark of ~/$DEPLOY_PATH (\"$begin …\") without its end (\"$end\"): put it in order with crontab -e. $1"
  if [ -n "$DEPLOY_CRON" ] || [ "$cron_kept" != "$cron_current" ]; then
    cron_work=1
  fi
}

# Writes the jobs of deploy/cron/crontab into this user's crontab, between two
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
    new+="${new:+$'\n'}# BEGIN helga-agentur/drupal-deploy: ~/$DEPLOY_PATH, from deploy/cron/crontab; each deploy overwrites these lines."$'\n'
    while IFS=$'\t' read -r schedule command; do
      [ -n "$schedule" ] || continue
      new+="$schedule $(cron_command "$command")"$'\n'
      echo "$schedule $command"
    done <<<"$DEPLOY_CRON"
    new+="# END helga-agentur/drupal-deploy: ~/$DEPLOY_PATH"
  else
    echo "deploy/cron/crontab has no jobs any more: its lines leave the crontab."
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
# untracked and ignored ones (such as a file put there by hand), or a file
# or link where the commit needs a folder. git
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
    fail "Files that git does not track are where $short puts its own: move them away (secrets belong in the website's environment variables). This deploy changed nothing."
  fi
}

main() {
  exec </dev/null
  set -euo pipefail
  trap on_exit EXIT

  local dir="$HOME/$DEPLOY_PATH"
  local docroot=$DEPLOY_DOCROOT
  local short=${DEPLOY_SHA:0:7}
  local installed=0 unfinished=0 restored=0
  # For the checks after the deploy (drupal_baseline).
  local status_before="" status_known=0 log_mark=""

  cd "$HOME"
  lock
  DEPLOY_STARTED=$(utc_now)
  check_environment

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
    fail "~/$DEPLOY_WEBROOT/.htaccess was not written by a deploy: move it away (a password or other rules belong into deploy/apache-decoupled/routing.htaccess or the hoster's settings). Nothing was changed."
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
  elif [ "$unfinished" = 0 ] && [ ! -f .git/deploy-new ]; then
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
    check_services_files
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
    check_server_files
    echo "::endgroup::"
    echo "~/$DEPLOY_PATH is ready for $DEPLOY_REF ($short)."
    return 0
  fi

  if [ "$DEPLOY_RESTORE_DUMP" = 1 ]; then
    find_restore_dump
  fi
  if [ "$installed" = 1 ]; then
    drupal_baseline
  fi
  # The first change: a file the server refuses stops the deploy before the
  # site changes.
  apply_server_files
  if [ "$installed" = 1 ]; then
    before_changes
  fi

  step "Checkout"
  DEPLOY_CHANGED=1
  # Kept until the copies are removed, also over a deploy that stops before.
  if ! git rev-parse --verify -q refs/deploy/scaffold-from >/dev/null; then
    git update-ref refs/deploy/scaffold-from HEAD 2>/dev/null || true
  fi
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
  remove_stale_scaffold "$(git rev-parse --verify -q refs/deploy/scaffold-from || true)"
  git update-ref -d refs/deploy/scaffold-from 2>/dev/null || true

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
      # folder writable for the installer.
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
          fail "The database holds ${tables:-an unknown number of} tables, but no Drupal site that starts here. Install only into an empty database (drush site:install drops every table in it): check the database that settings.php reads (on Ops One the website's DB_* variables)."
        fi
      fi
      if [ "$tables" = 0 ]; then
        fail "Drupal is not installed in this environment yet, and its database is empty. Install it once (see the README of helga-agentur/drupal-deploy), then run the deploy again."
      fi
      fail "Drush reaches no database here. A new site: give settings.php its database (on Ops One the website's DB_* variables) and run the deploy again; it tells whether the database is empty and Drupal can be installed (see the README of helga-agentur/drupal-deploy). An installed one: check its database."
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
    [ -f deploy/apache-decoupled/routing.htaccess ] || fail "deploy/apache-decoupled/routing.htaccess is missing."
    [ -n "$DEPLOY_APP_PORT" ] || fail "deploy.yml names no port of the app."
    local webroot="$HOME/$DEPLOY_WEBROOT"
    mkdir -p "$webroot"
    {
      echo "$routing_mark with port $DEPLOY_APP_PORT; changes are overwritten."
      sed "s#127\.0\.0\.1:3000#127.0.0.1:$DEPLOY_APP_PORT#g" deploy/apache-decoupled/routing.htaccess
    } >"$webroot/.htaccess.new"
    grep -q "127\.0\.0\.1:$DEPLOY_APP_PORT" "$webroot/.htaccess.new" ||
      fail "deploy/apache-decoupled/routing.htaccess has no proxy to 127.0.0.1:3000 whose port could be set."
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
