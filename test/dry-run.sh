#!/usr/bin/env bash
# Checks bin/deploy without servers: config reading, the decoupled detection,
# the tag rule and the values sent to the servers, all in dry-run mode.
# Run: bash test/dry-run.sh

set -euo pipefail

# Nothing of the caller's run may leak in, such as GITHUB_* on GitHub Actions.
unset GITHUB_ACTIONS GITHUB_REPOSITORY GITHUB_SHA GITHUB_REF_NAME GITHUB_REF_TYPE \
  DEPLOY_CONFIG DEPLOY_STATE DEPLOY_SSH_KEY DEPLOY_GITHUB_TOKEN DEPLOY_COMPOSER_TOKEN \
  DEPLOY_SLACK_TOKEN DEPLOY_DRY_RUN DEPLOY_ENVIRONMENT

package_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
passed=0
failed=0
# Two real host keys: the check reads each key. The fixtures write AAAA and
# BBBB.
ssh-keygen -q -t ed25519 -N '' -C '' -f "$work/key_a" && key_a=$(cut -d' ' -f2 "$work/key_a.pub")
ssh-keygen -q -t ed25519 -N '' -C '' -f "$work/key_b" && key_b=$(cut -d' ' -f2 "$work/key_b.pub")

# A composer.lock that belongs to the fixtures' composer.json (its
# content-hash), with the packages given as JSON.
lock_file() {
  printf '{"content-hash": "278760b3bec1b64af55cd1a18f958556", "packages": [%s], "packages-dev": []}\n' "${1:-}"
}

# A project folder with deploy.yml from the given text, a theme folder and
# the files a decoupled project and links need.
project() {
  local dir="$work/$1"
  mkdir -p "$dir/web/themes/custom/x" "$dir/deploy"
  echo '{"scripts": {"live": "x", "build": "x"}}' >"$dir/web/themes/custom/x/package.json"
  echo '{}' >"$dir/web/themes/custom/x/package-lock.json"
  local text=${2//ssh-ed25519 AAAA/ssh-ed25519 $key_a}
  printf '%s\n' "${text//ssh-ed25519 BBBB/ssh-ed25519 $key_b}" >"$dir/deploy.yml"
  echo '{"name": "example/site"}' >"$dir/composer.json"
  lock_file >"$dir/composer.lock"
  echo 'RewriteRule ^(.*)$ http://127.0.0.1:3000/$1 [P,L]' >"$dir/deploy/routing.htaccess"
  echo 'max_input_vars = 4000' >"$dir/deploy/php.ini"
  if grep -q '^decoupled: true' <<<"$2"; then
    mkdir -p "$dir/nextjs"
    echo '{"scripts": {"build": "next build"}}' >"$dir/nextjs/package.json"
    echo '{}' >"$dir/nextjs/package-lock.json"
  fi
  echo "$dir"
}

# Runs bin/deploy in a project. $1 dir, $2 environment, $3 ref type, $4 ref.
run() {
  (cd "$1" && GITHUB_ACTIONS= DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=$2 GITHUB_REPOSITORY=example/site \
    GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 GITHUB_REF_TYPE=$3 GITHUB_REF_NAME=$4 \
    DEPLOY_SLACK_TOKEN=xoxb-test DEPLOY_GITHUB_TOKEN=ghs_test DEPLOY_COMPOSER_TOKEN=ghs_packages \
    bash "$package_dir/bin/deploy" 2>&1) || true
}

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

plain=$(project plain '
slack: { channel: C1, notify: [integration, production] }
theme: web/themes/custom/x
commands: ["drush theme:dev off", "echo done"]
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  stage:
    maintenance: true
    drupal:
      - { host: h, user: one-stage, path: web, url: "https://one.example" }
      - { host: h, user: two-stage, path: web }
  production:
    drupal:
      - { host: h, user: one-live }')

out=$(run "$plain" stage branch main)
expect "plain: not decoupled" "$out" '^Decoupled: no\.$'
expect "plain: both websites" "$out" '== one-stage@h: drupal'
expect "plain: second website" "$out" '== two-stage@h: drupal'
expect "plain: maintenance set" "$out" '^export DEPLOY_MAINTENANCE=1$'
expect "plain: one dump outside production" "$out" '^export DEPLOY_DUMPS_KEEP=1$'
expect "plain: no dev packages" "$out" '^export DEPLOY_COMPOSER_DEV=0$'
expect "plain: theme" "$out" '^export DEPLOY_THEME=web/themes/custom/x$'
expect "plain: commands" "$out" "DEPLOY_COMMANDS=\\$'drush theme:dev off\\\\necho done'"
expect "plain: token not exported" "$out" '^DEPLOY_GITHUB_TOKEN: set, not exported$'
expect_not "plain: token value" "$out" 'ghs_test'
expect_not "plain: no exported token" "$out" 'export DEPLOY_GITHUB_TOKEN'
expect "plain: url checked" "$out" 'Would check https://one.example\.'
expect_not "plain: no Slack for stage" "$out" 'Would post to Slack'

out=$(run "$plain" production tag v1.2.3)
expect "production: maintenance by default" "$out" '^export DEPLOY_MAINTENANCE=1$'
expect "production: two dumps" "$out" '^export DEPLOY_DUMPS_KEEP=2$'
expect "production: default path" "$out" '^export DEPLOY_PATH=web$'
expect "production: Slack" "$out" 'Would post to Slack channel C1: :white_check_mark: \*SUCCESS:\* Deploy of example/site, v1\.2\.3 \(0123456\), to production'

out=$(run "$plain" production branch main)
expect "production refuses a branch" "$out" 'production takes a stable tag'
out=$(run "$plain" production tag v1.2.3-rc.1)
expect "production refuses a pre-release" "$out" 'production takes a stable tag'
expect "a refused deploy reports to Slack" "$out" 'Would post to Slack channel C1: :x: \*FAILURE:\*'
expect "the reason goes to Slack" "$out" '^production takes a stable tag such as v1\.2\.3, not tag v1\.2\.3-rc\.1\.$'
out=$(run "$plain" integration tag v1.2.3-rc.1)
expect "integration missing in config" "$out" 'has no environment "integration"'
out=$(run "$plain" stage-two branch main)
expect "unknown environment" "$out" 'has no environment "stage-two"'

decoupled=$(project decoupled '
slack: { channel: C2 }
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  integration:
    drupal:
      - { host: h, user: site-int, path: project, webroot: www, links: { cnf/php.ini: deploy/php.ini } }
    app:
      - { host: h, user: site-int-node, port: 40001, entry: app.js, restart: "sudo service nodejs-x restart" }')
mkdir -p "$decoupled/nextjs"
echo '{"scripts": {"build": "next build"}}' >"$decoupled/nextjs/package.json"
echo '{}' >"$decoupled/nextjs/package-lock.json"
lock_file '{"name": "helga-agentur/turbo-next", "version": "1.0.0", "type": "library"}' >"$decoupled/composer.lock"

out=$(run "$decoupled" integration tag v0.1.0-beta.2)
expect "decoupled: found" "$out" '^Decoupled: yes, app in nextjs/\.$'
expect "decoupled: Drupal first" "$out" '== site-int@h: drupal'
expect "decoupled: app website" "$out" '== site-int-node@h: app'
expect "decoupled: port to Drupal" "$out" '^export DEPLOY_APP_PORT=40001$'
expect "decoupled: links" "$out" "DEPLOY_LINKS=\\$'cnf/php.ini\\\\tdeploy/php.ini'"
expect "decoupled: restart" "$out" "^export DEPLOY_APP_RESTART=sudo\\\\ service\\\\ nodejs-x\\\\ restart$"
expect "decoupled: app path default" "$out" '^export DEPLOY_PATH=app$'
expect "decoupled: releases kept" "$out" '^export DEPLOY_RELEASES_KEEP=3$'
expect "integration: Slack by default" "$out" 'Would post to Slack channel C2'

sed -i.bak 's/^slack:.*$/decoupled: false/' "$decoupled/deploy.yml"
out=$(run "$decoupled" integration tag v0.1.0)
expect "decoupled: switched off in config" "$out" '^Decoupled: no\.$'
expect_not "decoupled off: no app deploy" "$out" ': app$'

lock_file >"$decoupled/composer.lock"
sed -i.bak 's/^decoupled: false$/decoupled: auto/' "$decoupled/deploy.yml"
out=$(run "$decoupled" integration tag v0.1.0)
expect "auto: app websites without the framework in composer.lock are refused" "$out" 'integration in deploy.yml lists app websites, but the project does not look decoupled'

missing_app=$(project missing-app '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
environments:
  stage:
    drupal: [ { host: h, user: s } ]')
out=$(run "$missing_app" stage branch main)
expect "decoupled without app website" "$out" 'lists no app website'

bad=$(project bad-flag '
known_hosts: ["h ssh-ed25519 AAAA"]
maintenance: ture
environments:
  production:
    drupal: [ { host: h, user: s } ]')
out=$(run "$bad" production tag v1.0.0)
expect "a wrong boolean stops the deploy" "$out" 'maintenance in deploy.yml must be true or false'
expect_not "a wrong boolean sends nothing" "$out" '== s@h'

sed -i.bak 's/^maintenance: ture$/decoupled: maybe/' "$bad/deploy.yml"
out=$(run "$bad" production tag v1.0.0)
expect "a wrong decoupled value is named" "$out" 'decoupled in deploy.yml must be auto, true or false, not "maybe"'

rm "$bad/deploy.yml"
out=$(run "$bad" production tag v1.0.0)
expect "a missing deploy.yml is named" "$out" 'deploy.yml is missing in'

custom=$(project custom-env '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  live:
    tags: stable
    drupal: [ { host: h, user: s } ]
  preview:
    drupal: [ { host: h, user: "-oProxyCommand=x" } ]')
out=$(run "$custom" live branch main)
expect "a custom environment with the stable rule" "$out" 'live takes a stable tag'
out=$(run "$custom" live tag v2.0.0)
expect "a custom environment takes its tag" "$out" '== s@h: drupal'
out=$(run "$custom" preview branch main)
expect "a user that looks like an option is refused" "$out" 'has no valid host or user'

port=$(project bad-port '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
environments:
  stage:
    drupal: [ { host: h, user: s } ]
    app: [ { host: h, user: n, port: "40001; rm", restart: x } ]')
out=$(run "$port" stage branch main)
expect "a port that is no number is refused" "$out" 'needs a port from 1 to 65535'

anchors=$(project anchors '
known_hosts: ["h ssh-ed25519 AAAA"]
x-site: &site { host: h, path: web }
environments:
  stage:
    drupal: [ { <<: *site, user: s } ]')
out=$(run "$anchors" stage branch main)
expect "YAML anchors work" "$out" '== s@h: drupal'

# bin/notify on its own, as the action's last step runs it.
notify() {
  (cd "$plain" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=$1 GITHUB_REPOSITORY=example/site \
    GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v1.2.3 \
    GITHUB_RUN_ID=42 DEPLOY_SLACK_TOKEN=xoxb-test DEPLOY_OUTCOME=$2 DEPLOY_TOKEN_OUTCOME=${3:-} \
    DEPLOY_STATE=${4:-} bash "$package_dir/bin/notify" 2>&1) || true
}
out=$(notify production cancelled)
expect "notify: cancel" "$out" ':warning: \*CANCELLED:\* Deploy of example/site, v1\.2\.3 \(0123456\), to production'
expect "notify: links" "$out" 'actions/runs/42\|Run log> · <https://github.com/example/site/releases/tag/v1\.2\.3\|Release notes>'
out=$(notify production skipped failure)
expect "notify: token step failed" "$out" 'The GitHub token could not be created'
printf 'failed_at=%q\nreason=%q\n' 'one-live@h, step "Composer install"' 'Your requirements could not be resolved.' >"$work/state"
out=$(notify production failure "" "$work/state")
expect "notify: failed step" "$out" '^At one-live@h, step "Composer install"\.$'
expect "notify: error text" "$out" '^Your requirements could not be resolved\.$'
out=$(notify stage failure)
expect_not "notify: stage is not listed" "$out" 'Would post'

# Every website is checked before the first one is deployed.
late=$(project late-errors '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
environments:
  stage:
    drupal: [ { host: h, user: one }, { host: "bad host", user: two } ]
    app: [ { host: h, user: n, port: 40001, restart: x } ]
  integration:
    drupal: [ { host: h, user: one } ]
    app: [ { host: h, user: n, port: 40001 } ]
  production:
    drupal: "h"')
out=$(run "$late" stage branch main)
expect "a bad second host stops before the first website" "$out" 'has no valid host or user'
expect_not "a bad second host deploys nothing" "$out" '^== '
out=$(run "$late" integration tag v1.0.0-rc.1)
expect "an app without restart stops before Drupal" "$out" 'has no restart command'
expect_not "an app without restart deploys nothing" "$out" '^== '
out=$(run "$late" production tag v1.0.0)
expect "drupal that is no list is refused" "$out" 'drupal of production in deploy.yml must be a list of websites'
expect_not "drupal that is no list never succeeds" "$out" '^Deployed'

ports=$(project app-ports '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
environments:
  stage:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: a1, port: 40001, restart: x }, { host: h, user: a2, port: 40002, restart: x } ]')
out=$(run "$ports" stage branch main)
expect "each app website gets its own port" "$out" '^export DEPLOY_APP_PORT=40002$'

slackbad=$(project slack-bad '
known_hosts: ["h ssh-ed25519 AAAA"]
slack: C1
environments:
  stage:
    drupal: [ { host: h, user: d } ]')
out=$(run "$slackbad" stage branch main)
expect "a wrong slack section is named" "$out" 'slack in deploy.yml needs a channel ID'

printf 'failed_at=%q\nreason=%q\n' 'one-live@h' 'drupal/core <10.3 & <!here>' >"$work/state"
out=$(notify production failure "" "$work/state")
expect "notify: markup escaped" "$out" '^drupal/core &lt;10\.3 &amp; &lt;!here&gt;$'
out=$(notify production skipped cancelled)
expect "notify: cancelled token step" "$out" ':warning: \*CANCELLED:\*'

# Types and values are checked before anything connects.
types=$(project types '
known_hosts: ["h ssh-ed25519 AAAA"]
theme: web/themes/custom/x
environments:
  map-command:
    commands:
      - curl -H "Authorization: x" https://example.com
    drupal: [ { host: h, user: d } ]
  theme-false:
    theme: false
    drupal: [ { host: h, user: d } ]
  theme-empty:
    theme: ~
    drupal: [ { host: h, user: d } ]
  absolute-path:
    drupal: [ { host: h, user: d, path: /home/d/web } ]
  missing-link:
    drupal: [ { host: h, user: d, links: { cnf/php.ini: deploy/missing.ini } } ]
  unknown-host:
    drupal: [ { host: other.example.com, user: d } ]
  bad-url:
    drupal: [ { host: h, user: d, url: example.com } ]')
out=$(run "$types" map-command branch main)
expect "a command that YAML reads as a map is refused" "$out" 'commands in deploy.yml must be a command or a list of one-line commands'
out=$(run "$types" theme-false branch main)
expect "theme: false is refused" "$out" 'theme in deploy.yml must be a folder of the project'
out=$(run "$types" theme-empty branch main)
expect "an empty value in the environment overrides the top" "$out" "^export DEPLOY_THEME=''$"
out=$(run "$types" absolute-path branch main)
expect "an absolute path is refused" "$out" 'path of d@h in deploy.yml must be a path in the home'
out=$(run "$types" missing-link branch main)
expect "a link to a missing file is refused" "$out" 'deploy/missing.ini is not in the commit'
out=$(run "$types" unknown-host branch main)
expect "a host without a key is refused in a dry run too" "$out" 'known_hosts in deploy.yml has no valid key of other.example.com'
out=$(run "$types" bad-url branch main)
expect "a url without scheme is refused" "$out" 'url of d@h in deploy.yml must start with https://'

nofolder=$(project no-theme '
known_hosts: ["h ssh-ed25519 AAAA"]
theme: web/themes/custom/missing
environments:
  stage:
    drupal: [ { host: h, user: d } ]')
out=$(run "$nofolder" stage branch main)
expect "a missing theme folder is refused" "$out" 'the folder web/themes/custom/missing is not in the commit'

block=$(project known-hosts-block '
known_hosts: |
  h ssh-ed25519 AAAA
  h2 ssh-ed25519 BBBB
environments:
  stage:
    drupal: [ { host: h2, user: d } ]
  listed:
    drupal: [ { host: h, user: d } ]')
out=$(run "$block" stage branch main)
expect "known_hosts as a block of lines" "$out" '== d@h2: drupal'

nonmap=$(project environments-list '
known_hosts: ["h ssh-ed25519 AAAA"]
environments: [stage]')
out=$(run "$nonmap" stage branch main)
expect "environments that are no map are named" "$out" 'environments in deploy.yml must map each environment'

app=$(project app-checks '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
environments:
  stage:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: n, port: 40001, restart: x, entry: /home/n/app.js } ]
  zero:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: n, port: 0, restart: x } ]
  list-restart:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: n, port: 40001, restart: [a, b] } ]')
out=$(run "$app" stage branch main)
expect "an absolute entry is refused" "$out" 'entry of n@h in deploy.yml must be a path in the home'
out=$(run "$app" zero branch main)
expect "port 0 is refused" "$out" 'needs a port from 1 to 65535'
out=$(run "$app" list-restart branch main)
expect "a restart that is a list is refused" "$out" 'for path, webroot, url, restart and entry'
rm "$app/deploy/routing.htaccess"
out=$(run "$app" zero branch main)
expect "a decoupled project without routing file is refused" "$out" 'deploy/routing.htaccess with its proxy to 127.0.0.1:3000 is missing'
rm -r "$app/nextjs"
out=$(run "$app" zero branch main)
expect "decoupled: true without the app folder is refused" "$out" 'nextjs/package.json is missing'

# A token in the origin's address never shows.
local_run=$(project local-run '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  stage:
    drupal: [ { host: h, user: d } ]')
git -C "$local_run" init -q
echo '<?php' >"$local_run/web/index.php"
git -C "$local_run" add web/index.php composer.json composer.lock
git -C "$local_run" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m one
git -C "$local_run" remote add origin https://x-access-token:ghp_secret@github.com/acme/site.git
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=stage bash "$package_dir/bin/deploy" 2>&1) || true)
expect "a local run reads owner/name from origin" "$out" '^export DEPLOY_REPOSITORY=acme/site$'
expect_not "a token in origin never shows" "$out" 'ghp_secret'
git -C "$local_run" remote set-url origin https://github.com/acme/site.git/
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=stage bash "$package_dir/bin/deploy" 2>&1) || true)
expect "an origin ending in .git/ gives owner/name" "$out" '^export DEPLOY_REPOSITORY=acme/site$'

# What the server printed last reaches Slack when no step named an error:
# ssh is replaced by a script that prints a failing composer run.
mkdir -p "$work/bin"
cat >"$work/bin/ssh" <<'SSH'
#!/usr/bin/env bash
cat >/dev/null
printf '::group::Composer install\n  Problem 1\n    - Root composer.json requires drupal/core 99, found none.\n::endgroup::\n::error::Step failed: Composer install (exit code 2)\n'
exit 2
SSH
chmod +x "$work/bin/ssh"
: >"$work/state-ssh"
out=$( (cd "$local_run" && PATH="$work/bin:$PATH" GITHUB_ACTIONS=true DEPLOY_STATE="$work/state-ssh" \
  DEPLOY_ENVIRONMENT=stage GITHUB_REPOSITORY=example/site GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 \
  GITHUB_REF_TYPE=branch GITHUB_REF_NAME=main bash "$package_dir/bin/deploy" 2>&1) || true)
state=$(cat "$work/state-ssh")
expect "a failed step is recorded" "$state" '^failed_at=.*Composer\\ install'
expect "the last output line is the reason" "$state" 'Root\\ composer.json\\ requires\\ drupal/core\\ 99'

# A list item of several lines would run line by line: refused.
multi=$(project multi-line-command '
known_hosts: ["h ssh-ed25519 AAAA"]
commands:
  - |
    cd web/themes/custom/x
    npm run build
environments:
  stage:
    drupal: [ { host: h, user: d } ]')
out=$(run "$multi" stage branch main)
expect "a list item of several lines is refused" "$out" 'a list of one-line commands'

block_commands=$(project block-commands '
known_hosts: ["h ssh-ed25519 AAAA"]
commands: |
  drush cr
  echo done
environments:
  stage:
    drupal: [ { host: h, user: d } ]')
out=$(run "$block_commands" stage branch main)
expect "commands as a block of lines" "$out" "DEPLOY_COMMANDS=\\\$'drush cr\\\\necho done'"

# A merge key after other keys would be read two ways: refused.
merge=$(project merge-key-first '
known_hosts: ["h ssh-ed25519 AAAA"]
x-site: &site { host: h, user: one-stage }
environments:
  stage:
    drupal: [ { <<: *site, user: two-stage } ]')
out=$(run "$merge" stage branch main)
expect "a merge key first is read, its own keys win" "$out" '== two-stage@h: drupal'
merge=$(project merge-key-late '
known_hosts: ["h ssh-ed25519 AAAA"]
x-site: &site { host: h, user: one-stage }
environments:
  stage:
    drupal: [ { user: two-stage, <<: *site } ]')
out=$(run "$merge" stage branch main)
expect "a merge key after other keys is refused" "$out" 'put each merge key \(<<:\) first in its map'

# The app websites get no package token.
two_kinds=$(project two-kinds '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
environments:
  stage:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: n, port: 40001, restart: x } ]
  webroot-link:
    drupal: [ { host: h, user: d, links: { www: web } } ]
    app: [ { host: h, user: n, port: 40001, restart: x } ]')
out=$(run "$two_kinds" stage branch main)
expect "Drupal websites get the package token" "$out" '^DEPLOY_COMPOSER_TOKEN: set, not exported$'
app_part=$(sed -n '/: app$/,$p' <<<"$out")
expect "the app website is in the output" "$app_part" '== n@h: app'
expect "an app website without entry starts app.js" "$app_part" "^export DEPLOY_APP_ENTRY=app.js$"
expect_not "app websites get no package token" "$app_part" 'DEPLOY_COMPOSER_TOKEN'
out=$(run "$two_kinds" webroot-link branch main)
expect "decoupled: a link on the web root is refused" "$out" 'www would replace the checkout or the web root'

# Empty paths and ports written as decimals.
values=$(project values '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
environments:
  empty-path:
    drupal: [ { host: h, user: d, path: "" } ]
    app: [ { host: h, user: n, port: 40001, restart: x } ]
  decimal-port:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: n, port: 40001.0, restart: x } ]')
out=$(run "$values" empty-path branch main)
expect "an empty path is refused" "$out" 'text \(not empty\) for path'
out=$(run "$values" decimal-port branch main)
expect "a port written as a decimal is sent as a whole number" "$out" '^export DEPLOY_APP_PORT=40001$'
expect_not "no decimal port is sent" "$out" '40001\.0'

# On a developer machine: a stable tag before a pre-release on the same
# commit, and files are read from the commit, not from disk.
git -C "$local_run" -c user.email=t@t -c user.name=t -c tag.gpgSign=false tag -a v1.2.3-rc.1 -m rc
git -C "$local_run" tag v1.2.3
cat >"$local_run/deploy.yml" <<YML
known_hosts: ["h ssh-ed25519 $key_a"]
environments:
  production:
    drupal: [ { host: h, user: d } ]
YML
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production bash "$package_dir/bin/deploy" 2>&1) || true)
expect "a local run takes the stable tag of the commit" "$out" 'at v1\.2\.3 \('
cat >"$local_run/deploy.yml" <<YML
known_hosts: ["h ssh-ed25519 $key_a"]
environments:
  production:
    drupal: [ { host: h, user: d, links: { cnf/php.ini: deploy/php.ini } } ]
YML
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production bash "$package_dir/bin/deploy" 2>&1) || true)
expect "a file only on disk is not in the commit" "$out" 'deploy/php.ini is not in the commit'
git -C "$local_run" add deploy/php.ini
git -C "$local_run" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m php.ini
git -C "$local_run" tag v1.2.4
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production bash "$package_dir/bin/deploy" 2>&1) || true)
expect "a file in the commit passes" "$out" '^export DEPLOY_LINKS='

# A "." in a path is refused: git on the server cannot read "./nextjs".
dot=$(project dot-path '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
app_dir: ./nextjs
environments:
  stage:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: n, port: 40001, restart: x } ]
  webroot-dot:
    app_dir: nextjs
    drupal: [ { host: h, user: d, webroot: . } ]
    app: [ { host: h, user: n, port: 40001, restart: x } ]')
out=$(run "$dot" stage branch main)
expect "app_dir ./nextjs is refused" "$out" 'app_dir in deploy.yml must be a plain relative path'
out=$(run "$dot" webroot-dot branch main)
expect "webroot . is refused" "$out" 'webroot of d@h in deploy.yml must be a path in the home'

# Settings that pass alone but would break a step on the server.
breaking=$(project breaking '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  docroot-typo:
    docroot: webroot
    drupal: [ { host: h, user: d } ]
  link-on-checkout:
    drupal: [ { host: h, user: d, path: project, links: { project: deploy } } ]
  two-documents:
    drupal: [ { host: h, user: d } ]
---
maintenance: true')
out=$(run "$breaking" docroot-typo branch main)
expect "two YAML documents are refused" "$out" 'must hold one YAML document'
sed -i.bak '/^---$/,$d' "$breaking/deploy.yml"
out=$(run "$breaking" docroot-typo branch main)
expect "a docroot that is not in the commit is refused" "$out" 'the folder webroot is not in the commit'
sed -i.bak 's#^    docroot: webroot$#    docroot: web/#' "$breaking/deploy.yml"
out=$(run "$breaking" docroot-typo branch main)
expect "a docroot with a trailing / is named as such" "$out" 'docroot in deploy.yml must be a plain relative path'
out=$(run "$breaking" link-on-checkout branch main)
expect "a link on the checkout is refused" "$out" 'project would replace the checkout or the web root'

# Keys deploy.yml does not know, overlapping paths and builds without what
# npm needs.
strict=$(project strict '
known_hosts: ["h ssh-ed25519 AAAA"]
theme: web/themes/custom/x
maintainance: true
x-free: { anything: 1 }
environments:
  typo:
    drupal: [ { host: h, user: d, paht: project } ]
  links:
    maintainance: ~
    drupal: [ { host: h, user: d, links: { cnf: deploy, cnf/php.ini: deploy/php.ini } } ]')
out=$(run "$strict" typo branch main)
expect "unknown keys are refused" "$out" 'keys it does not know \(misspelled\?\): maintainance, environments.typo.drupal: paht, environments.links: maintainance'
sed -i.bak -e '/^maintainance: true$/d' -e '/^    maintainance: ~$/d' -e 's/ paht: project//' "$strict/deploy.yml"
out=$(run "$strict" typo branch main)
expect "x- keys at the top are free" "$out" '== d@h: drupal'
out=$(run "$strict" links branch main)
expect "links in each other are refused" "$out" 'cnf/php.ini and cnf lie in each other'
sed -i.bak 's/^theme: .*$/theme: deploy/' "$strict/deploy.yml"
out=$(run "$strict" typo branch main)
expect "a theme without package-lock.json is refused" "$out" 'deploy/package-lock.json is not in the commit'
echo '{}' >"$strict/deploy/package-lock.json"
echo '{"scripts": {"build": "x"}}' >"$strict/deploy/package.json"
out=$(run "$strict" typo branch main)
expect "a theme without its script is refused" "$out" 'deploy/package.json has no script "live"'
nested=$(project nested '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
environments:
  webroot:
    drupal: [ { host: h, user: d, path: site, webroot: site/web } ]
    app: [ { host: h, user: n, port: 40001, restart: x } ]
  entry:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: n, port: 40001, restart: x, entry: app/current/app.js } ]')
out=$(run "$nested" webroot branch main)
expect "decoupled: a web root in the checkout is refused" "$out" 'the routing would write into the checkout ~/site'
out=$(run "$nested" entry branch main)
expect "an app start file in the app folder is refused" "$out" "the start file cannot lie in the app's folder ~/app"
rm "$nested/nextjs/package-lock.json"
out=$(run "$nested" entry branch main)
expect "decoupled: an app without package-lock.json is refused" "$out" 'nextjs/package-lock.json is missing'
echo '{}' >"$nested/nextjs/package-lock.json"
echo '{"scripts": {}}' >"$nested/nextjs/package.json"
out=$(run "$nested" entry branch main)
expect "decoupled: an app without build script is refused" "$out" 'nextjs/package.json has no build script'

folded=$(project folded-key "
known_hosts:
  - h ssh-ed25519 ${key_a:0:30}
    ${key_a:30}
environments:
  stage:
    drupal: [ { host: h, user: d } ]")
out=$(run "$folded" stage branch main)
expect "a host key that YAML folded over two lines is refused" "$out" 'known_hosts in deploy.yml has no valid key of h '

slash=$(project slash-env '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  preview/eu:
    drupal: [ { host: h, user: d } ]')
out=$(run "$slash" preview/eu branch main)
expect "an environment name with / is refused" "$out" 'The environment "preview/eu" in deploy.yml needs a name of letters'

merges=$(project merges '
known_hosts: ["h ssh-ed25519 AAAA"]
x-site: &site { host: h, user: d }
environments:
  inplace:
    drupal:
      - <<: &paths { path: project }
        host: h
        user: d
  inline:
    drupal:
      - <<: [*site, { path: project }]')
out=$(run "$merges" inplace branch main)
expect "a merge of an anchor defined in place is refused" "$out" 'merge only anchors'
out=$(run "$merges" inline branch main)
expect "a merge list with a map in place is refused" "$out" 'merge only anchors'
anchors=$(project merge-anchors '
known_hosts: ["h ssh-ed25519 AAAA"]
x-site: &site { host: h, user: d }
x-paths: &paths { path: project }
environments:
  list:
    drupal:
      - <<: [*site, *paths]')
out=$(run "$anchors" list branch main)
expect "a merge list of anchors is read" "$out" 'DEPLOY_PATH=project'

cron=$(project cron '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  stage:
    drupal: [ { host: h, user: d, path: project } ]')
printf '%s\n' '# Comments and empty lines stay out.' '' \
  '*/5  *	* * *  drush cron' '@hourly drush php:eval '\''echo "it\x27s 100\%";'\''' \
  '0,30 2-4/2 1-31 JAN mon bin/nightly --flag' >"$cron/deploy/crontab"
out=$(run "$cron" stage branch main)
expect "cron: jobs counted" "$out" '^Cron jobs from deploy/crontab: 3\.$'
expect "cron: fields joined by one space, a tab before the command" "$out" \
  "^export DEPLOY_CRON=\\$'\\*/5 \\* \\* \\* \\*\\\\tdrush cron\\\\n@hourly\\\\tdrush php:eval"
expect "cron: @hourly and the quotes of a command" "$out" "\\\\n@hourly\\\\tdrush php:eval \\\\'echo \"it"
expect "cron: lists, ranges, steps and names" "$out" '0,30 2-4/2 1-31 JAN mon\\tbin/nightly --flag'
expect_not "cron: no comment sent" "$out" 'Comments and empty lines'
: >"$cron/deploy/crontab"
out=$(run "$cron" stage branch main)
expect "cron: an empty deploy/crontab sends no jobs" "$out" "^export DEPLOY_CRON=''$"
expect_not "cron: no count without jobs" "$out" 'Cron jobs from'
rm "$cron/deploy/crontab"
out=$(run "$cron" stage branch main)
expect "cron: no deploy/crontab sends no jobs" "$out" "^export DEPLOY_CRON=''$"
for refused in \
  "MAILTO=someone|line 1: a variable applies to the lines after it" \
  "* * * * drush cron|line 1: \"drush\" is no day of the week" \
  "drush cron|line 1: a job needs five time fields" \
  "*/5 * * * * date +%s|line 1: cron turns a % into a new line" \
  "* * * * * date +\\\\%s|line 1: cron turns a % into a new line" \
  "60 * * * * x|line 1: \"60\" is no minute" \
  "* 24 * * * x|line 1: \"24\" is no hour" \
  "* * 0 * * x|line 1: \"0\" is no day of the month" \
  "* * * 13 * x|line 1: \"13\" is no month" \
  "* * * * 8 x|line 1: \"8\" is no day of the week" \
  "*/0 * * * * x|line 1: \"\*/0\" is no minute" \
  "5-1 * * * * x|line 1: \"5-1\" is no minute" \
  "5/10 * * * * x|line 1: \"5/10\" is no minute" \
  "1, * * * * x|line 1: \"1,\" is no minute" \
  "* * * * mon-fri x|line 1: \"mon-fri\" is no day of the week" \
  "* * * mon * x|line 1: \"mon\" is no month" \
  "60x * * * * drush cron|line 1: \"60x\" is no minute"; do
  printf '%s\n' "${refused%%|*}" >"$cron/deploy/crontab"
  out=$(run "$cron" stage branch main)
  expect "cron: refuses ${refused%%|*}" "$out" "deploy/crontab, ${refused#*|}"
done
printf '* * * * * echo %0600d\n' 0 >"$cron/deploy/crontab"
out=$(run "$cron" stage branch main)
expect "cron: refuses a long command" "$out" 'line 1: the command is longer than 500 characters'
# 150 quotes in 300 characters: 750 once quoted.
printf "* * * * * echo %0150d%s\n" 0 "$(printf "'%.0s" $(seq 150))" >"$cron/deploy/crontab"
out=$(run "$cron" stage branch main)
expect "cron: counts a quote four times" "$out" "line 1: the command is longer than 500 characters \\(a ' counts four\\)"
printf '%s\n' '* * * * * echo 100\%' >"$cron/deploy/crontab"
out=$(run "$cron" stage branch main)
expect "cron: an escaped % passes" "$out" '^Cron jobs from deploy/crontab: 1\.$'

# The files for the servers in conf/, where the deploy read them up to
# v0.5.0: refused, unless a rollback goes back to a commit from before the
# move, which reads them there; other files in conf/ are the project's
# own.
old=$(project old '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  stage:
    drupal: [ { host: h, user: d, path: project } ]')
rm -r "$old/deploy"
mkdir -p "$old/conf"
echo 'memory_limit = 1G' >"$old/conf/php.ini"
out=$(run "$old" stage branch main)
expect "conf/: other files pass" "$out" '^== d@h: drupal'
expect "conf/: other files pass, deploy/ is sent" "$out" '^export DEPLOY_FILES=deploy$'
for moved in crontab routing.htaccess; do
  echo '* * * * * drush cron' >"$old/conf/$moved"
  out=$(run "$old" stage branch main)
  expect "conf/$moved is refused" "$out" \
    "conf/$moved: the deploy reads the files for the servers in deploy/ since v0\.6\.0\. Move each file of conf/ there \(mkdir -p deploy, then git mv conf/<file> deploy/<file>\)"
  expect "conf/$moved is refused, the commands named" "$out" 'change the paths that name them: commands and links in deploy\.yml'
  rm "$old/conf/$moved"
done
echo '*/5 * * * * drush cron' >"$old/conf/crontab"
out=$(DEPLOY_ROLLBACK=true run "$old" stage branch main)
expect "a rollback to a commit with conf/: its jobs are read there" "$out" '^Cron jobs from conf/crontab: 1\.$'
expect "a rollback to a commit with conf/: said" "$out" '^The commit is from before deploy/: its files for the servers are read in conf/\.$'
expect "a rollback to a commit with conf/: sent" "$out" '^export DEPLOY_FILES=conf$'
mkdir -p "$old/deploy"
echo '0 3 * * * drush cron' >"$old/deploy/crontab"
out=$(DEPLOY_ROLLBACK=true run "$old" stage branch main)
expect "a rollback to a commit with files in both folders: conf/ as v0.5.0 read it" "$out" '^Cron jobs from conf/crontab: 1\.$'
rm "$old/conf/crontab"
mkdir -p "$old/deploy/conf"
for moved in crontab php.ini; do
  mv "$old/deploy/crontab" "$old/deploy/conf/$moved"
  out=$(run "$old" stage branch main)
  expect "deploy/conf/$moved is refused" "$out" \
    'deploy/conf/: git mv conf deploy put the folder inside deploy/, where the deploy does not look\. Move its files up \(git mv deploy/conf/<file> deploy/<file>\)\.'
  mv "$old/deploy/conf/$moved" "$old/deploy/crontab"
done

# A command that names conf/ when the commit has none would fail on the
# servers after drush deploy.
commands=$(project commands '
known_hosts: ["h ssh-ed25519 AAAA"]
commands:
  - (cat conf/php.ini && echo x) > ~/cnf/php.ini.new
environments:
  stage:
    drupal: [ { host: h, user: d, path: project } ]')
out=$(run "$commands" stage branch main)
expect "a command that names conf/ without conf/: refused" "$out" \
  'commands in deploy\.yml: "\(cat conf/php\.ini && echo x\) > ~/cnf/php\.ini\.new" names conf, which is not in the commit'
for named in './conf/php.ini' '"$PWD/conf/php.ini"' '$(pwd)/conf/php.ini'; do
  sed -i.bak "s#^  - .*#  - cat $named#" "$commands/deploy.yml"
  out=$(run "$commands" stage branch main)
  expect "a command that names $named without conf/: refused" "$out" 'names conf, which is not in the commit'
done
sed -i.bak 's#^  - .*#  - cd conf \&\& ls#' "$commands/deploy.yml"
out=$(run "$commands" stage branch main)
expect "a command that goes into conf without conf/: refused" "$out" '"cd conf && ls" names conf, which is not in the commit'
sed -i.bak 's#^  - .*#  - conf=~/cnf; cat deploy/php.ini ~/conf/a /etc/x/conf/b myconf/c ../conf/d conf.d/e > $conf/php.ini#' "$commands/deploy.yml"
out=$(run "$commands" stage branch main)
expect "commands: deploy/, a variable conf, conf/ inside a path or above pass" "$out" '^== d@h: drupal'
sed -i.bak 's#^  - .*#  - (cat conf/php.ini \&\& echo x) > ~/cnf/php.ini.new#' "$commands/deploy.yml"
mkdir -p "$commands/conf"
echo 'x = 1' >"$commands/conf/php.ini"
out=$(run "$commands" stage branch main)
expect "commands: conf/ passes where the commit has it" "$out" '^== d@h: drupal'

# Ruby (YAML 1.1) would read 010 as 8, yq (YAML 1.2) as 10.
if ! command -v yq >/dev/null 2>&1; then
  octal=$(project octal '
known_hosts: ["h ssh-ed25519 AAAA"]
dumps_keep: 010
environments:
  stage:
    drupal: [ { host: h, user: d } ]')
  out=$(run "$octal" stage branch main)
  expect "Ruby: a number that YAML 1.2 reads otherwise is refused" "$out" 'write numbers as plain decimals'
  sed -i.bak 's/^dumps_keep: 010$/dumps_keep: !!int 010/' "$octal/deploy.yml"
  out=$(run "$octal" stage branch main)
  expect "Ruby: a tagged number is refused" "$out" 'use no tags such as !!int'
fi

# The checks before and after a deploy, the time limits and the rollback.
out=$(run "$plain" stage branch main)
expect "every website is checked before the first deploys" "$out" '^Would check two-stage@h \(drupal\) before any website changes\.$'
expect_not "the checks come first" "$(sed -n '/^== one-stage@h: drupal$/,$p' <<<"$out")" 'before any website changes'
expect "stage: older code warns" "$out" '^export DEPLOY_OLDER_CODE=warn$'
expect "changed config warns by default" "$out" '^export DEPLOY_CONFIG_CHANGES=warn$'
expect "the status report warns by default" "$out" '^export DEPLOY_STATUS_REPORT=warn$'
expect "stage: no development modules named" "$out" "^export DEPLOY_DEV_MODULES=''$"
expect "default time limits" "$out" '^export DEPLOY_TIMEOUTS=fetch=10\\ composer=20\\ dump=30\\ drush_deploy=30\\ drush=10\\ theme=15\\ commands=15\\ build=20\\ restart=5$'
expect "no rollback by default" "$out" '^export DEPLOY_ROLLBACK=0$'
expect "the actor of a local run" "$out" '^export DEPLOY_ACTOR=.*\\\(from\\ a\\ machine\\\)$'
out=$(run "$plain" production tag v1.2.3)
expect "production: older code stops" "$out" '^export DEPLOY_OLDER_CODE=stop$'
expect "production: development modules named" "$out" '^export DEPLOY_DEV_MODULES=devel\\ devel_generate'

settings=$(project settings '
known_hosts: ["h ssh-ed25519 AAAA"]
config_changes: stop
timeouts: { drush_deploy: 90 }
environments:
  stage:
    older_code: stop
    status_report: ignore
    dev_modules: [devel, kint]
    drupal:
      - host: h
        user: s
        url: "https://s.example/"
        checks:
          - /user/login
          - { path: /jsonapi, status: 200, contains: "jsonapi" }
          - { path: /health, contains: "commit {commit} {short}" }')
out=$(run "$settings" stage branch main)
expect "config_changes: stop" "$out" '^export DEPLOY_CONFIG_CHANGES=stop$'
expect "older_code set on stage" "$out" '^export DEPLOY_OLDER_CODE=stop$'
expect "status_report: ignore" "$out" '^export DEPLOY_STATUS_REPORT=ignore$'
expect "dev_modules listed" "$out" '^export DEPLOY_DEV_MODULES=devel\\ kint$'
expect "a time limit changed, the others kept" "$out" 'drush_deploy=90\\ drush=10'
expect "the url first" "$out" '^Would check https://s\.example/\.$'
expect "a path below the url" "$out" '^Would check https://s\.example/user/login\.$'
expect "a path with status and text" "$out" '^Would check https://s\.example/jsonapi for 200, containing "jsonapi"\.$'
expect "{commit} and {short} in the text" "$out" '^Would check https://s\.example/health, containing "commit 0123456789abcdef0123456789abcdef01234567 0123456"\.$'

for refused in \
  'older_code: maybe|older_code of stage in deploy.yml must be stop or warn, not "maybe"' \
  'config_changes: always|config_changes of stage in deploy.yml must be stop, warn or ignore' \
  'status_report: true|status_report in deploy.yml must be stop, warn or ignore' \
  'timeouts: { composer: 0 }|timeouts in deploy.yml must be a map of kinds of steps to minutes' \
  'timeouts: { npm: 5 }|timeouts in deploy.yml knows no step "npm"' \
  'dev_modules: [Devel]|dev_modules in deploy.yml: "Devel" is no module' \
  'dev_modules: devel|dev_modules in deploy.yml must be a list of module names'; do
  bad=$(project "bad-${refused%%:*}" "
known_hosts: [\"h ssh-ed25519 AAAA\"]
${refused%%|*}
environments:
  stage:
    drupal: [ { host: h, user: s } ]")
  out=$(run "$bad" stage branch main)
  expect "refuses ${refused%%|*}" "$out" "${refused#*|}"
  expect_not "${refused%%|*} deploys nothing" "$out" '^== '
done
for refused in \
  'checks: [user/login]|checks of s@h in deploy.yml must be a list of paths' \
  'checks: [{ path: /a, code: 200 }]|checks of s@h in deploy.yml must be a list of paths' \
  'checks: [{ path: /a, status: 99 }]|checks of s@h in deploy.yml must be a list of paths' \
  'checks: [/a b]|checks of s@h in deploy.yml must be a list of paths'; do
  bad=$(project bad-checks "
known_hosts: [\"h ssh-ed25519 AAAA\"]
environments:
  stage:
    drupal:
      - { host: h, user: s, url: \"https://s.example\", ${refused%%|*} }")
  out=$(run "$bad" stage branch main)
  expect "refuses ${refused%%|*}" "$out" "${refused#*|}"
done
bad=$(project checks-without-url '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  stage:
    drupal: [ { host: h, user: s, checks: [/user/login] } ]')
out=$(run "$bad" stage branch main)
expect "checks need the url" "$out" 'checks of s@h in deploy.yml need the website.s url'

no_lock=$(project no-lock '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  stage:
    drupal: [ { host: h, user: s } ]')
rm "$no_lock/composer.lock"
out=$(run "$no_lock" stage branch main)
expect "a commit without composer.lock is refused" "$out" 'composer.lock is not in the commit'
expect_not "a commit without composer.lock deploys nothing" "$out" '^== '

# composer validate, with stand-ins for its answers: 0 fits, 2 is a lock
# that does not fit, 1 is Composer failing (it gives 1 for warnings only
# with --strict, which the check does not pass).
mkdir -p "$work/composer-bin"
cat >"$work/composer-bin/composer" <<'EOF'
#!/usr/bin/env bash
echo "${COMPOSER_ANSWER_TEXT:-}"
exit "$COMPOSER_ANSWER"
EOF
chmod +x "$work/composer-bin/composer"
validate() {
  (cd "$plain" && PATH="$work/composer-bin:$PATH" COMPOSER_ANSWER=$1 COMPOSER_ANSWER_TEXT=$2 GITHUB_ACTIONS= \
    DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=stage GITHUB_REPOSITORY=example/site \
    GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 GITHUB_REF_TYPE=branch GITHUB_REF_NAME=main \
    bash "$package_dir/bin/deploy" 2>&1) || true
}
out=$(validate 0 "")
expect "composer validate: a fitting lock" "$out" '^composer\.lock belongs to composer\.json\.$'
out=$(validate 2 "- The lock file is not up to date with the latest changes in composer.json")
expect "composer validate: a lock that does not fit is shown" "$out" '^- The lock file is not up to date'
expect "composer validate: a lock that does not fit stops" "$out" '::error::composer validate finds errors'
expect_not "composer validate: a lock that does not fit deploys nothing" "$out" '^== '
out=$(validate 1 "Parse error on line 1")
expect "composer validate: Composer failing stops" "$out" '::error::composer validate finds errors'

# DEPLOY_ROLLBACK and DEPLOY_RESTORE_DUMP, as the action's inputs give them.
rollback() {
  (cd "$plain" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production GITHUB_REPOSITORY=example/site \
    GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 GITHUB_REF_TYPE=tag GITHUB_REF_NAME=v1.2.2 \
    DEPLOY_ROLLBACK=$1 DEPLOY_RESTORE_DUMP=$2 DEPLOY_SLACK_TOKEN=xoxb-test bash "$package_dir/bin/deploy" 2>&1) || true
}
out=$(rollback true false)
expect "rollback: said" "$out" '^Rollback: older code may replace newer code on the websites\.$'
expect "rollback: sent" "$out" '^export DEPLOY_ROLLBACK=1$'
expect "rollback: no restore" "$out" '^export DEPLOY_RESTORE_DUMP=0$'
expect "rollback: Slack says so" "$out" ':white_check_mark: \*SUCCESS:\* Rollback of example/site, v1\.2\.2 \(0123456\), to production'
out=$(rollback true true)
expect "restore-dump: sent" "$out" '^export DEPLOY_RESTORE_DUMP=1$'
expect "restore-dump: said" "$out" 'each Drupal website gets back the dump from before the deploy it undoes'
out=$(rollback false true)
expect "restore-dump needs rollback" "$out" 'restore-dump needs rollback'
out=$(rollback yes false)
expect "rollback: a wrong value is refused" "$out" 'rollback must be true or false, not "yes"'

# The warnings of the websites reach Slack: ssh is replaced by a script
# that passes the checks with a warning and deploys with two more.
cat >"$work/bin/ssh" <<'SSH'
#!/usr/bin/env bash
if grep -q '^export DEPLOY_PHASE=check$'; then
  printf '::group::Checks before any change\n::warning::Configuration was changed on ~/web since the last deploy; drush deploy overwrites it: system.site.\r\n'
else
  printf '::group::Checks after the deploy\n::warning::3 errors were logged on ~/web during the deploy.\n::warning::Development modules are on in stage (~/web): devel.\n::warning::A fourth.\n'
fi
SSH
warned=$(project warned '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  stage:
    drupal: [ { host: h, user: d } ]')
: >"$work/state-warnings"
out=$( (cd "$warned" && PATH="$work/bin:$PATH" GITHUB_ACTIONS=true DEPLOY_STATE="$work/state-warnings" \
  DEPLOY_ENVIRONMENT=stage GITHUB_REPOSITORY=example/site GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 \
  GITHUB_REF_TYPE=branch GITHUB_REF_NAME=main bash "$package_dir/bin/deploy" 2>&1) || true)
expect "the checks run first" "$out" '^== d@h: drupal, checks$'
expect "then the deploy" "$out" '^Deployed main \(0123456\) to stage\.$'
out=$(notify production success "" "$work/state-warnings")
expect "notify: how many warnings" "$out" 'Warnings \(4\):'
expect "notify: the first warning, without the carriage return" "$out" '^• Configuration was changed on ~/web since the last deploy; drush deploy overwrites it: system\.site\.$'
expect "notify: three warnings shown" "$out" '^• Development modules are on in stage \(~/web\): devel\.$'
expect_not "notify: not the fourth" "$out" '^• A fourth\.$'
expect "notify: the rest counted" "$out" '^… and 1 more in the run log\.$'

echo "$passed passed, $failed failed."
[ "$failed" = 0 ]
