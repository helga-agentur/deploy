# Helpers shared by the deploy scripts. bin/deploy sends this file to the
# server in front of drupal.sh or app.sh, after the DEPLOY_* variables. The
# tokens DEPLOY_GITHUB_TOKEN (fetches the project) and DEPLOY_COMPOSER_TOKEN
# (private Composer packages) come as shell variables without export: only
# with_git_token and with_composer_token hand them on.

# Stops the deploy with a message that GitHub shows as an error.
fail() {
  echo "::error::$*"
  DEPLOY_REPORTED=1
  exit 1
}

# Starts a new step: a foldable group in the GitHub log. bin/deploy names the
# last step that started when a deploy fails.
step() {
  if [ -n "${DEPLOY_STEP:-}" ]; then
    echo "::endgroup::"
  fi
  DEPLOY_STEP=$1
  echo "::group::$1"
}

# The EXIT trap of main. Runs the script's own after_release when it has
# one, with the exit code, and names the step when a command (composer,
# drush, npm) ended the deploy with an error that fail did not report. An
# ERR trap would miss failures inside functions.
on_exit() {
  local code=$?
  # After a cut connection, writes fail instead of killing this shell or a
  # restart command that after_release runs halfway.
  trap '' PIPE
  if declare -F after_release >/dev/null; then
    after_release "$code" || true
  fi
  if [ "$code" != 0 ] && [ -z "${DEPLOY_REPORTED:-}" ]; then
    echo "::endgroup::"
    echo "::error::Step failed: ${DEPLOY_STEP:-before the first step} (exit code $code)"
  fi
}

# Keeps a second deploy on the same website from running at the same time.
# The lock lives in ~/.deploy, which only this user can enter: another user
# of the server cannot hold it.
lock() {
  mkdir -p "$HOME/.deploy"
  chmod 700 "$HOME/.deploy"
  exec 9>"$HOME/.deploy/lock"
  flock -n 9 || fail "Another deploy runs on this website."
}

# Runs a command with the time limit of the step kind $1: minutes from
# DEPLOY_TIMEOUTS ("fetch=10 composer=20 …"). When it runs longer, timeout
# ends the command's whole process group (npm's and Composer's children
# too), and the error names the limit. The command may start with
# with_git_token or with_composer_token; it never gets the lock (fd 9).
# Without coreutils' timeout, it runs without a limit.
limit() {
  local name=$1 item minutes="" code=0 start=$SECONDS helper
  local -a prefix=()
  shift
  for item in ${DEPLOY_TIMEOUTS:-}; do
    if [ "${item%%=*}" = "$name" ]; then
      minutes=${item#*=}
    fi
  done
  if [ -n "$minutes" ] && command -v timeout >/dev/null 2>&1; then
    prefix=(timeout -k 30 "$((minutes * 60))")
  fi
  case "$1" in
    with_git_token | with_composer_token)
      helper=$1
      shift
      "$helper" ${prefix[@]+"${prefix[@]}"} "$@" || code=$?
      ;;
    *) command ${prefix[@]+"${prefix[@]}"} "$@" 9>&- || code=$? ;;
  esac
  # 137: timeout's KILL after the command ignored the TERM.
  if [ -n "${prefix[*]:-}" ] && { [ "$code" = 124 ] || [ "$code" = 137 ]; } &&
    [ $((SECONDS - start)) -ge $((minutes * 60)) ]; then
    echo "::error::The step \"${DEPLOY_STEP:-}\" ran longer than $minutes minute$([ "$minutes" = 1 ] || echo s) and was stopped (timeouts.$name in deploy.yml)." >&2
  fi
  return "$code"
}

# The time now in UTC, as the records write it.
utc_now() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# The name of this checkout's (or app's) records in ~/.deploy: its path,
# each / as -.
record_name() {
  echo "${DEPLOY_PATH//\//-}"
}

# $1 on one line: tabs and line ends become spaces.
one_line() {
  printf '%s' "$1" | tr '\t\r\n' '   '
}

# The value of the key $1 in this checkout's revision file; nothing when
# there is none.
revision_value() {
  sed -n "s/^$1=//p" "$HOME/.deploy/$(record_name).revision" 2>/dev/null | head -n 1 || true
}

# Says what runs in ~/$DEPLOY_PATH, from its revision file.
show_revision() {
  local commit ref deployed by result
  commit=$(revision_value commit)
  if [ -z "$commit" ]; then
    echo "~/$DEPLOY_PATH has no record of a deploy yet (the first with this version)."
    return 0
  fi
  ref=$(revision_value ref)
  deployed=$(revision_value deployed)
  by=$(revision_value by)
  result=$(revision_value result)
  echo "~/$DEPLOY_PATH runs $ref (${commit:0:7}), deployed $deployed${by:+ by $by}${result:+: $result}."
}

# Records a deploy that changed something, when it ends ($1 is its exit
# code): a line in ~/.deploy/<name>.history, and when the website runs the
# deployed commit now ($2 = 1), the revision file ~/.deploy/<name>.revision
# with what runs and who deployed it. The history's columns, tab-separated:
# started, finished, kind (deploy or rollback), result, commit, ref, from
# (the commit that ran before), dump (taken before the changes, in
# ~/db-dumps), restored (the dump imported in a rollback), by, run.
record_deploy() {
  local code=$1 runs=$2 result=ok kind=deploy history revision
  history="$HOME/.deploy/$(record_name).history"
  revision="$HOME/.deploy/$(record_name).revision"
  if [ "$code" != 0 ]; then
    result="failed at $(one_line "${DEPLOY_STEP:-the start}")"
  fi
  if [ "${DEPLOY_ROLLBACK:-0}" = 1 ]; then
    kind=rollback
  fi
  if [ ! -s "$history" ]; then
    printf '# Deploys of ~/%s by helga-agentur/drupal-deploy, tab-separated: started, finished, kind, result, commit, ref, from, dump, restored, by, run.\n' "$DEPLOY_PATH" >"$history"
  fi
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "${DEPLOY_STARTED:-}" "$(utc_now)" "$kind" "$result" \
    "$DEPLOY_SHA" "$(one_line "$DEPLOY_REF")" "${DEPLOY_FROM:-}" "${DEPLOY_DUMP_NAME:-}" "${DEPLOY_RESTORED:-}" \
    "$(one_line "${DEPLOY_ACTOR:-}")" "$(one_line "${DEPLOY_RUN_URL:-}")" >>"$history"
  if [ "$runs" = 1 ]; then
    {
      echo "# What runs in ~/$DEPLOY_PATH: written by helga-agentur/drupal-deploy at each deploy."
      echo "commit=$DEPLOY_SHA"
      echo "ref=$(one_line "$DEPLOY_REF")"
      echo "environment=$DEPLOY_ENVIRONMENT"
      echo "deployed=$(utc_now)"
      echo "by=$(one_line "${DEPLOY_ACTOR:-}")"
      echo "run=$(one_line "${DEPLOY_RUN_URL:-}")"
      echo "kind=$kind"
      echo "result=$result"
    } >"$revision.new"
    mv -f "$revision.new" "$revision"
  fi
}

# Whether the deploy may go from the running commit $1 to DEPLOY_SHA: the
# same commit, or one that contains it. Older code, or code beside it (the
# running commit is not part of its history), meets a database that the
# running code's update hooks may have changed: with older_code: stop the
# deploy stops, unless it is a rollback; with warn it goes on with a
# warning. $2 names where $1 runs; git runs with the arguments after it.
check_order() {
  local running=$1 where=$2 what
  shift 2
  if [ -z "$running" ] || [ "$running" = "$DEPLOY_SHA" ] ||
    git "$@" merge-base --is-ancestor "$running" "$DEPLOY_SHA" 2>/dev/null; then
    return 0
  fi
  what="$where runs ${running:0:7}, which $DEPLOY_REF (${DEPLOY_SHA:0:7}) does not contain: it is older code, or code beside it."
  if [ "$DEPLOY_ROLLBACK" = 1 ]; then
    echo "$what The deploy is a rollback: it goes on."
  elif [ "$DEPLOY_OLDER_CODE" = warn ]; then
    if [ "$DEPLOY_PHASE" = check ]; then
      echo "::warning::$what The database may hold changes of update hooks that this code does not know."
    fi
  else
    fail "$what The database may hold changes of update hooks that this code does not know. If that is meant, deploy it as a rollback (rollback: true). Nothing was changed."
  fi
}

# Before any change: whether Node.js runs in the version of the .nvmrc of
# the folder $1 (. for the project's root) in the commit; nvm installs a
# version it lacks now rather than in the middle of the deploy. git runs
# with the arguments after $1.
check_node() {
  local folder=$1 tmp="$HOME/.deploy/nvmrc" file
  shift
  file=.nvmrc
  if [ "$folder" != . ]; then
    file="$folder/.nvmrc"
  fi
  rm -rf "$tmp"
  mkdir -p "$tmp"
  if git "$@" cat-file -e "$DEPLOY_SHA:$file" 2>/dev/null; then
    git "$@" show "$DEPLOY_SHA:$file" >"$tmp/.nvmrc"
  fi
  # A subshell: the switch of version stays in it. use_node reported a
  # failure already.
  if ! (use_node "$tmp" "$folder"); then
    DEPLOY_REPORTED=1
    exit 1
  fi
  rm -rf "$tmp"
}

# The address git fetches from: GitHub over HTTPS with a token, otherwise
# over SSH with the server's own key (a deploy key).
remote_url() {
  if [ -n "${DEPLOY_GITHUB_TOKEN:-}" ]; then
    echo "https://github.com/$DEPLOY_REPOSITORY.git"
  else
    echo "git@github.com:$DEPLOY_REPOSITORY.git"
  fi
}

# Runs git with the token that fetches the project, when there is one: in
# the environment of that git only, never in a file, a remote URL or a
# process argument. Without automatic maintenance: a "git gc" left running
# in the background would keep the token in its environment. "command"
# skips a function of the same name; the lock (fd 9) is not inherited.
with_git_token() {
  if [ -z "${DEPLOY_GITHUB_TOKEN:-}" ]; then
    command "$@" 9>&-
    return
  fi
  local basic
  basic=$(printf 'x-access-token:%s' "$DEPLOY_GITHUB_TOKEN" | base64 -w0)
  GIT_CONFIG_COUNT=4 \
    GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0= \
    GIT_CONFIG_KEY_1=http.https://github.com/.extraheader \
    GIT_CONFIG_VALUE_1="Authorization: Basic $basic" \
    GIT_CONFIG_KEY_2=maintenance.auto GIT_CONFIG_VALUE_2=false \
    GIT_CONFIG_KEY_3=gc.auto GIT_CONFIG_VALUE_3=0 \
    command "$@" 9>&-
}

# Runs Composer with a GitHub token in COMPOSER_AUTH, next to what the
# server has there: the package token when the deploy has one, else the
# project token, but only when the server has no GitHub token of its own
# for Composer (in COMPOSER_AUTH, the checkout's or Composer's global
# auth.json; COMPOSER_AUTH would win against both). Composer's
# scripts and plugins get it too. When Composer cannot read a repository at
# all, its last try puts the token into a git URL, visible in the process
# list for a moment.
with_composer_token() {
  local token=${DEPLOY_COMPOSER_TOKEN:-} keep=0 home="" auth
  if [ -z "$token" ]; then
    token=${DEPLOY_GITHUB_TOKEN:-}
    keep=1
    home=$(command composer config --global home 2>/dev/null 9>&-) || home=""
  fi
  if [ -z "$token" ]; then
    command "$@" 9>&-
    return
  fi
  auth=$(DEPLOY_TOKEN_VALUE=$token DEPLOY_TOKEN_KEEP=$keep DEPLOY_COMPOSER_HOME=$home php -r '
    // Objects, not arrays: an empty map stays {} for Composer.
    $auth = json_decode((string) getenv("COMPOSER_AUTH"));
    $auth = is_object($auth) ? $auth : new stdClass();
    $own = isset($auth->{"github-oauth"}->{"github.com"});
    $files = ["auth.json"];
    if (getenv("DEPLOY_COMPOSER_HOME") !== "") {
      $files[] = getenv("DEPLOY_COMPOSER_HOME") . "/auth.json";
    }
    foreach ($files as $file) {
      if (!$own && is_readable($file)) {
        $other = json_decode((string) file_get_contents($file));
        $own = isset($other->{"github-oauth"}->{"github.com"});
      }
    }
    if (getenv("DEPLOY_TOKEN_KEEP") !== "1" || !$own) {
      if (!isset($auth->{"github-oauth"}) || !is_object($auth->{"github-oauth"})) {
        $auth->{"github-oauth"} = new stdClass();
      }
      $auth->{"github-oauth"}->{"github.com"} = getenv("DEPLOY_TOKEN_VALUE");
    }
    echo get_object_vars($auth) === [] ? "" : json_encode($auth);') || fail "COMPOSER_AUTH could not be extended with the token."
  if [ -n "$auth" ]; then
    COMPOSER_AUTH=$auth command "$@" 9>&-
  else
    command "$@" 9>&-
  fi
}

# Loads nvm when it is installed (its default version comes into PATH) and
# switches to the version of the .nvmrc in the folder $1, when there is one.
# Without nvm, the node in PATH is used. $2 names the folder in messages.
load_node() {
  local nvm_sh="${NVM_DIR:-$HOME/.nvm}/nvm.sh" here=$PWD code=0
  if [ -s "$nvm_sh" ]; then
    # nvm does not run under "set -e" or "set -u". In the folder, nvm reads
    # the .nvmrc itself (comments, line ends).
    set +eu
    # shellcheck disable=SC1090
    . "$nvm_sh"
    if [ -n "${1:-}" ] && [ -f "$1/.nvmrc" ]; then
      # "nvm install" asks nodejs.org first: only when the version is missing.
      cd "$1" && { nvm use >/dev/null 2>&1 || { nvm install >/dev/null && nvm use >/dev/null; }; }
      code=$?
      cd "$here"
    fi
    set -eu
    [ "$code" = 0 ] || fail "nvm could not switch to the Node.js version of ${2:-$1}/.nvmrc."
  fi
}

# load_node, then insists on a node.
use_node() {
  load_node "$1" "${2:-}"
  command -v node >/dev/null 2>&1 || fail "Node.js is not installed for this website's user."
  echo "Node.js $(node --version)${2:+ for $2}"
}
