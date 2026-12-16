#!/usr/bin/env bash
# Checks the cron jobs step of server/drupal.sh without a server: a stand-in
# crontab command keeps the crontab in a file, and the written jobs run
# through sh, as cron runs them, and through a cron shell that splits and
# evaluates the line again, as some hosters set one.
# Run: bash test/crontab.sh

set -euo pipefail

package_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
passed=0
failed=0

# The home of the website's user, with an empty login profile.
export HOME="$work/home"
mkdir -p "$HOME/.deploy" "$HOME/project/vendor/bin" "$HOME/project/.git" "$work/bin"
: >"$HOME/.bash_profile"

# crontab -l prints the crontab or says there is none; crontab <file> takes
# the file and counts the writes. CRONTAB_BROKEN makes -l fail otherwise.
cat >"$work/bin/crontab" <<'EOF'
#!/usr/bin/env bash
if [ "$1" = -l ]; then
  if [ -n "${CRONTAB_BROKEN:-}" ]; then
    echo "crontab: cannot open your crontab: Permission denied" >&2
    exit 1
  fi
  [ -f "$CRONTAB_FILE" ] || { echo "no crontab for $(id -un)" >&2; exit 1; }
  cat "$CRONTAB_FILE"
else
  cp "$1" "$CRONTAB_FILE"
  echo x >>"$CRONTAB_FILE.writes"
fi
EOF
chmod +x "$work/bin/crontab"
export PATH="$work/bin:$PATH"
export CRONTAB_FILE="$work/crontab"

# The project's drush: says where it runs and with what, fails on "fail".
cat >"$HOME/project/vendor/bin/drush" <<'EOF'
#!/usr/bin/env bash
echo "drush in $PWD: $*" >>"$HOME/drush.log"
if [ "${1:-}" = fail ]; then
  echo "drush says no"
  exit 3
fi
echo "drush output"
EOF
chmod +x "$HOME/project/vendor/bin/drush"

# A cron shell that splits the command and evaluates it again.
printf '%s\n' 'shift' 'eval $@ 2>&1' >"$work/eval-shell"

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

# Runs the step in a subshell, as the deploy does: $1 the jobs (DEPLOY_CRON).
run_step() {
  (
    # shellcheck source=../server/common.sh
    . "$package_dir/server/common.sh"
    # shellcheck source=../server/drupal.sh
    . "$package_dir/server/drupal.sh"
    DEPLOY_PATH=project DEPLOY_CRON=$1
    cron_jobs
  ) 2>&1
}

writes() {
  if [ -f "$CRONTAB_FILE.writes" ]; then wc -l <"$CRONTAB_FILE.writes" | tr -d ' '; else echo 0; fi
}

# A project without jobs leaves a user without a crontab alone.
out=$(run_step "")
check "no jobs, no crontab: nothing to say" "$out" ""
check "no jobs, no crontab: nothing written" "$(writes)" 0

# The hoster's lines and another checkout's jobs stay.
printf '%s\n' 'SHELL=/usr/local/bin/cron-shell' '' '10 2 * * * own-job' \
  '# BEGIN helga-agentur/drupal-deploy: ~/project-preview, from conf/crontab; each deploy overwrites these lines.' \
  '* * * * * other' '# END helga-agentur/drupal-deploy: ~/project-preview' >"$CRONTAB_FILE"
before=$(cat "$CRONTAB_FILE")
out=$(run_step "")
check "no jobs, a crontab without the marks: untouched" "$(cat "$CRONTAB_FILE")" "$before"

jobs=$'*/5 * * * *\tdrush cron\n@hourly\tdrush php:eval \'echo "a  b";\''
out=$(run_step "$jobs")
check "jobs: the step lists them" "$(grep -v '^::' <<<"$out")" $'*/5 * * * * drush cron\n@hourly drush php:eval \'echo "a  b";\'\nThe crontab of '"$(id -un)"' is written.'
check "jobs: the lines before stay" "$(head -n 6 "$CRONTAB_FILE")" "$before"
check "jobs: start mark" "$(sed -n 7p "$CRONTAB_FILE")" \
  '# BEGIN helga-agentur/drupal-deploy: ~/project, from deploy/crontab; each deploy overwrites these lines.'
check "jobs: end mark last" "$(tail -n 1 "$CRONTAB_FILE")" '# END helga-agentur/drupal-deploy: ~/project'
check "jobs: two lines between the marks" "$(sed -n '8,$p' "$CRONTAB_FILE" | grep -c '^[^#]')" 2
check "jobs: one write" "$(writes)" 1

out=$(run_step "$jobs")
check "the same jobs again: said" "$(grep -v '^::' <<<"$out" | tail -n 1)" 'The crontab holds these jobs already.'
check "the same jobs again: not written" "$(writes)" 1

out=$(run_step $'0 3 * * *\tdrush new')
check "other jobs: replace the old ones" "$(grep -c 'drush cron' "$CRONTAB_FILE" || true)" 0
check "other jobs: the new one is in" "$(grep -c "'drush new'" "$CRONTAB_FILE")" 1
check "other jobs: the other checkout's stay" "$(grep -c '^\* \* \* \* \* other$' "$CRONTAB_FILE")" 1
check "other jobs: one start mark" "$(grep -c '^# BEGIN helga-agentur/drupal-deploy: ~/project,' "$CRONTAB_FILE")" 1

out=$(run_step "")
check "no jobs any more: said" "$(grep -c 'has no jobs any more' <<<"$out")" 1
check "no jobs any more: the marked lines go" "$(cat "$CRONTAB_FILE")" "$before"

printf '%s\n' 'SHELL=/bin/sh' '# BEGIN helga-agentur/drupal-deploy: ~/project, from conf/crontab' '* * * * * x' >"$CRONTAB_FILE"
out=$(run_step "$jobs" || true)
check "a start mark without its end: refused" "$(grep -c 'without its end' <<<"$out")" 1
check "a start mark without its end: untouched" "$(sed -n 3p "$CRONTAB_FILE")" '* * * * * x'

# The check before the checkout names that nothing changed.
out=$(
  (
    . "$package_dir/server/common.sh"
    . "$package_dir/server/drupal.sh"
    DEPLOY_PATH=project DEPLOY_CRON=$jobs
    cron_read "Nothing was changed."
  ) 2>&1 || true
)
check "the check before the checkout: refused, nothing changed" "$(grep -c 'without its end.*Nothing was changed\.' <<<"$out")" 1

printf '%s\n' "* * * * * echo '# BEGIN helga-agentur/drupal-deploy: ~/project, a mark inside a line'" >"$CRONTAB_FILE"
before=$(cat "$CRONTAB_FILE")
out=$(run_step "")
check "a mark inside a line is no mark: nothing to say" "$out" ""
check "a mark inside a line is no mark: untouched" "$(cat "$CRONTAB_FILE")" "$before"

# The marks of v0.2.0 name the action helga-agentur/deploy. A server that
# went from v0.2.0 to a later version may hold such a block and a newer one
# of the same checkout: both go, and another checkout's old block stays.
v2_block() {
  printf '%s\n' "# BEGIN helga-agentur/deploy: ~/$1, from conf/crontab; each release overwrites these lines." "$2" \
    "# END helga-agentur/deploy: ~/$1"
}
{
  echo 'SHELL=/bin/sh'
  v2_block project '*/5 * * * * old-job'
  v2_block project-preview '* * * * * preview-job'
  printf '%s\n' '# BEGIN helga-agentur/drupal-deploy: ~/project, from conf/crontab; each deploy overwrites these lines.' \
    '* * * * * newer-job' '# END helga-agentur/drupal-deploy: ~/project'
} >"$CRONTAB_FILE"
out=$(run_step "$jobs")
check "v0.2.0 and later blocks: their jobs go" "$(grep -cE 'old-job|newer-job' "$CRONTAB_FILE" || true)" 0
check "v0.2.0 and later blocks: the checkout's marks are the new block's two" \
  "$(grep -cE '^# (BEGIN|END) helga-agentur/(drupal-)?deploy: ~/project(,|$)' "$CRONTAB_FILE")" 2
check "v0.2.0 and later blocks: one new block" \
  "$(grep -c '^# BEGIN helga-agentur/drupal-deploy: ~/project, from deploy/crontab; ' "$CRONTAB_FILE")" 1
check "v0.2.0 and later blocks: another checkout's stay" "$(grep -c '^\* \* \* \* \* preview-job$' "$CRONTAB_FILE")" 1
{
  echo 'SHELL=/bin/sh'
  v2_block project '*/5 * * * * old-job'
  v2_block project-preview '* * * * * preview-job'
} >"$CRONTAB_FILE"
out=$(run_step "")
check "a v0.2.0 block, no jobs any more: said" "$(grep -c 'has no jobs any more' <<<"$out")" 1
check "a v0.2.0 block, no jobs any more: it goes, the rest stays" "$(cat "$CRONTAB_FILE")" \
  "$(echo 'SHELL=/bin/sh'; v2_block project-preview '* * * * * preview-job')"
printf '%s\n' '# BEGIN helga-agentur/deploy: ~/project, from conf/crontab' '* * * * * x' >"$CRONTAB_FILE"
out=$(run_step "$jobs" || true)
check "a v0.2.0 start mark without its end: refused" "$(grep -c 'without its end' <<<"$out")" 1

rm -f "$CRONTAB_FILE"
out=$(CRONTAB_BROKEN=1 run_step "$jobs" || true)
check "an unreadable crontab with jobs: refused" "$(grep -c 'could not be read' <<<"$out")" 1
out=$(CRONTAB_BROKEN=1 run_step "")
check "an unreadable crontab without jobs: nothing to say" "$out" ""

# The written lines, run as cron runs them, from another folder.
run_step $'* * * * *\tdrush status --field=x\n* * * * *\tdrush fail \'it\'\\\'\'s\'\n* * * * *\tdrush php:eval \'echo "a  b";\'' >/dev/null
lines=()
while IFS= read -r line; do
  lines+=("$line")
done < <(grep -v '^#' "$CRONTAB_FILE" | sed 's/^\* \* \* \* \* //')
cd "$work"
for shell in sh eval-shell; do
  run_line() {
    if [ "$shell" = sh ]; then sh -c "$1"; else bash "$work/eval-shell" -c "$1"; fi
  }
  rm -f "$HOME/drush.log"
  out=$(run_line "${lines[0]}" 2>&1)
  check "$shell: a job that works prints nothing" "$out" ""
  check "$shell: in the checkout, drush from vendor/bin" "$(cat "$HOME/drush.log")" "drush in $HOME/project: status --field=x"
  out=$(run_line "${lines[1]}" 2>&1) && code=0 || code=$?
  check "$shell: a job that fails prints its output" "$out" $'drush says no\nExit code 3: drush fail \'it\'\\\'\'s\''
  check "$shell: a job that fails keeps its exit code" "$code" 3
  check "$shell: quotes reach the command" "$(tail -n 1 "$HOME/drush.log")" "drush in $HOME/project: fail it's"
  run_line "${lines[2]}" >/dev/null 2>&1
  if [ "$shell" = sh ]; then
    check "sh: spaces in quotes stay" "$(tail -n 1 "$HOME/drush.log")" "drush in $HOME/project: php:eval echo \"a  b\";"
  fi
  touch "$HOME/project/.git/deploy-unfinished"
  rm -f "$HOME/drush.log"
  out=$(run_line "${lines[0]}" 2>&1) && code=0 || code=$?
  check "$shell: during a deploy the job does nothing" "$out|$code|$([ -f "$HOME/drush.log" ] && echo ran || echo idle)" "|0|idle"
  rm -f "$HOME/project/.git/deploy-unfinished"
done

echo "$passed passed, $failed failed."
[ "$failed" = 0 ]
