#!/usr/bin/env bash
# Checks parts of server/common.sh and server/drupal.sh without a server:
# the order of commits, the check of a dump, the records of the deploys and
# the dump a rollback restores, the time limits, the checks of changed
# configuration and of the status report with a stand-in drush, the
# environment's name, the mark of the web root's .htaccess, the files of
# deploy/ that Ops One's ~/cnf takes, the write protection of the site
# folders, the check of the services files and the removal of the copies
# that Composer's scaffold no longer maps.
# Run: bash test/server.sh

set -euo pipefail

package_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
passed=0
failed=0

export HOME="$work/home"
mkdir -p "$HOME/.deploy" "$HOME/db-dumps" "$work/bin"

expect() {
  local name=$1 output=$2 pattern=$3
  if grep -qE -- "$pattern" <<<"$output"; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $name: no line matches: $pattern"
    echo "$output" | sed 's/^/  | /'
  fi
}

expect_not() {
  local name=$1 output=$2 pattern=$3
  if grep -qE -- "$pattern" <<<"$output"; then
    failed=$((failed + 1))
    echo "FAIL: $name: a line matches: $pattern"
    echo "$output" | sed 's/^/  | /'
  else
    passed=$((passed + 1))
  fi
}

# Runs the shell code $1 with the server scripts loaded and the variables
# a deploy gets, in a subshell; prints its output and "exit N".
run() {
  # Outside && and ||: set -e holds in the subshell as on the server.
  set +e
  (
    set -euo pipefail
    # shellcheck source=../server/common.sh
    . "$package_dir/server/common.sh"
    # shellcheck source=../server/drupal.sh
    . "$package_dir/server/drupal.sh"
    DEPLOY_ENVIRONMENT=staging DEPLOY_PATH=web DEPLOY_REF=main DEPLOY_SHA=${sha:-} DEPLOY_PHASE=deploy
    DEPLOY_ROLLBACK=0 DEPLOY_OLDER_CODE=stop DEPLOY_CONFIG_CHANGES=warn DEPLOY_STATUS_REPORT=warn
    DEPLOY_DEV_MODULES="" DEPLOY_TIMEOUTS="" DEPLOY_ACTOR=someone DEPLOY_RUN_URL=https://example/runs/1
    sha=${sha:-}
    short=${sha:0:7}
    eval "$1"
  ) 2>&1
  echo "exit $?"
}

# The order of commits: a, then b; c beside b (a branch from a); d after b
# on another branch, as a hotfix.
repo="$work/repo"
git init -q "$repo"
commit() {
  git -C "$repo" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m "$1"
  git -C "$repo" rev-parse HEAD
}
a=$(commit a)
b=$(commit b)
git -C "$repo" checkout -q -b beside "$a"
c=$(commit c)
git -C "$repo" checkout -q -b hotfix "$b"
d=$(commit d)
order() {
  sha=$2 run "cd '$repo'; $3 check_order '$1' '~/web'"
}
out=$(order "$a" "$b" "")
expect "order: a newer commit passes" "$out" '^exit 0$'
expect_not "order: a newer commit says nothing" "$out" 'runs'
out=$(order "$b" "$b" "")
expect "order: the same commit passes" "$out" '^exit 0$'
out=$(order "" "$a" "")
expect "order: no running commit passes" "$out" '^exit 0$'
out=$(order "$b" "$d" "")
expect "order: a hotfix on the running commit passes" "$out" '^exit 0$'
out=$(order "$b" "$a" "")
expect "order: older code stops" "$out" "^::error::~/web runs ${b:0:7}, which main \\(${a:0:7}\\) does not contain: it is older code, or code beside it\\..*rollback: true.*Nothing was changed\\.$"
expect "order: older code fails" "$out" '^exit 1$'
out=$(order "$b" "$c" "")
expect "order: code beside stops" "$out" '^exit 1$'
out=$(order "$b" "$a" "DEPLOY_ROLLBACK=1;")
expect "order: a rollback passes" "$out" '^exit 0$'
expect "order: a rollback says so" "$out" 'The deploy is a rollback: it goes on\.$'
out=$(order "$b" "$c" "DEPLOY_OLDER_CODE=warn; DEPLOY_PHASE=check;")
expect "order: warn passes" "$out" '^exit 0$'
expect "order: warn warns in the checks" "$out" '^::warning::~/web runs .* The database may hold changes'
out=$(order "$b" "$c" "DEPLOY_OLDER_CODE=warn;")
expect_not "order: warn warns once" "$out" '::warning::'

# The check of a dump: mysqldump's and pg_dump's first and last lines.
dump() {
  local file="$work/$1.sql.gz"
  { printf '%b' "$2"; od -An -tx1 -N 6000 /dev/urandom; printf '%b' "$3"; } | gzip >"$file"
  echo "$file"
}
problem() {
  run "dump_problem '$1'"
}
out=$(problem "$(dump mysql '-- MySQL dump 10.13  Distrib 8.0\n--\n' '-- Dump completed on 2026-12-15 10:00:00\n')")
expect "dump: a complete mysqldump is fine" "$out" '^exit 0$'
expect_not "dump: a complete mysqldump has no problem" "$out" '^it|^gzip'
out=$(problem "$(dump mariadb '/*M!999999\\- enable the sandbox mode */\n-- MariaDB dump 10.19\n' '-- Dump completed on 2026-12-15 10:00:00\n')")
expect_not "dump: MariaDB's sandbox line first is fine" "$out" '^it'
out=$(problem "$(dump cut '-- MySQL dump 10.13\n' '')")
expect "dump: a mysqldump without its last line" "$out" '^it lacks the last line of mysqldump'
out=$(problem "$(dump pg '--\n-- PostgreSQL database dump\n--\n\n\\restrict abc\n' '--\n-- PostgreSQL database dump complete\n--\n\n\\unrestrict abc\n\n')")
expect_not "dump: a complete pg_dump, with the lines after its last word, is fine" "$out" '^it'
out=$(problem "$(dump pg-cut '--\n-- PostgreSQL database dump\n--\n' '')")
expect "dump: a pg_dump without its last line" "$out" '^it lacks the last line of pg_dump'
out=$(problem "$(dump plain '' 'INSERT INTO t VALUES (1);\n')")
expect_not "dump: a dump without comments is taken as it is" "$out" '^it|^gzip'
full=$(dump truncated '-- MySQL dump 10.13\n' '-- Dump completed\n')
head -c 3000 "$full" >"$work/truncated-part.sql.gz"
out=$(problem "$work/truncated-part.sql.gz")
expect "dump: a gzip cut off" "$out" '^gzip cannot read it to its end$'
printf 'x' | gzip >"$work/tiny.sql.gz"
out=$(problem "$work/tiny.sql.gz")
expect "dump: a near empty dump" "$out" '^it has [0-9]+ bytes only$'

# The records of a deploy.
p=0000000000000000000000000000000000000001
x=0000000000000000000000000000000000000002
good=$(dump good '-- MySQL dump 10.13\n' '-- Dump completed\n')
out=$(sha=$x run 'DEPLOY_STARTED=s1 DEPLOY_FROM=$(printf %040d 1) DEPLOY_DUMP_NAME=before-x.sql.gz; record_deploy 0 1; show_revision')
expect "records: what runs" "$out" '^~/web runs main \(0000000\), deployed [0-9T:Z-]+ by someone: ok\.$'
out=$(sha=$x run 'DEPLOY_STARTED=s2 DEPLOY_FROM=$DEPLOY_SHA DEPLOY_DUMP_NAME=again-x.sql.gz DEPLOY_STEP="drush deploy"; record_deploy 1 1; show_revision')
expect "records: a failure" "$out" 'deployed .* by someone: failed at drush deploy\.$'
history=$(cat "$HOME/.deploy/web.history")
expect "records: a header" "$history" '^# Deploys of ~/web .*tab-separated: started, finished, kind, result, commit, ref, from, dump, restored, by, run\.$'
expect "records: one line per deploy" "$(grep -vc '^#' <<<"$history")" '^2$'
expect "records: the columns" "$history" "^s1	[0-9T:Z-]+	deploy	ok	$x	main	$p	before-x.sql.gz		someone	https://example/runs/1$"
# Which dump restore-dump takes, with commits o, then p, then x, and z
# that never ran: the one taken when the website last left the commit it
# goes back to, else the one from before the running commit came.
o=$(printf 'a%.0s' {1..40}); p2=$(printf 'b%.0s' {1..40}); x2=$(printf 'c%.0s' {1..40}); z=$(printf 'd%.0s' {1..40})
for name in o p x x2 p2; do cp "$good" "$HOME/db-dumps/dump-$name.sql.gz"; done
line() {
  printf 's\tf\t%s\t%s\t%s\tref\t%s\t%s\t%s\tsomeone\t\n' "$@"
}
history() {
  { echo "# Deploys of ~/web"; cat; } >"$HOME/.deploy/web.history"
}
restore() {
  sha=$1 run "DEPLOY_FROM=$2 DEPLOY_PHASE=check; find_restore_dump; echo \"file \${DEPLOY_RESTORE_FILE##*/}\""
}
{ line deploy ok "$p2" "$o" dump-o.sql.gz ""; line deploy ok "$x2" "$p2" dump-p.sql.gz ""; } | history
out=$(restore "$p2" "$x2")
expect "restore: back one deploy" "$out" '^file dump-p\.sql\.gz$'
expect "restore: said" "$out" '^restore-dump: imports ~/db-dumps/dump-p\.sql\.gz, taken before ~/web went from bbbbbbb to ccccccc, before drush deploy\.$'
out=$(restore "$o" "$x2")
expect "restore: back two deploys, the dump from when o was left" "$out" '^file dump-o\.sql\.gz$'
out=$(restore "$z" "$x2")
expect "restore: to a commit that never ran, the dump from before the running one" "$out" '^file dump-p\.sql\.gz$'
# After a rollback from x to p, a rollback to o takes o's dump, not the
# one of x's database that the first rollback took.
{ line deploy ok "$p2" "$o" dump-o.sql.gz ""; line deploy ok "$x2" "$p2" dump-p.sql.gz ""
  line rollback ok "$p2" "$x2" dump-x.sql.gz dump-p.sql.gz; } | history
out=$(restore "$o" "$p2")
expect "restore: a second rollback goes back to o's database" "$out" '^file dump-o\.sql\.gz$'
out=$(restore "$p2" "$p2")
expect "restore: nothing to undo" "$out" 'runs bbbbbbb already: there is no deploy to undo'
expect "restore: nothing to undo fails" "$out" '^exit 1$'
# A rollback that stopped during its import: the next one imports that
# dump again.
{ line deploy ok "$x2" "$p2" dump-p.sql.gz ""; line rollback "failed at Restore ~/db-dumps/dump-p.sql.gz" "$p2" "$x2" dump-x.sql.gz dump-p.sql.gz; } | history
out=$(restore "$p2" "$p2")
expect "restore: after a failed import, its dump again" "$out" '^file dump-p\.sql\.gz$'
expect "restore: after a failed import, said" "$out" 'the dump of the last rollback to bbbbbbb, which failed at Restore ~/db-dumps/dump-p\.sql\.gz, before drush deploy\.$'
{ line rollback "failed at Restore ~/db-dumps/dump-p.sql.gz" "$p2" "$x2" dump-x.sql.gz dump-p.sql.gz; line deploy "failed at Database dump" "$p2" "$p2" "" ""; } | history
out=$(restore "$p2" "$p2")
expect "restore: only the last line counts" "$out" 'runs bbbbbbb already'
echo "# Deploys of ~/web" >"$HOME/.deploy/web.history"
out=$(restore "$p2" "$x2")
expect "restore: no record" "$out" 'names no dump taken when ~/web left bbbbbbb, nor one from before ccccccc was deployed.*Nothing was changed\.$'
{ line deploy ok "$x2" "$p2" dump-gone.sql.gz ""; } | history
out=$(restore "$p2" "$x2")
expect "restore: a dump that is gone" "$out" '::error::restore-dump: ~/db-dumps/dump-gone.sql.gz, taken before ~/web went from bbbbbbb to ccccccc, is gone \(dumps_keep\)'
out=$(restore "$p2" "")
expect "restore: no running commit" "$out" 'runs no commit yet'

# The time limits: the kind's minutes, timeout's arguments, the exit code
# passed on. A stand-in timeout records its arguments and fails as on a
# timeout, but at once: no message for that.
cat >"$work/bin/timeout" <<'EOF'
#!/usr/bin/env bash
echo "timeout $*" >>"$HOME/timeout.log"
exit 124
EOF
chmod +x "$work/bin/timeout"
out=$(PATH="$work/bin:$PATH" run 'DEPLOY_TIMEOUTS="fetch=3 drush=10"; limit drush echo hi')
expect "limit: timeout with the minutes in seconds" "$(cat "$HOME/timeout.log")" '^timeout -k 30 600 echo hi$'
expect "limit: the exit code passed on" "$out" '^exit 124$'
expect_not "limit: no message for a quick failure" "$out" 'ran longer'
out=$(PATH="$work/bin:$PATH" run 'DEPLOY_TIMEOUTS="fetch=3"; limit drush echo hi')
expect "limit: a kind without minutes runs without a limit" "$out" '^hi$'
out=$(run 'f() { echo "lock open: $(test -e /dev/fd/9 && echo yes || echo no)"; }; exec 9>"$HOME/lock"; limit drush bash -c "test -e /dev/fd/9 && echo held || echo closed"')
expect "limit: the command does not get the lock" "$out" '^closed$'

# Changed configuration and the status report, with a stand-in drush that
# answers from files.
site="$work/site"
mkdir -p "$site/vendor/bin"
cat >"$site/vendor/bin/drush" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  config:status) cat "$HOME/config-status" ;;
  core:requirements) cat "$HOME/requirements" ;;
  # One file per level: --severity=N reads watchdog-N.
  watchdog:show) for arg; do [[ $arg == --severity=* ]] && cat "$HOME/watchdog-${arg#--severity=}" 2>/dev/null; done; true ;;
  pm:list) printf '%s\n' node devel dblog ;;
esac
EOF
chmod +x "$site/vendor/bin/drush"
config() {
  run "cd '$site'; $1 check_config_changes"
}
printf 'system.site\tDifferent\nviews.view.content\tOnly in DB\n' >"$HOME/config-status"
out=$(config "")
expect "config: changes warn" "$out" '^::warning::Configuration was changed on ~/web since the last deploy; drush deploy overwrites it: system\.site, views\.view\.content\.$'
expect "config: a warning passes" "$out" '^exit 0$'
out=$(config "DEPLOY_CONFIG_CHANGES=stop;")
expect "config: stop stops" "$out" '^::error::Configuration was changed on the site since the last deploy.*Nothing was changed\.$'
expect "config: stop fails" "$out" '^exit 1$'
printf 'views.view.content\tOnly in DB\n' >"$HOME/.deploy/web.config-status"
out=$(config "")
expect "config: what differed after the last deploy does not count" "$out" 'overwrites it: system\.site\.$'
printf 'views.view.content\tOnly in DB\n' >"$HOME/config-status"
out=$(config "DEPLOY_CONFIG_CHANGES=stop;")
expect "config: nothing new" "$out" '^No configuration was changed on the site since the last deploy\.$'

after() {
  run "cd '$site'; status_before=\$'$1'; status_known=1; log_mark=$2; $3 checks_after"
}
printf '%s\n' 'Cron maintenance tasks' 'Trusted Host Settings' >"$HOME/requirements"
printf '12\tphp\tSomething broke\n9\tcron\tBefore the deploy\n' >"$HOME/watchdog-3"
printf '14\tphp\tCritical after\n' >"$HOME/watchdog-2"
printf '13\tnotice\tNot an error\n' >"$HOME/watchdog-5"
out=$(after 'Cron maintenance tasks' 10 "DEPLOY_DEV_MODULES='devel kint';")
expect "status: a new error warns" "$out" "^::warning::Drupal's status report on ~/web has errors it did not have before the deploy: Trusted Host Settings\\.$"
expect "status: errors logged since the deploy began" "$out" '^::warning::2 errors were logged on ~/web during the deploy'
expect "status: a critical error counts" "$out" '^14	php	Critical after$'
expect_not "status: a notice does not" "$out" 'Not an error'
expect_not "status: not the errors from before" "$out" 'Before the deploy'
expect "status: development modules" "$out" '^::warning::Development modules are on in staging \(~/web\): devel\.'
expect "status: the configuration kept for the next deploy" "$(cat "$HOME/.deploy/web.config-status")" '^views\.view\.content	Only in DB$'
out=$(after 'Cron maintenance tasks' 10 "DEPLOY_STATUS_REPORT=stop;")
expect "status: stop fails the deploy" "$out" "^::error::Drupal's status report on ~/web has errors it did not have before the deploy: Trusted Host Settings\\. The site runs"
out=$(after $'Cron maintenance tasks\nTrusted Host Settings' 14 "DEPLOY_STATUS_REPORT=stop;")
expect "status: no new error" "$out" "^Drupal's status report has no new errors\\.$"
expect "status: nothing logged since" "$out" '^No errors were logged during the deploy\.$'

# DRUPAL_ENVIRONMENT, by which Drupal picks its settings, names the
# environment the deploy goes to (staging in run()), exported for Drush and the
# cron jobs.
out=$(run 'unset DRUPAL_ENVIRONMENT; check_environment')
expect "environment: missing stops" "$out" '^::error::DRUPAL_ENVIRONMENT is missing in the login shell of .*: set it to staging in the website.s environment'
out=$(run 'unset DRUPAL_ENVIRONMENT; DRUPAL_ENVIRONMENT=staging; check_environment')
expect "environment: not exported stops" "$out" '^::error::DRUPAL_ENVIRONMENT is missing in the login shell'
out=$(run 'export DRUPAL_ENVIRONMENT=""; check_environment')
expect "environment: empty stops" "$out" '^::error::DRUPAL_ENVIRONMENT is missing in the login shell'
out=$(run 'export DRUPAL_ENVIRONMENT=production; check_environment')
expect "environment: another one stops" "$out" '^::error::DRUPAL_ENVIRONMENT is "production" for .*, but the deploy goes to staging'
out=$(run 'export DRUPAL_ENVIRONMENT=staging; check_environment')
expect "environment: the deploy's passes" "$out" '^exit 0$'

# The web root's .htaccess counts as a deploy's when its first line is a
# mark of the deploy's, from whichever file of the project.
htaccess="$work/htaccess"
printf '%s\n%s\n' "# Written by helga-agentur/drupal-deploy from deploy/apache-decoupled/routing.htaccess with port 3000; changes are overwritten." \
  'RewriteEngine on' >"$htaccess"
out=$(run 'routing_written "'"$htaccess"'"')
expect "routing mark: the deploy's" "$out" '^exit 0$'
printf '%s\n' "# Written by helga-agentur/drupal-deploy from deploy/routing.htaccess with port 3000; changes are overwritten." >"$htaccess"
out=$(run 'routing_written "'"$htaccess"'"')
expect "routing mark: the deploy's, from another file of the project" "$out" '^exit 0$'
for foreign in \
  "RewriteEngine on" \
  "# Written by helga-agentur/deploy from deploy/apache-decoupled/routing.htaccess with port 3000; changes are overwritten." \
  "# Written by helga-agentur/drupal-deploy from deploy/apache-decoupled/routing.htaccess" \
  "  # Written by helga-agentur/drupal-deploy from deploy/apache-decoupled/routing.htaccess with port 3000"; do
  printf '%s\n' "$foreign" >"$htaccess"
  out=$(run 'routing_written "'"$htaccess"'"')
  expect "routing mark: \"${foreign:0:60}…\" is not the deploy's" "$out" '^exit 1$'
done
printf '%s\n%s\n' 'RewriteEngine on' "# Written by helga-agentur/drupal-deploy from deploy/apache-decoupled/routing.htaccess with port 3000" >"$htaccess"
out=$(run 'routing_written "'"$htaccess"'"')
expect "routing mark: not on the first line" "$out" '^exit 1$'
: >"$htaccess"
out=$(run 'routing_written "'"$htaccess"'"')
expect "routing mark: an empty file is not the deploy's" "$out" '^exit 1$'

# The files that the deploy writes into Ops One's ~/cnf. Stand-ins: php
# complains about a line "broken" in a php.ini it scans and has the
# extensions folder $EXT_DIR; composer says each extension in $REQUIRE is
# missing unless a php.ini it scans loads it; sudo logs each call, and
# SUDO_DENY refuses, WAF_FAIL fails waf-apply, RELOAD_FAIL fails the reload
# and WAF_BUSY makes waf-apply find another apply that many times.
files="$work/files"
git init -q "$files"
in_files() {
  git -C "$files" add -A
  git -C "$files" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m "$1"
  git -C "$files" rev-parse HEAD
}
printf '{}\n' >"$files/composer.json"
printf '{}\n' >"$files/composer.lock"
no_files=$(in_files none)
mkdir -p "$files/deploy/modsecurity" "$files/deploy/php"
printf 'SecRule REQUEST_URI "@beginsWith /x" \\\n    "id:10001,phase:1,deny"\n' >"$files/deploy/modsecurity/waf.conf"
printf 'memory_limit = 512M\n' >"$files/deploy/php/php.ini"
with_files=$(in_files files)
printf 'memory_limit = 512M\nbroken\n' >"$files/deploy/php/php.ini"
broken_ini=$(in_files broken)
printf 'memory_limit = 512M\n' >"$files/deploy/php/php.ini"
printf '<IfModule security2_module>\nSecRuleEngine On\n</IfModule>\n  # indented\nInclude /etc/x.conf\n' >"$files/deploy/modsecurity/waf.conf"
bad_waf=$(in_files bad-waf)
cat >"$work/bin/php" <<'EOF'
#!/usr/bin/env bash
case "${2:-}" in
  *extension_dir*) echo "$EXT_DIR"; exit 0 ;;
esac
IFS=: read -ra dirs <<<"${PHP_INI_SCAN_DIR:-}"
if [ "${1:-}" = -m ]; then
  printf '[PHP Modules]\nCore\n'
  for dir in "${dirs[@]}"; do
    if [ -n "$dir" ]; then
      cat "$dir"/*.ini 2>/dev/null | sed -n 's/^extension = \(.*\)\.so$/\1/p'
    fi
  done
  printf '\n[Zend Modules]\n'
  exit 0
fi
for dir in "${dirs[@]}"; do
  if [ -n "$dir" ] && grep -qs '^broken' "$dir/php.ini"; then
    echo "PHP:  syntax error, unexpected end of file in $dir/php.ini on line 3"
  fi
done
EOF
cat >"$work/bin/composer" <<'EOF'
#!/usr/bin/env bash
loaded=" "
IFS=: read -ra dirs <<<"${PHP_INI_SCAN_DIR:-}"
for dir in "${dirs[@]}"; do
  if [ -n "$dir" ]; then
    loaded+="$(cat "$dir"/*.ini 2>/dev/null | sed -n 's/^extension = \(.*\)\.so$/\1/p' | tr '\n' ' ')"
  fi
done
echo "No vendor dir present, checking non-dev platform requirements from the lock file"
echo "php           8.5.13    success"
code=0
for extension in ${REQUIRE:-}; do
  if [[ $loaded == *" $extension "* ]]; then
    echo "ext-$extension    8.5.13    success"
  else
    echo "ext-$extension    n/a    __root__ requires ext-$extension (*)    missing "
    code=2
  fi
done
exit "$code"
EOF
cat >"$work/bin/sudo" <<'EOF'
#!/usr/bin/env bash
echo "sudo $*" >>"$SUDO_LOG"
[ "$1" = -n ] && shift
if [ "$1" = -l ]; then
  [ -z "${SUDO_DENY:-}" ]
  exit
fi
case "$*" in
  *waf-apply*)
    busy=$(cat "$SUDO_LOG.busy" 2>/dev/null || echo 0)
    if [ "$busy" -lt "${WAF_BUSY:-0}" ]; then
      echo $((busy + 1)) >"$SUDO_LOG.busy"
      echo "Another configtest is already running."
      exit 1
    fi
    if [ -n "${WAF_FAIL:-}" ]; then
      echo "Configuration test failed."
      exit 1
    fi
    echo "WAF configuration test successful. Configuration applied." ;;
  *reload*)
    [ -z "${RELOAD_FAIL:-}" ] ;;
esac
EOF
chmod +x "$work/bin/php" "$work/bin/composer" "$work/bin/sudo"
mkdir -p "$work/ext" "$work/etc-php"
touch "$work/ext/sodium.so" "$work/ext/redis.so"
export SUDO_LOG="$work/sudo.log" EXT_DIR="$work/ext"
opsone_scan=":$work/etc-php/:$HOME/cnf/"
cnf() {
  : >"$SUDO_LOG"
  rm -f "$SUDO_LOG.busy"
  sha=$1 PATH="$work/bin:$PATH" PHP_INI_SCAN_DIR=${SCAN-$opsone_scan} run "cd '$files'; DEPLOY_COMPOSER_DEV=0; export PHP_VERSION=php85; sleep() { :; }; $2"
}
rm -rf "$HOME/cnf"
mkdir -p "$HOME/cnf"

out=$(SCAN="" cnf "$no_files" 'settle_php; echo "ini=$DEPLOY_PHP_INI"')
expect "php: where PHP does not read ~/cnf, a commit without deploy/php/php.ini passes" "$out" '^ini=0$'
out=$(SCAN="" cnf "$with_files" settle_php)
expect "php: where PHP does not read ~/cnf, deploy/php/php.ini stops" "$out" "which PHP here does not read \(PHP_INI_SCAN_DIR\): the deploy supports websites of Ops One's Managed Server only"
out=$(SCAN="" REQUIRE=sodium cnf "$no_files" settle_php)
expect "php: where PHP does not read ~/cnf, a missing extension stops" "$out" 'does not meet what [0-9a-f]{7} requires'
out=$(cnf "$no_files" 'echo x >"$HOME/.deploy/x"; next_scan_dir "$HOME/.deploy/x"; echo "$DEPLOY_PHP_SCAN"')
expect "php: the PHP of the deploy reads its folder in place of ~/cnf" "$out" "^:$work/etc-php/:$HOME/\.deploy/php-ini$"
out=$(REQUIRE=sodium cnf "$with_files" 'settle_php; echo "ini=$DEPLOY_PHP_INI extensions=$DEPLOY_PHP_EXTENSIONS"; cat "$HOME/.deploy/php.ini.next"')
expect "php: an extension that Ops One has but does not load is loaded" "$out" '^ini=1 extensions=sodium$'
expect "php: the file starts with the mark" "$out" '^; Written by helga-agentur/drupal-deploy from deploy/php/php\.ini and composer\.lock'
expect "php: the file has deploy/php/php.ini" "$out" '^memory_limit = 512M$'
expect "php: the file loads the extension" "$out" '^extension = sodium\.so$'
expect_not "php: the folder for the check is gone" "$(ls -A "$HOME/.deploy")" '^php-ini$'
out=$(REQUIRE="sodium ldap" cnf "$with_files" settle_php)
expect "php: an extension Ops One lacks stops" "$out" 'ext-ldap +n/a'
expect "php: and says what the commit requires" "$out" 'does not meet what [0-9a-f]{7} requires'
expect_not "php: the extension that loads is not listed" "$out" 'ext-sodium'
out=$(cnf "$broken_ini" settle_php)
expect "php: a php.ini PHP cannot read stops" "$out" 'syntax error, unexpected end of file in ~/cnf/php\.ini on line 3'
expect "php: and says why" "$out" 'PHP does not start cleanly with what it would read after the deploy \(above\): the ~/cnf/php\.ini that the deploy writes'
printf '; comments only\n' >"$HOME/cnf/php.ini"
out=$(cnf "$no_files" 'settle_php; echo "ini=$DEPLOY_PHP_INI"')
expect "php: nothing to write leaves a ~/cnf/php.ini no deploy wrote" "$out" '^ini=0$'
printf '; Written by helga-agentur/drupal-deploy from deploy/php/php.ini and composer.lock: x\n' >"$HOME/cnf/php.ini"
out=$(cnf "$no_files" 'settle_php; echo "ini=$DEPLOY_PHP_INI"')
expect "php: a ~/cnf/php.ini of a deploy is kept in step" "$out" '^ini=1$'
out=$(run 'cnf_written waf.conf')
expect "php: a missing file is no deploy's" "$out" '^exit 1$'
printf '# Written by helga-agentur/drupal-deploy from deploy/modsecurity/waf.conf: x\n' >"$HOME/cnf/waf.conf"
out=$(run 'cnf_written waf.conf')
expect "waf: the mark is found" "$out" '^exit 0$'

out=$(cnf "$bad_waf" 'settle_php; check_server_files')
expect "waf: lines that waf-apply refuses stop before any change" "$out" 'waf-apply takes no such lines \(above\) from deploy/modsecurity/waf\.conf'
expect "waf: <IfModule> is refused" "$out" '^<IfModule security2_module>$'
expect "waf: Include is refused" "$out" '^Include /etc/x\.conf$'
expect "waf: an indented comment is refused" "$out" '^  # indented$'
expect_not "waf: a rule is taken" "$out" '^SecRuleEngine On$'
out=$(cnf "$with_files" 'settle_php; check_server_files')
expect "waf: a rule over two lines is taken" "$out" '^exit 0$'
expect "cnf: the checks ask sudo for waf-apply" "$(cat "$SUDO_LOG")" '^sudo -n -l /usr/local/vzscripts/waf-apply$'
expect "cnf: and for the reload of the website's PHP" "$(cat "$SUDO_LOG")" "^sudo -n -l /usr/sbin/service php85-$(id -un) reload$"
out=$(SUDO_DENY=1 cnf "$with_files" 'settle_php; check_server_files')
expect "cnf: no right to apply stops" "$out" 'may not run "sudo /usr/local/vzscripts/waf-apply", which applies ~/cnf/waf\.conf on Ops One'
out=$(cnf "$with_files" 'settle_php; unset PHP_VERSION; check_server_files')
expect "cnf: no PHP_VERSION stops" "$out" "PHP_VERSION, by which Ops One names the website's PHP, is missing"
out=$(REQUIRE=sodium cnf "$with_files" 'settle_php; check_server_files')
expect "cnf: the checks name the extensions the deploy loads" "$out" 'Ops One has installed but does not load: sodium\.$'
rm -f "$HOME/cnf/php.ini" "$HOME/cnf/waf.conf"
out=$(cnf "$no_files" 'settle_php; check_server_files')
expect "cnf: a commit without the files passes" "$out" '^exit 0$'
expect "cnf: a commit without the files asks nothing" "$(cat "$SUDO_LOG")" '^$'
rm -rf "$HOME/cnf"
out=$(cnf "$with_files" 'settle_php; check_server_files')
expect "cnf: no ~/cnf stops" "$out" "The deploy writes ~/cnf/waf\.conf for [0-9a-f]{7} \(from deploy/modsecurity/waf\.conf\), and this website lacks ~/cnf or cannot write it: the deploy supports websites of Ops One's Managed Server only"
mkdir -p "$HOME/cnf"

printf 'old rules\n' >"$HOME/cnf/waf.conf"
printf 'old settings\n' >"$HOME/cnf/php.ini"
out=$(WAF_FAIL=1 cnf "$with_files" 'apply_server_files')
expect "apply: a firewall file the server refuses stops" "$out" '"sudo /usr/local/vzscripts/waf-apply" failed: ~/cnf/waf\.conf is as it was before\. Nothing else was changed\.'
expect "apply: the refused firewall file is put back" "$(cat "$HOME/cnf/waf.conf")" '^old rules$'
expect "apply: php.ini waits for the firewall" "$(cat "$HOME/cnf/php.ini")" '^old settings$'
out=$(REQUIRE=sodium cnf "$with_files" 'apply_server_files; echo "changed=$DEPLOY_CHANGED"')
expect "apply: both are written" "$out" '^~/cnf/php\.ini written from deploy/php/php\.ini with sodium\.$'
expect "apply: a file no deploy wrote is kept" "$out" '^~/cnf/waf\.conf was not written by a deploy: kept as ~/\.deploy/cnf/waf\.conf\.[0-9]{8}T[0-9]{6}Z\.$'
expect "apply: kept as it was" "$(cat "$HOME"/.deploy/cnf/php.ini.*)" '^old settings$'
expect "apply: and applied" "$(cat "$SUDO_LOG")" "^sudo -n /usr/sbin/service php85-$(id -un) reload$"
expect "apply: the deploy counts as a change" "$out" '^changed=1$'
expect "apply: the firewall file is the commit's, with the mark" "$(head -n 1 "$HOME/cnf/waf.conf")" '^# Written by helga-agentur/drupal-deploy from deploy/modsecurity/waf\.conf'
expect "apply: the firewall file has the rule" "$(cat "$HOME/cnf/waf.conf")" 'id:10001'
expect_not "apply: nothing is left behind" "$(ls -A "$HOME/cnf" "$HOME/.deploy")" 'before|\.new$|\.next$|php-ini'
out=$(REQUIRE=sodium cnf "$with_files" 'DEPLOY_CHANGED=0; apply_server_files; echo "changed=$DEPLOY_CHANGED"')
expect "apply: waf-apply runs for an unchanged firewall file" "$(cat "$SUDO_LOG")" '^sudo -n /usr/local/vzscripts/waf-apply$'
expect_not "apply: an unchanged php.ini is not reloaded" "$(cat "$SUDO_LOG")" 'reload'
expect "apply: unchanged files are no change" "$out" '^changed=0$'
expect_not "apply: files of a deploy are not kept again" "$out" 'kept as'
out=$(REQUIRE=sodium WAF_BUSY=2 cnf "$with_files" 'apply_server_files')
expect "apply: waf-apply runs again while another runs" "$out" '^exit 0$'
expect "apply: three times" "$(grep -c 'waf-apply' "$SUDO_LOG")" '^3$'
printf 'other settings\n' >"$HOME/cnf/php.ini"
out=$(REQUIRE=sodium RELOAD_FAIL=1 cnf "$with_files" 'apply_server_files')
expect "apply: a failed reload stops" "$out" 'reload" failed: ~/cnf/php\.ini is as it was before\. Nothing else was changed\.'
expect "apply: and puts php.ini back" "$(cat "$HOME/cnf/php.ini")" '^other settings$'
expect "apply: and reloads PHP with it" "$(grep -c 'reload$' "$SUDO_LOG")" '^2$'
printf 'other rules\n' >"$HOME/cnf/waf.conf"
out=$(REQUIRE=sodium RELOAD_FAIL=1 cnf "$with_files" 'apply_server_files')
expect "apply: a failed reload names the firewall file that applies already" "$out" 'is as it was before, and ~/cnf/waf\.conf of [0-9a-f]{7} applies already\.'

# The review's cases: a reload that no deploy saw, waf-apply busy to the
# end, a ~/cnf/php.ini linked into a checkout, an extension loaded by hand,
# two rules with one id, and a failed dump after the files applied.
REQUIRE=sodium cnf "$with_files" 'apply_server_files' >/dev/null
rm -f "$HOME/.deploy/php.ini.applied"
out=$(REQUIRE=sodium cnf "$with_files" 'DEPLOY_CHANGED=0; apply_server_files; echo "changed=$DEPLOY_CHANGED"')
expect "apply: php.ini as the commit has it, but no deploy saw it applied, reloads" "$(cat "$SUDO_LOG")" 'reload$'
expect "apply: and says so" "$out" '^~/cnf/php\.ini is as the commit has it; no deploy saw it applied\.$'
expect "apply: the reload alone is no change" "$out" '^changed=0$'
printf 'other rules\n' >"$HOME/cnf/waf.conf"
out=$(REQUIRE=sodium WAF_BUSY=6 cnf "$with_files" 'apply_server_files')
expect "apply: waf-apply busy 6 times stops" "$out" '"sudo /usr/local/vzscripts/waf-apply" failed: ~/cnf/waf\.conf is as it was before\. Nothing else was changed\.'
expect "apply: after 6 tries" "$(grep -c 'waf-apply' "$SUDO_LOG")" '^6$'
expect "apply: and puts the firewall file back" "$(cat "$HOME/cnf/waf.conf")" '^other rules$'
mkdir -p "$work/checkout/deploy/php"
printf 'linked settings\n' >"$work/checkout/deploy/php/php.ini"
rm -f "$HOME/cnf/php.ini"
ln -s "$work/checkout/deploy/php/php.ini" "$HOME/cnf/php.ini"
rm -rf "$HOME/.deploy/cnf"
out=$(REQUIRE=sodium cnf "$with_files" 'apply_server_files')
expect "apply: a linked ~/cnf/php.ini is replaced" "$out" '^exit 0$'
expect "apply: by a file" "$([ -L "$HOME/cnf/php.ini" ] && echo link || head -n 1 "$HOME/cnf/php.ini")" '^; Written by helga-agentur/drupal-deploy'
expect "apply: the link's file is kept as it was" "$(cat "$work/checkout/deploy/php/php.ini")" '^linked settings$'
expect "apply: its content is kept" "$(cat "$HOME"/.deploy/cnf/php.ini.*)" '^linked settings$'
expect_not "apply: no link is kept" "$(find "$HOME/.deploy/cnf" -type l)" '.'
printf 'extension = redis.so\n' >"$HOME/cnf/php.ini"
out=$(REQUIRE=sodium cnf "$with_files" 'settle_php')
expect "php: an extension that a ~/cnf/php.ini of no deploy loads, and the deploy's would not, stops" "$out" 'PHP loads redis now, and would not with the ~/cnf/php\.ini that the deploy writes: require each in composer\.json \(such as "ext-redis": "\*"\)'
out=$(REQUIRE="sodium redis" cnf "$with_files" 'settle_php; echo "extensions=$DEPLOY_PHP_EXTENSIONS"')
expect "php: required in composer.lock, the deploy loads it" "$out" '^extensions=sodium redis$'
printf '; Written by helga-agentur/drupal-deploy from deploy/php/php.ini and composer.lock: x\nextension = redis.so\n' >"$HOME/cnf/php.ini"
out=$(REQUIRE=sodium cnf "$with_files" 'settle_php')
expect "php: from a ~/cnf/php.ini of a deploy, the commit may drop an extension" "$out" '^exit 0$'
printf 'SecRule A "@rx x" "id:10001,phase:1,deny"\nSecRule B "@rx y" \\\n    "id:10001,\\\n    phase:1,deny"\n#SecRule C "@rx z" "id:10002,phase:1,deny"\nSecRule D "@rx z" "id:10002,phase:1,deny,msg:\x27Invalid: 10002\x27"\nSecRule E "@rx z" "phase:1,deny, id:\x2710003\x27"\nSecRule F "@rx z" "id:10003,phase:1,deny"\n' >"$files/deploy/modsecurity/waf.conf"
twice=$(in_files twice)
out=$(cnf "$twice" 'settle_php; check_server_files')
expect "waf: two rules with one id stop" "$out" 'Rules of deploy/modsecurity/waf\.conf share an id, which Apache.s test refuses: 10001 10003\.'
expect_not "waf: a rule in a comment does not count" "$out" '10002'
printf 'SecRule A "@rx x" "id:10001,phase:1,deny"\r\n\r\n   \n' >"$files/deploy/modsecurity/waf.conf"
crlf=$(in_files crlf)
out=$(cnf "$crlf" 'settle_php; check_server_files')
expect "waf: a carriage return is named" "$out" 'ends with a carriage return: save the file with Unix line ends'
expect "waf: a line of spaces is named" "$out" '^\(a line of spaces only\)$'
out=$(cnf "$with_files" 'DEPLOY_CNF_APPLIED="~/cnf/waf.conf"; dump_failed 1 "The database dump failed."')
expect "dump: a failed dump names the files that apply already" "$out" 'The database dump failed\. Only ~/cnf/waf\.conf of [0-9a-f]{7} applies already\.'

# Drupal's status report protects a site folder and in it settings.php,
# settings.local.php and services.yml; the deploy lifts that and sets it
# again.
sites="$HOME/web/web/sites"
mkdir -p "$sites/default" "$sites/other"
touch "$sites/default/settings.php" "$sites/default/settings.local.php" "$sites/default/services.yml" \
  "$sites/default/default.services.yml" "$sites/other/settings.local.php"
out=$(run 'DEPLOY_DOCROOT=web; site_permissions a-w; ls -ld "$HOME/web/web/sites/default" "$HOME"/web/web/sites/default/* "$HOME/web/web/sites/other/settings.local.php" | awk "{print \$1, \$NF}"')
expect "protection: the site folder" "$out" "^dr-x.*/sites/default$"
for file in settings.php settings.local.php services.yml; do
  expect "protection: $file" "$out" "^-r--.*/sites/default/$file$"
done
expect "protection: core's default.services.yml stays writable" "$out" '^-rw-.*/default\.services\.yml$'
expect "protection: a folder without settings.php is no site" "$out" '^-rw-.*/sites/other/settings\.local\.php$'
out=$(run 'DEPLOY_DOCROOT=web; site_permissions u+w; ls -ld "$HOME/web/web/sites/default" "$HOME"/web/web/sites/default/* | awk "{print \$1, \$NF}"')
expect "protection lifted: the site folder" "$out" "^drwx.*/sites/default$"
expect "protection lifted: settings.local.php" "$out" "^-rw-.*/sites/default/settings\.local\.php$"
chmod -R u+w "$HOME/web"
rm -rf "$HOME/web"

# The services files that Drupal reads in the environment (staging in
# run()): project.services.yml and staging.services.yml in assets/scaffold/.
services="$work/services"
git init -q "$services"
for file in assets/scaffold/project.services.yml assets/scaffold/staging.services.yml \
  assets/scaffold/production.services.yml assets/scaffold/local.services.yml \
  assets/scaffold/sub/staging.services.yml assets/staging.services.yml settings/staging.services.yml \
  web/sites/default/staging.services.yml; do
  mkdir -p "$services/$(dirname "$file")"
  printf 'parameters: {}\n' >"$services/$file"
done
in_services() {
  git -C "$services" add -A
  git -C "$services" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q --allow-empty -m "$1"
  git -C "$services" rev-parse HEAD
}
listed=$(in_services listed)
out=$(sha=$listed run "cd '$services'; DEPLOY_DOCROOT=web; services_files")
expect "services: the project's file" "$out" '^assets/scaffold/project\.services\.yml$'
expect "services: the environment's file" "$out" '^assets/scaffold/staging\.services\.yml$'
expect_not "services: no other environment's file, nor one outside assets/scaffold/" "$out" 'production|local|/sub/|^assets/staging|^settings/|^web/'
out=$(sha=$listed run "cd '$services'; DEPLOY_DOCROOT=web; check_services_files")
expect "services: without Symfony YAML in the checkout, not checked" "$out" 'The services files are not checked: the checkout has no Symfony YAML yet\.'
expect "services: without Symfony YAML in the checkout, the deploy goes on" "$out" '^exit 0$'

# The check with Symfony's YAML parser, where there is PHP and Composer
# can fetch it.
yaml="$work/yaml"
mkdir -p "$yaml"
if command -v php >/dev/null 2>&1 && command -v composer >/dev/null 2>&1 &&
  COMPOSER_HOME="$work/composer-home" composer require --quiet --no-interaction --working-dir="$yaml" symfony/yaml >/dev/null 2>&1; then
  mkdir -p "$services/vendor/symfony"
  ln -s "$yaml/vendor/symfony/yaml" "$services/vendor/symfony/yaml"
  printf '/vendor/\n' >"$services/.gitignore"
  services_check() {
    sha=$1 run "cd '$services'; DEPLOY_DOCROOT=web; check_services_files"
  }
  services_lock() {
    printf '{"packages": [{"name": "drupal/core", "version": "%s"}]}\n' "$1" >"$services/composer.lock"
  }
  services_lock 11.4.6
  printf 'parameters:\n  twig.config:\n    debug: false\n    auto_reload: null\n    cache: true\nservices:\n  example:\n    class: \\Drupal\\example\\Example\n' >"$services/assets/scaffold/project.services.yml"
  printf '# Nothing differs yet.\n' >"$services/assets/scaffold/staging.services.yml"
  printf 'parameters:\n  broken: [\n' >"$services/assets/scaffold/production.services.yml"
  out=$(services_check "$(in_services good)")
  expect "services: good files parse" "$out" '^The services files parse: assets/scaffold/project\.services\.yml assets/scaffold/staging\.services\.yml\.$'
  expect "services: another environment's file is not read" "$out" '^exit 0$'
  printf 'parameters:\n  a: 1\nparameters:\n  b: 2\n' >"$services/assets/scaffold/staging.services.yml"
  out=$(services_check "$(in_services repeated)")
  expect "services: a repeated key is named" "$out" '^assets/scaffold/staging\.services\.yml: Duplicate key "parameters"'
  expect "services: a repeated key stops" "$out" '^::error::A services file of [0-9a-f]{7} does not parse as Drupal reads it \(above\)'
  printf 'twig.config:\n  debug: true\n' >"$services/assets/scaffold/staging.services.yml"
  out=$(services_check "$(in_services top)")
  expect "services: a parameter without parameters stops" "$out" '^assets/scaffold/staging\.services\.yml: Drupal takes only parameters and services at the top, not twig\.config\.$'
  printf 'parameters: debug\n' >"$services/assets/scaffold/staging.services.yml"
  out=$(services_check "$(in_services scalar)")
  expect "services: parameters that are no map stop" "$out" '^assets/scaffold/staging\.services\.yml: parameters holds no map\.$'
  printf 'parameters:\n\ttwig.config: {}\n' >"$services/assets/scaffold/staging.services.yml"
  out=$(services_check "$(in_services tab)")
  expect "services: a tab stops" "$out" '^assets/scaffold/staging\.services\.yml: .*'
  expect "services: a tab stops the deploy" "$out" '^exit 1$'
  printf 'debug\n' >"$services/assets/scaffold/staging.services.yml"
  out=$(services_check "$(in_services text)")
  expect "services: text alone stops" "$out" '^assets/scaffold/staging\.services\.yml: it holds no map of parameters and services\.$'
  printf 'parameters:\n  mode: !php/const PHP_INT_MAX\n  other: !php/const \\Drupal\\example\\Example::MODE\n' >"$services/assets/scaffold/staging.services.yml"
  out=$(services_check "$(in_services constant)")
  expect "services: before Drupal 11.5, a constant stops" "$out" '^assets/scaffold/staging\.services\.yml: .*PARSE_CONSTANT'
  services_lock 11.5.0
  out=$(services_check "$(in_services constant-11.5)")
  expect "services: from Drupal 11.5, a constant whose class is not here is left" "$out" '^assets/scaffold/staging\.services\.yml: not checked from its constant on, whose class is not loaded here\.$'
  expect "services: from Drupal 11.5, constants pass" "$out" '^exit 0$'
  printf 'parameters:\n  object: !php/object O:8:"stdClass":0:{}\n' >"$services/assets/scaffold/staging.services.yml"
  out=$(services_check "$(in_services object)")
  expect "services: an object stops" "$out" '^exit 1$'
  rm "$services/assets/scaffold/staging.services.yml"
  ln -s project.services.yml "$services/assets/scaffold/staging.services.yml"
  out=$(services_check "$(in_services link)")
  expect "services: a link is left out" "$out" '^The services files parse: assets/scaffold/project\.services\.yml\.$'
  rm "$services/assets/scaffold/staging.services.yml"
  rm -rf "$services/vendor" "$services/.gitignore"
else
  echo "Skipped the services files' parse: no PHP, or Composer could not fetch symfony/yaml."
fi
# What keeps the check from running only warns: a parser that breaks.
if command -v php >/dev/null 2>&1; then
  mkdir -p "$services/vendor/symfony/yaml"
  printf '%s\n' '<?php namespace Symfony\Component\Yaml; class Yaml { const PARSE_EXCEPTION_ON_INVALID_TYPE = 2; const PARSE_CUSTOM_TAGS = 512; const PARSE_CONSTANT = 256; }' >"$services/vendor/symfony/yaml/Yaml.php"
  printf '%s\n' '<?php namespace Symfony\Component\Yaml; class Parser { public function parse($value, $flags) { return missing_function(); } }' >"$services/vendor/symfony/yaml/Parser.php"
  out=$(sha=$listed run "cd '$services'; DEPLOY_DOCROOT=web; check_services_files")
  expect "services: a broken parser is named" "$out" 'Error: Call to undefined function'
  expect "services: a broken parser warns" "$out" '^::warning::The services files of ~/web could not be checked \(above\)\.$'
  expect "services: a broken parser does not stop" "$out" '^exit 0$'
  rm -rf "$services/vendor"
else
  echo "Skipped the services files' warning: no PHP."
fi

# The copies that Composer's scaffold wrote from the project's files for
# the commit before and that the commit checked out no longer maps are
# removed after composer install, where they still hold what they were
# copied from: not a file git tracks, a link, an addition to a package's
# file, a file left to the server (overwrite false, skip), a path with "."
# or "..", one still mapped or one written anew. Read with PHP.
if command -v php >/dev/null 2>&1; then
  stale="$work/stale"
  git init -q "$stale"
  in_stale() {
    printf '%s\n' "$2" >"$stale/composer.json"
    git -C "$stale" add -A
    git -C "$stale" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m "$1"
    git -C "$stale" rev-parse HEAD
  }
  mkdir -p "$stale/assets/scaffold"
  for name in settings.php production.services.yml local.services.yml "my site.services.yml" htaccess web.config \
    tracked.php editorconfig edited.yml once.yml skip.yml outside.txt dot.txt link.yml; do
    echo "from $name" >"$stale/assets/scaffold/$name"
  done
  before=$(in_stale before '{"extra": {"drupal-scaffold": {"locations": {"web-root": "./web/"}, "file-mapping": {
    "[web-root]/sites/default/settings.php": "assets/scaffold/settings.php",
    "[web-root]/sites/default/production.services.yml": "assets/scaffold/production.services.yml",
    "[web-root]/sites/default/local.services.yml": {"path": "./assets/scaffold/local.services.yml", "overwrite": true},
    "[web-root]/sites/default/my site.services.yml": "assets/scaffold/my site.services.yml",
    "[web-root]/.htaccess": "assets/scaffold/htaccess",
    "[web-root]/robots.txt": {"append": "assets/scaffold/append.robots.txt"},
    "[web-root]/web.config": "assets/scaffold/web.config",
    "[web-root]/sites/default/tracked.php": "assets/scaffold/tracked.php",
    "[project-root]/.editorconfig": "assets/scaffold/editorconfig",
    "[web-root]/sites/default/edited.yml": "assets/scaffold/edited.yml",
    "[web-root]/sites/default/once.yml": {"path": "assets/scaffold/once.yml", "overwrite": false},
    "[web-root]/sites/default/skip.yml": {"path": "assets/scaffold/skip.yml", "mode": "skip"},
    "[web-root]/sites/default/link.yml": "assets/scaffold/link.yml",
    "[web-root]/../outside.txt": "assets/scaffold/outside.txt",
    "[web-root]/sites/default/./dot.txt": "assets/scaffold/dot.txt",
    "[project-root]/tmp/abs.txt": "/etc/hostname"}}}}')
  mkdir -p "$stale/web/sites/default"
  echo "from tracked.php" >"$stale/web/sites/default/tracked.php"
  git -C "$stale" add web/sites/default/tracked.php
  after=$(in_stale after '{"extra": {"drupal-scaffold": {"locations": {"web-root": "web"}, "file-mapping": {
    "[web-root]/sites/default/settings.php": {"path": "assets/scaffold/settings.php"},
    "[web-root]/.htaccess": {"append": "assets/scaffold/append.htaccess"},
    "[web-root]/web.config": false}}}}')
  for name in settings.php production.services.yml local.services.yml "my site.services.yml" edited.yml once.yml skip.yml dot.txt; do
    cp "$stale/assets/scaffold/$name" "$stale/web/sites/default/$name"
  done
  cp "$stale/assets/scaffold/htaccess" "$stale/web/.htaccess"
  cp "$stale/assets/scaffold/web.config" "$stale/web/web.config"
  cp "$stale/assets/scaffold/editorconfig" "$stale/.editorconfig"
  cp "$stale/assets/scaffold/outside.txt" "$stale/outside.txt"
  echo 'edited on the server' >>"$stale/web/sites/default/edited.yml"
  ln -s ../../../assets/scaffold/link.yml "$stale/web/sites/default/link.yml"
  echo 'core' >"$stale/web/robots.txt"
  stale_files() {
    sha=$1 run "cd '$stale'; remove_stale_scaffold $2; find . -path ./.git -prune -o -path ./assets -prune -o \( -type f -o -type l \) -print | sort"
  }
  out=$(stale_files "$after" "$before")
  expect "stale: a services file no longer mapped is removed" "$out" '^Removed web/sites/default/production\.services\.yml: Composer.s scaffold wrote it from assets/scaffold/production\.services\.yml for [0-9a-f]{7}, and composer\.json no longer maps it\.$'
  expect "stale: one mapped with path and ./ is removed" "$out" '^Removed web/sites/default/local\.services\.yml: '
  expect "stale: a name with a space is removed" "$out" '^Removed web/sites/default/my site\.services\.yml: '
  expect "stale: one mapped to false is removed" "$out" '^Removed web/web\.config: '
  expect "stale: one below the project root is removed" "$out" '^Removed \.editorconfig: '
  for kept in web/sites/default/settings.php web/.htaccess web/robots.txt web/sites/default/tracked.php \
    web/sites/default/edited.yml web/sites/default/once.yml web/sites/default/skip.yml web/sites/default/link.yml \
    outside.txt web/sites/default/dot.txt; do
    expect "stale: $kept stays" "$out" "^\\./${kept//./\\.}\$"
  done
  expect_not "stale: nothing else is removed" "$out" '^Removed (web/sites/default/(settings|tracked|edited|once|skip|link|dot)|web/(\.htaccess|robots)|outside|tmp/)'
  expect "stale: the removal ends well" "$out" '^exit 0$'
  for name in production.services.yml local.services.yml; do
    cp "$stale/assets/scaffold/$name" "$stale/web/sites/default/$name"
  done
  out=$(stale_files "$after" "''")
  expect_not "stale: without a commit before, nothing is removed" "$out" '^Removed'
  out=$(stale_files "$after" "$after")
  expect_not "stale: from the same commit, nothing is removed" "$out" '^Removed'
  out=$(stale_files "$after" 0123456789012345678901234567890123456789)
  expect_not "stale: from a commit not here, nothing is removed" "$out" '^Removed'
  expect "stale: from a commit not here, the deploy goes on" "$out" '^exit 0$'
  broken=$(in_stale broken '{"extra": {"drupal-scaffold": {"file-mapping": {},}}}')
  out=$(stale_files "$broken" "$before")
  expect_not "stale: when composer.json of the commit is no JSON, nothing is removed" "$out" '^Removed'
  expect "stale: when composer.json of the commit is no JSON, the deploy goes on" "$out" '^exit 0$'
  git -C "$stale" rm -q composer.json
  git -C "$stale" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m none
  out=$(stale_files "$(git -C "$stale" rev-parse HEAD)" "$before")
  expect_not "stale: without composer.json in the commit, nothing is removed" "$out" '^Removed'
  out=$(stale_files "$after" "$broken")
  expect_not "stale: when composer.json before is no JSON, nothing is removed" "$out" '^Removed'
  expect "stale: when composer.json before is no JSON, the deploy goes on" "$out" '^exit 0$'
else
  echo "Skipped the removal of the scaffold's old copies: no PHP."
fi

echo "$passed passed, $failed failed."
[ "$failed" = 0 ]
