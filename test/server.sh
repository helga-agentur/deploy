#!/usr/bin/env bash
# Checks parts of server/common.sh and server/drupal.sh without a server:
# the order of commits, the check of a dump, the records of the deploys and
# the dump a rollback restores, the time limits, the checks of changed
# configuration and of the status report with a stand-in drush, and the
# marks of the web root's .htaccess.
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

check() {
  local name=$1 actual=$2 expected=$3
  if [ "$actual" = "$expected" ]; then
    passed=$((passed + 1))
  else
    failed=$((failed + 1))
    echo "FAIL: $name"
    echo "  expected: $expected"
    echo "  actual:   $actual"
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
  (
    set -euo pipefail
    # shellcheck source=../server/common.sh
    . "$package_dir/server/common.sh"
    # shellcheck source=../server/drupal.sh
    . "$package_dir/server/drupal.sh"
    DEPLOY_ENVIRONMENT=stage DEPLOY_PATH=web DEPLOY_REF=main DEPLOY_SHA=${sha:-} DEPLOY_PHASE=deploy
    DEPLOY_ROLLBACK=0 DEPLOY_OLDER_CODE=stop DEPLOY_CONFIG_CHANGES=warn DEPLOY_STATUS_REPORT=warn
    DEPLOY_DEV_MODULES="" DEPLOY_TIMEOUTS="" DEPLOY_ACTOR=someone DEPLOY_RUN_URL=https://example/runs/1
    short=${sha:0:7}
    eval "$1"
  ) 2>&1 && echo "exit 0" || echo "exit $?"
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
expect "status: development modules" "$out" '^::warning::Development modules are on in stage \(~/web\): devel\.'
expect "status: the configuration kept for the next deploy" "$(cat "$HOME/.deploy/web.config-status")" '^views\.view\.content	Only in DB$'
out=$(after 'Cron maintenance tasks' 10 "DEPLOY_STATUS_REPORT=stop;")
expect "status: stop fails the deploy" "$out" "^::error::Drupal's status report on ~/web has errors it did not have before the deploy: Trusted Host Settings\\. The site runs"
out=$(after $'Cron maintenance tasks\nTrusted Host Settings' 14 "DEPLOY_STATUS_REPORT=stop;")
expect "status: no new error" "$out" "^Drupal's status report has no new errors\\.$"
expect "status: nothing logged since" "$out" '^No errors were logged during the deploy\.$'

# The web root's .htaccess counts as a deploy's when a line of it is a
# mark of any version (each wrote it as the first line):
# helga-agentur/deploy up to v0.2.0, conf/ up to v0.5.0.
htaccess="$work/htaccess"
for mark in \
  "# Written by helga-agentur/deploy from conf/routing.htaccess with port 3000; changes are overwritten." \
  "# Written by helga-agentur/drupal-deploy from conf/routing.htaccess with port 41387; changes are overwritten." \
  "# Written by helga-agentur/drupal-deploy from deploy/routing.htaccess with port 3000; changes are overwritten."; do
  printf '%s\n%s\n' "$mark" 'RewriteEngine on' >"$htaccess"
  out=$(run 'routing_written "'"$htaccess"'"')
  expect "routing mark: ${mark:12:50}… is a deploy's" "$out" '^exit 0$'
done
for foreign in \
  "RewriteEngine on" \
  "# Written by someone from deploy/routing.htaccess" \
  "# Written by helga-agentur/drupal-deploy from deploy/routing.htaccess.bak" \
  "  # Written by helga-agentur/drupal-deploy from deploy/routing.htaccess"; do
  printf '%s\n' "$foreign" >"$htaccess"
  out=$(run 'routing_written "'"$htaccess"'"')
  expect "routing mark: \"$foreign\" is not a deploy's" "$out" '^exit 1$'
done

# What the routing step writes first: the mark, which this version knows,
# and v0.5.0's, which v0.3.0 to v0.5.0 look for (grep -F) in a rollback to
# one of their tags; in a rollback to a commit with conf/ the mark is
# theirs already.
out=$(run 'DEPLOY_APP_PORT=41387; routing_head >"'"$htaccess"'"; routing_written "'"$htaccess"'"')
expect "routing head: a deploy's" "$out" '^exit 0$'
check "routing head: the mark first" "$(head -n 1 "$htaccess")" \
  "# Written by helga-agentur/drupal-deploy from deploy/routing.htaccess with port 41387; changes are overwritten."
check "routing head: v0.5.0 accepts it" \
  "$(grep -cF "# Written by helga-agentur/drupal-deploy from conf/routing.htaccess" "$htaccess")" 1
out=$(run 'DEPLOY_APP_PORT=3000; DEPLOY_FILES=conf; routing_head >"'"$htaccess"'"')
check "routing head, rollback to conf/: the old mark alone" "$(cat "$htaccess")" \
  "# Written by helga-agentur/drupal-deploy from conf/routing.htaccess with port 3000; changes are overwritten."

echo "$passed passed, $failed failed."
[ "$failed" = 0 ]
