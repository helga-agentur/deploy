# Helpers shared by the release scripts. bin/deploy sends this file to the
# server in front of drupal.sh or app.sh, after the DEPLOY_* variables. The
# tokens DEPLOY_GITHUB_TOKEN (fetches the project) and DEPLOY_COMPOSER_TOKEN
# (private Composer packages) come as shell variables without export: only
# with_git_token and with_composer_token hand them on.

# Stops the release with a message that GitHub shows as an error.
fail() {
  echo "::error::$*"
  DEPLOY_REPORTED=1
  exit 1
}

# Starts a new step: a foldable group in the GitHub log. bin/deploy names the
# last step that started when a release fails.
step() {
  if [ -n "${DEPLOY_STEP:-}" ]; then
    echo "::endgroup::"
  fi
  DEPLOY_STEP=$1
  echo "::group::$1"
}

# The EXIT trap of main. Runs the script's own after_release when it has
# one, and names the step when a command (composer, drush, npm) ended the
# release with an error that fail did not report. An ERR trap would miss
# failures inside functions.
on_exit() {
  local code=$?
  # After a cut connection, writes fail instead of killing this shell or a
  # restart command that after_release runs halfway.
  trap '' PIPE
  if declare -F after_release >/dev/null; then
    after_release || true
  fi
  if [ "$code" != 0 ] && [ -z "${DEPLOY_REPORTED:-}" ]; then
    echo "::endgroup::"
    echo "::error::Step failed: ${DEPLOY_STEP:-before the first step} (exit code $code)"
  fi
}

# Keeps a second release on the same website from running at the same time.
# The lock lives in ~/.deploy, which only this user can enter: another user
# of the server cannot hold it.
lock() {
  mkdir -p "$HOME/.deploy"
  chmod 700 "$HOME/.deploy"
  exec 9>"$HOME/.deploy/lock"
  flock -n 9 || fail "Another release runs on this website."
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
# server has there: the package token when the release has one, else the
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
# Without nvm, the node in PATH is used.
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
    [ "$code" = 0 ] || fail "nvm could not switch to the Node.js version of $1/.nvmrc."
  fi
}

# load_node, then insists on a node.
use_node() {
  load_node "$1"
  command -v node >/dev/null 2>&1 || fail "Node.js is not installed for this website's user."
  echo "Node.js $(node --version)"
}
