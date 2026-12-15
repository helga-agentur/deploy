# Release of a Drupal website. Runs on the server as the website's user:
# bin/deploy sends it after common.sh and the DEPLOY_* variables, and calls
# main. Everything stays inside functions so that bash has read the whole
# script before a command could read from the same input.
#
# The checkout is updated in place. A failed release leaves the site in
# maintenance mode (where that is on) and names the failed step. Two marks in
# .git/ remember what a run cannot see from the files:
#   deploy-new         cloned by a release, Drupal not installed yet
#   deploy-unfinished  a release began to change the checkout and did not
#                      finish: the next one forces its checkout

drush() {
  vendor/bin/drush "$@"
}

# Drupal write-protects each site folder (a folder of sites/ with a
# settings.php) and its settings files. git and Composer write there during
# a release, so the release lifts the protection for that time, like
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

# Runs when the release ends, also after an error (see on_exit).
after_release() {
  if [ "${DEPLOY_UNPROTECTED:-0}" = 1 ]; then
    site_permissions a-w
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

# Maintenance mode on where set, then a database dump.
before_changes() {
  if [ "$DEPLOY_MAINTENANCE" = 1 ]; then
    step "Maintenance mode on"
    drush maint:set 1
  fi
  step "Database dump"
  local dumps name
  dumps=$(dumps_dir)
  name="$(dump_prefix)-$(date -u +%Y%m%dT%H%M%SZ)-${DEPLOY_SHA:0:7}.sql"
  # Written under a temporary name: a dump cut off (a full disk) never
  # counts as one, also not when old dumps are pruned.
  rm -f "$dumps/.partial-$(dump_prefix)-"*
  if ! drush sql:dump --gzip --result-file="$dumps/.partial-$name"; then
    rm -f "$dumps/.partial-$name.gz"
    fail "The database dump failed."
  fi
  mv "$dumps/.partial-$name.gz" "$dumps/$name.gz"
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
  drush sql:query "$query" 2>/dev/null | tail -n 1 | grep -E '^[0-9]+$' || true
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
# like the release's commands. A job that starts while a release changes the
# checkout does nothing. Its output comes out only when it fails, so that
# cron's mail or log carries failures alone. The script's words hold no [ or
# * and match no file name: a hoster's cron shell may split the line and
# evaluate it again.
cron_command() {
  local script='cd "$1" || exit; test -e .git/deploy-unfinished && exit 0; PATH="$1/vendor/bin:$PATH"; output=$(eval "$2" 2>&1) && exit 0; code=$?; echo "$output"; echo "Exit code $code: $2"; exit "$code"'
  printf 'bash -lc %s cron %s %s' "$(sh_quote "$script")" "$(sh_quote "$HOME/$DEPLOY_PATH")" "$(sh_quote "$1")"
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

# Reads this user's crontab for the jobs of conf/crontab (DEPLOY_CRON, read
# by bin/deploy). Sets $cron_current to the crontab, $cron_kept to it
# without the lines between this checkout's marks, and $cron_work to 1 when
# there is something to write: jobs, or marked lines to remove. A project
# that never had jobs leaves the crontab untouched. Fails, with $1 at the
# end of the message, when the jobs cannot be written.
cron_read() {
  local begin="# BEGIN helga-agentur/drupal-deploy: ~/$DEPLOY_PATH,"
  local end="# END helga-agentur/drupal-deploy: ~/$DEPLOY_PATH"
  # Releases before the repository's rename (v0.2.0) wrote the marks with
  # its former name: their lines go too, and the new marks take their place.
  local old_begin="# BEGIN helga-agentur/deploy: ~/$DEPLOY_PATH,"
  local old_end="# END helga-agentur/deploy: ~/$DEPLOY_PATH"
  cron_current="" cron_kept="" cron_work=0
  if [ -n "$DEPLOY_CRON" ]; then
    command -v crontab >/dev/null 2>&1 || fail "conf/crontab has jobs, but this server has no crontab command. $1"
    cron_current=$(read_crontab) || fail "The crontab could not be read. $1"
  else
    command -v crontab >/dev/null 2>&1 || return 0
    cron_current=$(read_crontab 2>/dev/null) || return 0
  fi
  # A start mark without its end would take the lines after it along. A
  # start mark ends at the end mark of the same name only.
  cron_kept=$(awk -v begin="$begin" -v end="$end" -v old_begin="$old_begin" -v old_end="$old_end" '
    index($0, begin) == 1 || index($0, old_begin) == 1 {
      if (closing != "") { exit 2 }
      closing = index($0, begin) == 1 ? end : old_end
      next
    }
    closing != "" && $0 == closing { closing = ""; next }
    closing == "" { print }
    END { if (closing != "") { exit 2 } }' <<<"$cron_current") ||
    fail "The crontab has a line \"# BEGIN …: ~/$DEPLOY_PATH, …\" without its end \"# END …: ~/$DEPLOY_PATH\": put it in order with crontab -e. $1"
  if [ -n "$DEPLOY_CRON" ] || [ "$cron_kept" != "$cron_current" ]; then
    cron_work=1
  fi
}

# Writes the jobs of conf/crontab into this user's crontab, between two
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
    new+="${new:+$'\n'}# BEGIN helga-agentur/drupal-deploy: ~/$DEPLOY_PATH, from conf/crontab; each release overwrites these lines."$'\n'
    while IFS=$'\t' read -r schedule command; do
      [ -n "$schedule" ] || continue
      new+="$schedule $(cron_command "$command")"$'\n'
      echo "$schedule $command"
    done <<<"$DEPLOY_CRON"
    new+="# END helga-agentur/drupal-deploy: ~/$DEPLOY_PATH"
  else
    echo "conf/crontab has no jobs any more: its lines leave the crontab."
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
# untracked and ignored ones (such as a settings.php that the former release
# scripts wrote), or a file or link where the commit needs a folder. git
# would replace them without asking. Compared with the index, so what an
# unfinished checkout wrote does not count. $1 = 1: the checkout is forced,
# so a file that holds the commit's content already may stay.
files_in_way() {
  local forced=$1 file part step in_way="" other linked list="$HOME/.deploy/changed"
  local -a steps
  local -A seen=() below_link=() reported=()
  git diff --cached -z --name-only --no-renames --diff-filter=D "$DEPLOY_SHA" >"$list" ||
    fail "git cannot compare the checkout with $short. This release changed nothing."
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
  # link replaced a folder that git tracks (an unfinished release skips the
  # check for local changes), a forced checkout would remove what git does
  # not track.
  git diff-files -z --name-only >"$list" || fail "git cannot compare the checkout with $short. This release changed nothing."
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
    fail "Files that git does not track are where $short puts its own: move them away (secrets belong in settings.local.php). This release changed nothing."
  fi
}

main() {
  exec </dev/null
  set -euo pipefail
  trap on_exit EXIT

  local dir="$HOME/$DEPLOY_PATH"
  local docroot=$DEPLOY_DOCROOT
  local short=${DEPLOY_SHA:0:7}
  local installed=0 unfinished=0 adds_settings=0
  local routing_mark="# Written by helga-agentur/drupal-deploy from conf/routing.htaccess"
  # Releases before the repository's rename (v0.2.0 and older) wrote its
  # former name; the next release writes the new one.
  local routing_mark_old="# Written by helga-agentur/deploy from conf/routing.htaccess"

  cd "$HOME"
  lock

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
  # Also when the commit is here: a fetch that was cut off can leave it
  # without all its files. The ref tells the next fetch what is here.
  with_git_token git fetch --quiet --no-tags "$(remote_url)" "+$DEPLOY_SHA:refs/deploy/release"
  # The upkeep that the fetch left out, without the token.
  git gc --auto --quiet 9>&- || true
  if [ "$unfinished" = 1 ] && [ ! -f .git/deploy-new ]; then
    echo "The last release did not finish: its checkout is forced."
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
    ! grep -qF -e "$routing_mark" -e "$routing_mark_old" "$HOME/$DEPLOY_WEBROOT/.htaccess"; then
    fail "~/$DEPLOY_WEBROOT/.htaccess was not written by a release: move it away (a password or other rules belong into conf/routing.htaccess or the hoster's settings). Nothing was changed."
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
    rm -f .git/deploy-new
    before_changes
  elif [ "$unfinished" = 0 ] && [ ! -f .git/deploy-new ] && [ "$adds_settings" = 0 ]; then
    # A release saw Drupal installed. When the database answers, or Drush
    # itself does not run (a new PHP version, a broken vendor/), the code
    # is broken and this release may hold the fix: it goes on, and its dump
    # comes after Composer. Otherwise the database is down or the settings
    # are wrong. (A new checkout takes every commit until a release sees
    # Drupal installed: a fix may be needed to install it.)
    if database_answers || ! drush version >/dev/null 2>&1; then
      echo "::warning::Drupal does not start with the code on the server. The release goes on; maintenance mode and the dump follow composer install."
    else
      fail "Drush cannot reach Drupal's database; run drush status on the server. Nothing was changed."
    fi
  fi

  step "Checkout"
  touch .git/deploy-unfinished
  DEPLOY_UNPROTECTED=1
  site_permissions u+w
  if [ "$unfinished" = 1 ]; then
    git checkout --quiet --force --detach "$DEPLOY_SHA"
  else
    git checkout --quiet --detach "$DEPLOY_SHA"
  fi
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
  COMPOSER_MEMORY_LIMIT=-1 with_composer_token composer "${composer_args[@]}"
  # Their last use: Drupal, npm and the commands run in this shell.
  unset DEPLOY_GITHUB_TOKEN DEPLOY_COMPOSER_TOKEN

  if [ "$installed" = 0 ]; then
    if drupal_installed; then
      # After a release that stopped halfway, the new code may reach the
      # database where the old one could not.
      installed=1
      rm -f .git/deploy-new
      before_changes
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
        fail "Drupal is not installed in this environment yet, and its database is empty. Install it once (see the README of helga-agentur/drupal-deploy), then run the release again."
      fi
      fail "Drush reaches no database here. A new site: put the database into settings.local.php and run the release again; it tells whether the database is empty and Drupal can be installed (see the README of helga-agentur/drupal-deploy). An installed one: check its database."
    else
      fail "Drupal does not start or cannot reach its database after composer install; run drush status on the server."
    fi
  fi

  step "drush deploy"
  drush deploy --yes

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
    [ -f conf/routing.htaccess ] || fail "conf/routing.htaccess is missing."
    [ -n "$DEPLOY_APP_PORT" ] || fail "deploy.yml names no port of the app."
    local webroot="$HOME/$DEPLOY_WEBROOT"
    mkdir -p "$webroot"
    {
      echo "$routing_mark with port $DEPLOY_APP_PORT; changes are overwritten."
      sed "s#127\.0\.0\.1:3000#127.0.0.1:$DEPLOY_APP_PORT#g" conf/routing.htaccess
    } >"$webroot/.htaccess.new"
    grep -q "127\.0\.0\.1:$DEPLOY_APP_PORT" "$webroot/.htaccess.new" ||
      fail "conf/routing.htaccess has no proxy to 127.0.0.1:3000 whose port could be set."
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
      npm ci --no-audit --no-fund --include=dev 9>&-
      npm run "$DEPLOY_THEME_SCRIPT" 9>&-
    )
  fi

  if [ -n "$DEPLOY_COMMANDS" ]; then
    step "Project commands"
    load_node "$dir"
    local command
    while IFS= read -r command; do
      [ -n "$command" ] || continue
      echo "+ $command"
      PATH="$dir/vendor/bin:$PATH" bash -c "$command" </dev/null 9>&-
    done <<<"$DEPLOY_COMMANDS"
  fi

  step "Write protection"
  site_permissions a-w
  DEPLOY_UNPROTECTED=0

  # Also when an earlier, failed release turned it on.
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
    # failed release has to stay.
    echo "This release took up an unfinished one: every dump stays."
  else
    local keep=$DEPLOY_DUMPS_KEEP dumps
    dumps=$(dumps_dir)
    # The time stamp keeps a checkout "web" from matching "web-preview".
    find "$dumps" -maxdepth 1 -name "$(dump_prefix)-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]T[0-9][0-9][0-9][0-9][0-9][0-9]Z-*.sql.gz" -printf '%T@ %p\n' 2>/dev/null \
      | sort -rn | tail -n "+$((keep + 1))" | cut -d' ' -f2- | xargs -r rm -f --
    echo "Kept the newest $keep dumps of this checkout in ~/db-dumps."
  fi

  rm -f .git/deploy-unfinished
  echo "::endgroup::"
  echo "Released $DEPLOY_REF ($short) to ~/$DEPLOY_PATH."
}
