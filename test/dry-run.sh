#!/usr/bin/env bash
# Checks bin/deploy without servers: config reading, the decoupled detection,
# the tag rule, the files of deploy/ and assets/scaffold/ and Drupal's
# settings of the environment, and the values sent to the servers, all in
# dry-run mode.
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

# Writes the composer.lock of the folder $1 for its composer.json, with
# Composer's content-hash: the md5 of the keys that Composer compares, the
# top ones sorted, as PHP's json_encode writes them. $2: its packages, as
# JSON.
lock_for() {
  local hash
  hash=$(jq -cj '{name, version, require, "require-dev", conflict, replace, provide, "minimum-stability",
      "prefer-stable", repositories, extra} | with_entries(select(.value != null)) | to_entries | sort_by(.key) | from_entries' \
    "$1/composer.json" | sed 's#/#\\/#g' | { md5sum 2>/dev/null || md5; } | cut -d' ' -f1)
  printf '{"content-hash": "%s", "packages": [%s], "packages-dev": []}\n' "$hash" "${2:-}" >"$1/composer.lock"
}

# Writes composer.json of the folder $1, in which Composer's scaffold maps
# each settings and services file of assets/scaffold/ into the site folder
# of the web root web/ ($2: more of the mapping, as JSON), and its
# composer.lock ($3: its packages, as JSON).
compose() {
  local more=${2:-}
  [ -n "$more" ] || more='{}'
  (cd "$1" && find assets/scaffold -maxdepth 1 -type f \( -name 'settings*.php' -o -name '*.services.yml' \) 2>/dev/null | LC_ALL=C sort) |
    jq -Rn --argjson more "$more" '[inputs | {key: ("[web-root]/sites/default/" + ltrimstr("assets/scaffold/")), value: .}]
      | from_entries + $more | {name: "example/site", extra: {"drupal-scaffold": {locations: {"web-root": "web/"}, "file-mapping": .}}}' >"$1/composer.json"
  lock_for "$1" "${3:-}"
}

# A project folder with deploy.yml from the given text, Drupal's settings
# for each of its environments, a theme folder and the files a decoupled
# project and links need.
project() {
  local dir="$work/$1"
  mkdir -p "$dir/web/themes/custom/x" "$dir/deploy/apache-decoupled" "$dir/deploy/php" "$dir/files"
  echo 'Linked into the home.' >"$dir/files/notes.txt"
  echo '{"scripts": {"build": "x"}}' >"$dir/web/themes/custom/x/package.json"
  echo '{}' >"$dir/web/themes/custom/x/package-lock.json"
  local text=${2//ssh-ed25519 AAAA/ssh-ed25519 $key_a}
  printf '%s\n' "${text//ssh-ed25519 BBBB/ssh-ed25519 $key_b}" >"$dir/deploy.yml"
  # Drupal's settings for each environment of deploy.yml.
  mkdir -p "$dir/assets/scaffold"
  echo '<?php' >"$dir/assets/scaffold/settings.php"
  awk '/^environments:/ { in_list = 1; next } /^[^ ]/ { in_list = 0 }
    in_list && match($0, /^  [A-Za-z0-9._-]+:/) { print substr($0, 3, RLENGTH - 3) }' <<<"$2" |
    while IFS= read -r name; do
      echo '<?php' >"$dir/assets/scaffold/settings.$name.php"
    done
  compose "$dir"
  echo 'RewriteRule ^(.*)$ http://127.0.0.1:3000/$1 [P,L]' >"$dir/deploy/apache-decoupled/routing.htaccess"
  echo 'max_input_vars = 4000' >"$dir/deploy/php/php.ini"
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
  staging:
    maintenance: true
    drupal:
      - { host: h, user: one-staging, path: web, url: "https://one.example" }
      - { host: h, user: two-staging, path: web }
  production:
    drupal:
      - { host: h, user: one-production }')

out=$(run "$plain" staging branch main)
plain_out=$out
expect "plain: not decoupled" "$out" '^Decoupled: no\.$'

# Drupal's settings come from assets/scaffold/, mapped into the site folder:
# settings.php and the environment's file have to be in the commit, and
# nothing in web/sites/default may be tracked.
mv "$plain/assets/scaffold/settings.staging.php" "$work/settings.staging.php"
out=$(run "$plain" staging branch main)
expect "settings: the environment's file is required" "$out" '^::error::assets/scaffold/settings\.staging\.php is not in the commit, and Drupal picks the settings of staging from it'
mv "$work/settings.staging.php" "$plain/assets/scaffold/settings.staging.php"
mv "$plain/assets/scaffold/settings.php" "$work/settings.php"
out=$(run "$plain" staging branch main)
expect "settings: settings.php is required" "$out" '^::error::assets/scaffold/settings\.php is not in the commit'
mv "$work/settings.php" "$plain/assets/scaffold/settings.php"
mkdir -p "$plain/web/sites/default"
echo '<?php' >"$plain/web/sites/default/settings.environment.php"
out=$(run "$plain" staging branch main)
expect "settings: a file in the site folder is refused" "$out" '^::error::web/sites/default/settings\.environment\.php is tracked, and nothing in web/sites/default may be'
rm -r "$plain/web/sites"
echo 'parameters: {}' >"$plain/assets/scaffold/project.services.yml"
out=$(run "$plain" staging branch main)
expect "settings: an unmapped services file is refused" "$out" "^::error::Composer's scaffold writes assets/scaffold/project\\.services\\.yml into Drupal's web root only where composer\\.json maps it, and it does not: add \"\\[web-root\\]/sites/default/project\\.services\\.yml\": \"assets/scaffold/project\\.services\\.yml\" to extra\\.drupal-scaffold\\.file-mapping\\.$"
compose "$plain"
out=$(run "$plain" staging branch main)
expect_not "settings: a mapped services file passes" "$out" '::error::'
expect "settings: with every file the dry run ends" "$out" '^Decoupled: no\.$'
rm "$plain/assets/scaffold/project.services.yml"
compose "$plain"
out=$plain_out
expect "plain: both websites" "$out" '== one-staging@h: drupal'
expect "plain: second website" "$out" '== two-staging@h: drupal'
expect "plain: maintenance set" "$out" '^export DEPLOY_MAINTENANCE=1$'
expect "plain: one dump outside production" "$out" '^export DEPLOY_DUMPS_KEEP=1$'
expect "plain: no dev packages" "$out" '^export DEPLOY_COMPOSER_DEV=0$'
expect "plain: theme" "$out" '^export DEPLOY_THEME=web/themes/custom/x$'
expect "plain: commands" "$out" "DEPLOY_COMMANDS=\\$'drush theme:dev off\\\\necho done'"
expect "plain: token not exported" "$out" '^DEPLOY_GITHUB_TOKEN: set, not exported$'
expect_not "plain: token value" "$out" 'ghs_test'
expect_not "plain: no exported token" "$out" 'export DEPLOY_GITHUB_TOKEN'
expect "plain: url checked" "$out" 'Would check https://one.example\.'
expect_not "plain: no Slack for staging" "$out" 'Would post to Slack'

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
out=$(run "$plain" staging-two branch main)
expect "unknown environment" "$out" 'has no environment "staging-two"'

decoupled=$(project decoupled '
slack: { channel: C2 }
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  integration:
    drupal:
      - { host: h, user: site-integration-backend, path: project, webroot: www, links: { etc/notes.txt: files/notes.txt } }
    app:
      - { host: h, user: site-integration-frontend, port: 40001, entry: app.js, restart: "sudo service nodejs-x restart" }')
mkdir -p "$decoupled/nextjs"
echo '{"scripts": {"build": "next build"}}' >"$decoupled/nextjs/package.json"
echo '{}' >"$decoupled/nextjs/package-lock.json"
lock_for "$decoupled" '{"name": "helga-agentur/turbo-next", "version": "1.0.0", "type": "library"}'

out=$(run "$decoupled" integration tag v0.1.0-beta.2)
expect "decoupled: found" "$out" '^Decoupled: yes, app in nextjs/\.$'
expect "decoupled: Drupal first" "$out" '== site-integration-backend@h: drupal'
expect "decoupled: app website" "$out" '== site-integration-frontend@h: app'
expect "decoupled: port to Drupal" "$out" '^export DEPLOY_APP_PORT=40001$'
expect "decoupled: links" "$out" "DEPLOY_LINKS=\\$'etc/notes.txt\\\\tfiles/notes.txt'"
expect "decoupled: restart" "$out" "^export DEPLOY_APP_RESTART=sudo\\\\ service\\\\ nodejs-x\\\\ restart$"
expect "decoupled: app path default" "$out" '^export DEPLOY_PATH=app$'
expect "decoupled: releases kept" "$out" '^export DEPLOY_RELEASES_KEEP=3$'
expect "integration: Slack by default" "$out" 'Would post to Slack channel C2'

sed -i.bak 's/^slack:.*$/decoupled: false/' "$decoupled/deploy.yml"
out=$(run "$decoupled" integration tag v0.1.0)
expect "decoupled: switched off in config" "$out" '^Decoupled: no\.$'
expect_not "decoupled off: no app deploy" "$out" ': app$'

lock_for "$decoupled"
sed -i.bak 's/^decoupled: false$/decoupled: auto/' "$decoupled/deploy.yml"
out=$(run "$decoupled" integration tag v0.1.0)
expect "auto: app websites without the framework in composer.lock are refused" "$out" 'integration in deploy.yml lists app websites, but the project does not look decoupled'

missing_app=$(project missing-app '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
environments:
  staging:
    drupal: [ { host: h, user: s } ]')
out=$(run "$missing_app" staging branch main)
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
  demo:
    tags: stable
    drupal: [ { host: h, user: s } ]
  preview:
    drupal: [ { host: h, user: "-oProxyCommand=x" } ]')
out=$(run "$custom" demo branch main)
expect "a custom environment with the stable rule" "$out" 'demo takes a stable tag'
out=$(run "$custom" demo tag v2.0.0)
expect "a custom environment takes its tag" "$out" '== s@h: drupal'
out=$(run "$custom" preview branch main)
expect "a user that looks like an option is refused" "$out" 'has no valid host or user'

port=$(project bad-port '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
environments:
  staging:
    drupal: [ { host: h, user: s } ]
    app: [ { host: h, user: n, port: "40001; rm", restart: x } ]')
out=$(run "$port" staging branch main)
expect "a port that is no number is refused" "$out" 'needs a port from 1 to 65535'

anchors=$(project anchors '
known_hosts: ["h ssh-ed25519 AAAA"]
x-site: &site { host: h, path: web }
environments:
  staging:
    drupal: [ { <<: *site, user: s } ]')
out=$(run "$anchors" staging branch main)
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
printf 'failed_at=%q\nreason=%q\n' 'one-production@h, step "Composer install"' 'Your requirements could not be resolved.' >"$work/state"
out=$(notify production failure "" "$work/state")
expect "notify: failed step" "$out" '^At one-production@h, step "Composer install"\.$'
expect "notify: error text" "$out" '^Your requirements could not be resolved\.$'
out=$(notify staging failure)
expect_not "notify: staging is not listed" "$out" 'Would post'

# Every website is checked before the first one is deployed.
late=$(project late-errors '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
environments:
  staging:
    drupal: [ { host: h, user: one }, { host: "bad host", user: two } ]
    app: [ { host: h, user: n, port: 40001, restart: x } ]
  integration:
    drupal: [ { host: h, user: one } ]
    app: [ { host: h, user: n, port: 40001 } ]
  production:
    drupal: "h"')
out=$(run "$late" staging branch main)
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
  staging:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: a1, port: 40001, restart: x }, { host: h, user: a2, port: 40002, restart: x } ]')
out=$(run "$ports" staging branch main)
expect "each app website gets its own port" "$out" '^export DEPLOY_APP_PORT=40002$'

slackbad=$(project slack-bad '
known_hosts: ["h ssh-ed25519 AAAA"]
slack: C1
environments:
  staging:
    drupal: [ { host: h, user: d } ]')
out=$(run "$slackbad" staging branch main)
expect "a wrong slack section is named" "$out" 'slack in deploy.yml needs a channel ID'

printf 'failed_at=%q\nreason=%q\n' 'one-production@h' 'drupal/core <10.3 & <!here>' >"$work/state"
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
    drupal: [ { host: h, user: d, links: { etc/notes.txt: files/missing.txt } } ]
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
expect "a link to a missing file is refused" "$out" 'files/missing.txt is not in the commit'
out=$(run "$types" unknown-host branch main)
expect "a host without a key is refused in a dry run too" "$out" 'known_hosts in deploy.yml has no valid key of other.example.com'
out=$(run "$types" bad-url branch main)
expect "a url without scheme is refused" "$out" 'url of d@h in deploy.yml must start with https://'

nofolder=$(project no-theme '
known_hosts: ["h ssh-ed25519 AAAA"]
theme: web/themes/custom/missing
environments:
  staging:
    drupal: [ { host: h, user: d } ]')
out=$(run "$nofolder" staging branch main)
expect "a missing theme folder is refused" "$out" 'the folder web/themes/custom/missing is not in the commit'

block=$(project known-hosts-block '
known_hosts: |
  h ssh-ed25519 AAAA
  h2 ssh-ed25519 BBBB
environments:
  staging:
    drupal: [ { host: h2, user: d } ]
  listed:
    drupal: [ { host: h, user: d } ]')
out=$(run "$block" staging branch main)
expect "known_hosts as a block of lines" "$out" '== d@h2: drupal'

nonmap=$(project environments-list '
known_hosts: ["h ssh-ed25519 AAAA"]
environments: [staging]')
out=$(run "$nonmap" staging branch main)
expect "environments that are no map are named" "$out" 'environments in deploy.yml must map each environment'

app=$(project app-checks '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
environments:
  staging:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: n, port: 40001, restart: x, entry: /home/n/app.js } ]
  zero:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: n, port: 0, restart: x } ]
  list-restart:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: n, port: 40001, restart: [a, b] } ]')
out=$(run "$app" staging branch main)
expect "an absolute entry is refused" "$out" 'entry of n@h in deploy.yml must be a path in the home'
out=$(run "$app" zero branch main)
expect "port 0 is refused" "$out" 'needs a port from 1 to 65535'
out=$(run "$app" list-restart branch main)
expect "a restart that is a list is refused" "$out" 'for path, webroot, url, restart and entry'
rm "$app/deploy/apache-decoupled/routing.htaccess"
out=$(run "$app" zero branch main)
expect "a decoupled project without routing file is refused" "$out" 'deploy/apache-decoupled/routing.htaccess with its proxy to 127.0.0.1:3000 is missing'
rm -r "$app/nextjs"
out=$(run "$app" zero branch main)
expect "decoupled: true without the app folder is refused" "$out" 'nextjs/package.json is missing'

# A token in the origin's address never shows.
local_run=$(project local-run '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  staging:
    drupal: [ { host: h, user: d } ]
  production:
    drupal: [ { host: h, user: d } ]')
git -C "$local_run" init -q
echo '<?php' >"$local_run/web/index.php"
git -C "$local_run" add web/index.php assets composer.json composer.lock
git -C "$local_run" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m one
git -C "$local_run" remote add origin https://x-access-token:ghp_secret@github.com/acme/site.git
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=staging bash "$package_dir/bin/deploy" 2>&1) || true)
expect "a local run reads owner/name from origin" "$out" '^export DEPLOY_REPOSITORY=acme/site$'
expect_not "a token in origin never shows" "$out" 'ghp_secret'
git -C "$local_run" remote set-url origin https://github.com/acme/site.git/
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=staging bash "$package_dir/bin/deploy" 2>&1) || true)
expect "an origin ending in .git/ gives owner/name" "$out" '^export DEPLOY_REPOSITORY=acme/site$'

# Composer creates the web root: a commit that tracks nothing in web/ is
# deployed, where composer.json names web/ as its web root, also as ./web.
no_web=$(project no-web '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  staging:
    drupal: [ { host: h, user: d } ]')
git -C "$no_web" init -q
git -C "$no_web" add assets composer.json composer.lock
git -C "$no_web" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m one
git -C "$no_web" remote add origin https://github.com/acme/site.git
no_web_run() { (cd "$no_web" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=staging bash "$package_dir/bin/deploy" 2>&1) || true; }
out=$(no_web_run)
expect_not "docroot: a commit without web/ passes" "$out" '::error::'
expect "docroot: a commit without web/ is deployed into web" "$out" '^export DEPLOY_DOCROOT=web$'
web_root() {
  jq "$1" "$no_web/composer.json" >"$no_web/composer.json.new" && mv "$no_web/composer.json.new" "$no_web/composer.json"
  lock_for "$no_web"
  git -C "$no_web" add composer.json composer.lock
  git -C "$no_web" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m "$1"
}
web_root '.extra["drupal-scaffold"].locations["web-root"] = "./web"'
out=$(no_web_run)
expect_not "docroot: the web root ./web is web" "$out" '::error::'
web_root 'del(.extra["drupal-scaffold"].locations)'
out=$(no_web_run)
expect "docroot: composer.json without a web root is refused" "$out" "^::error::composer\\.json names no web root: set extra\\.drupal-scaffold\\.locations\\.web-root to \"web/\", docroot in deploy\\.yml, where Composer's scaffold writes Drupal's web root and settings\\.$"
web_root '.extra["drupal-scaffold"].locations["web-root"] = "./"'
out=$(no_web_run)
expect "docroot: the project's root as web root is refused" "$out" 'docroot in deploy\.yml is web, but Composer.s scaffold writes Drupal.s web root and settings into \./ '
web_root '.extra["drupal-scaffold"].locations["web-root"] = "web/"'
rm -rf "$no_web/web"
echo 'not a folder' >"$no_web/web"
git -C "$no_web" add web
git -C "$no_web" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m file
out=$(no_web_run)
expect "docroot: a file in its place is refused" "$out" '^::error::docroot in deploy\.yml: web is no folder in the commit\.$'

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
  DEPLOY_ENVIRONMENT=staging GITHUB_REPOSITORY=example/site GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 \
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
  staging:
    drupal: [ { host: h, user: d } ]')
out=$(run "$multi" staging branch main)
expect "a list item of several lines is refused" "$out" 'a list of one-line commands'

block_commands=$(project block-commands '
known_hosts: ["h ssh-ed25519 AAAA"]
commands: |
  drush cr
  echo done
environments:
  staging:
    drupal: [ { host: h, user: d } ]')
out=$(run "$block_commands" staging branch main)
expect "commands as a block of lines" "$out" "DEPLOY_COMMANDS=\\\$'drush cr\\\\necho done'"

# A merge key after other keys would be read two ways: refused.
merge=$(project merge-key-first '
known_hosts: ["h ssh-ed25519 AAAA"]
x-site: &site { host: h, user: one-staging }
environments:
  staging:
    drupal: [ { <<: *site, user: two-staging } ]')
out=$(run "$merge" staging branch main)
expect "a merge key first is read, its own keys win" "$out" '== two-staging@h: drupal'
merge=$(project merge-key-late '
known_hosts: ["h ssh-ed25519 AAAA"]
x-site: &site { host: h, user: one-staging }
environments:
  staging:
    drupal: [ { user: two-staging, <<: *site } ]')
out=$(run "$merge" staging branch main)
expect "a merge key after other keys is refused" "$out" 'put each merge key \(<<:\) first in its map'

# The app websites get no package token.
two_kinds=$(project two-kinds '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
environments:
  staging:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: n, port: 40001, restart: x } ]
  webroot-link:
    drupal: [ { host: h, user: d, links: { www: web } } ]
    app: [ { host: h, user: n, port: 40001, restart: x } ]')
out=$(run "$two_kinds" staging branch main)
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
    drupal: [ { host: h, user: d, links: { etc/notes.txt: files/notes.txt } } ]
YML
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production bash "$package_dir/bin/deploy" 2>&1) || true)
expect "a file only on disk is not in the commit" "$out" 'files/notes.txt is not in the commit'
git -C "$local_run" add files/notes.txt
git -C "$local_run" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m php.ini
git -C "$local_run" tag v1.2.4
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production bash "$package_dir/bin/deploy" 2>&1) || true)
expect "a file in the commit passes" "$out" '^export DEPLOY_LINKS='
# In a checkout, deploy/ counts as the commit has it: a file only on disk is
# left out, a committed one that nothing reads is refused.
mkdir -p "$local_run/deploy/cron"
echo '* * * * * drush cron' >"$local_run/deploy/crontab"
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production bash "$package_dir/bin/deploy" 2>&1) || true)
expect_not "deploy files: a file only on disk does not count" "$out" 'Nothing reads'
git -C "$local_run" add deploy/crontab
git -C "$local_run" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m crontab
git -C "$local_run" tag v1.2.5
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production bash "$package_dir/bin/deploy" 2>&1) || true)
expect "deploy files: a committed file that nothing reads is refused" "$out" '^::error::Nothing reads deploy/crontab: the files of deploy/ are apache-decoupled/routing\.htaccess, cron/crontab, modsecurity/waf\.conf and php/php\.ini, each in the folder of its program'
git -C "$local_run" mv deploy/crontab deploy/cron/crontab
git -C "$local_run" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m cron
git -C "$local_run" tag v1.2.6
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production bash "$package_dir/bin/deploy" 2>&1) || true)
expect "deploy files: in the folder of its program, it is read" "$out" '^Cron jobs from deploy/cron/crontab: 1\.$'
git -C "$local_run" mv deploy/cron/crontab files/crontab
ln -s ../../files/crontab "$local_run/deploy/cron/crontab"
git -C "$local_run" add deploy/cron/crontab
git -C "$local_run" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m link
git -C "$local_run" tag v1.2.7
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production bash "$package_dir/bin/deploy" 2>&1) || true)
expect "deploy files: a link in the commit is refused" "$out" '^::error::deploy/cron/crontab is a link in the commit, and the servers would read its target.s name'

# Drupal's settings are read from the commit: a tracked file in the site
# folder is refused, an ignored one is not, and a settings file only on
# disk does not count.
git -C "$local_run" rm -q deploy/cron/crontab
mkdir -p "$local_run/web/sites/default"
echo '<?php' >"$local_run/web/sites/default/settings.environment.php"
git -C "$local_run" add web/sites/default/settings.environment.php
git -C "$local_run" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m tracked
git -C "$local_run" tag v1.2.8
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production bash "$package_dir/bin/deploy" 2>&1) || true)
expect "settings: a file tracked in the site folder is refused" "$out" '^::error::web/sites/default/settings\.environment\.php is tracked, and nothing in web/sites/default may be'
git -C "$local_run" rm -q --cached web/sites/default/settings.environment.php
printf '/web/sites/default/*\n' >"$local_run/.gitignore"
echo '<?php' >"$local_run/web/sites/default/settings.php"
git -C "$local_run" add .gitignore
git -C "$local_run" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m ignored
git -C "$local_run" tag v1.2.9
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production bash "$package_dir/bin/deploy" 2>&1) || true)
expect_not "settings: ignored files in the site folder pass" "$out" '::error::'
expect "settings: with ignored files the dry run ends" "$out" '^Would check d@h'
git -C "$local_run" rm -q --cached assets/scaffold/settings.production.php
git -C "$local_run" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m 'not committed'
git -C "$local_run" tag v1.2.10
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production bash "$package_dir/bin/deploy" 2>&1) || true)
expect "settings: the environment's file only on disk is refused" "$out" '^::error::assets/scaffold/settings\.production\.php is not in the commit'
git -C "$local_run" add assets/scaffold/settings.production.php
rm -r "$local_run/web/sites/default"
ln -s ../../files "$local_run/web/sites/default"
git -C "$local_run" add web/sites/default
git -C "$local_run" -c user.email=t@t -c user.name=t -c commit.gpgSign=false commit -q -m 'site folder link'
git -C "$local_run" tag v1.2.11
out=$( (cd "$local_run" && DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=production bash "$package_dir/bin/deploy" 2>&1) || true)
expect "settings: a site folder that is a link is refused" "$out" '^::error::web/sites/default is no folder in the commit'

# Without the commit, a file on disk counts unless git ignores it.
on_disk=$(project on-disk '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  staging:
    drupal: [ { host: h, user: d } ]')
git -C "$on_disk" init -q
mkdir -p "$on_disk/web/sites/default"
echo '<?php' >"$on_disk/web/sites/default/settings.php"
out=$(run "$on_disk" staging branch main)
expect "settings: from disk, a file in the site folder is refused" "$out" '^::error::web/sites/default/settings\.php is tracked'
printf '/web/sites/default/*\n' >"$on_disk/.gitignore"
out=$(run "$on_disk" staging branch main)
expect_not "settings: from disk, an ignored file in the site folder passes" "$out" '::error::'

# The files of assets/scaffold/ are Composer's scaffold's, which reads them
# only where composer.json maps them where their names say.
scaffold=$(project scaffold '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  staging:
    drupal: [ { host: h, user: d } ]')
echo 'Options -Indexes' >"$scaffold/assets/scaffold/prepend.htaccess"
echo 'Header set X-Test 1' >"$scaffold/assets/scaffold/append.htaccess"
echo 'Disallow: /search' >"$scaffold/assets/scaffold/append.robots.txt"
out=$(run "$scaffold" staging branch main)
expect "scaffold: an unmapped file is refused" "$out" "^::error::Composer's scaffold reads assets/scaffold/append\.htaccess only where composer\.json maps it, and it does not: add \"append\": \"assets/scaffold/append\.htaccess\" to \"\[web-root\]/\.htaccess\" in extra\.drupal-scaffold\.file-mapping\.$"
scaffold_map() {
  compose "$scaffold" "$1"
}
scaffold_map '{"[web-root]/.htaccess": {"prepend": "assets/scaffold/prepend.htaccess", "append": "assets/scaffold/append.htaccess"}, "[web-root]/robots.txt": {"append": "./assets/scaffold/append.robots.txt"}}'
out=$(run "$scaffold" staging branch main)
expect_not "scaffold: mapped files pass" "$out" '::error::'
expect "scaffold: the dry run ends" "$out" '^Would check d@h'
scaffold_map '{"[web-root]/.htaccess": {"prepend": "assets/scaffold/append.htaccess", "append": "assets/scaffold/prepend.htaccess"}, "[web-root]/robots.txt": {"append": "assets/scaffold/append.robots.txt"}}'
out=$(run "$scaffold" staging branch main)
expect "scaffold: a file mapped against its name is refused" "$out" 'add "append": "assets/scaffold/append\.htaccess" to "\[web-root\]/\.htaccess"'
scaffold_map '{"[web-root]/.htaccess": {"prepend": "assets/scaffold/prepend.htaccess", "append": "assets/scaffold/append.htaccess"}, "[web-root]/robots.txt": "assets/scaffold/append.robots.txt"}'
out=$(run "$scaffold" staging branch main)
expect "scaffold: robots.txt replaced, not appended, is refused" "$out" 'add "append": "assets/scaffold/append\.robots\.txt" to "\[web-root\]/robots\.txt"'
scaffold_map '{"[web-root]/.htaccess": {"prepend": "assets/scaffold/prepend.htaccess", "append": "assets/scaffold/append.htaccess"}, "[web-root]/robots.txt": {"append": "assets/scaffold/append.robots.txt"}, "[web-root]/sites/default/settings.php": "assets/scaffold/settings.staging.php"}'
out=$(run "$scaffold" staging branch main)
expect "scaffold: a settings file mapped to another's place is refused" "$out" 'add "\[web-root\]/sites/default/settings\.php": "assets/scaffold/settings\.php" to extra\.drupal-scaffold\.file-mapping'
scaffold_map '{"[web-root]/.htaccess": {"prepend": "assets/scaffold/prepend.htaccess", "append": "assets/scaffold/append.htaccess"}, "[web-root]/robots.txt": {"append": "assets/scaffold/append.robots.txt"}, "[web-root]/sites/default/settings.php": {"path": "assets/scaffold/settings.php", "overwrite": true}}'
out=$(run "$scaffold" staging branch main)
expect_not "scaffold: a settings file mapped with path passes" "$out" '::error::'
scaffold_map '{"[web-root]/.htaccess": {"prepend": "assets/scaffold/prepend.htaccess", "append": "assets/scaffold/append.htaccess"}, "[web-root]/robots.txt": {"append": "assets/scaffold/append.robots.txt"}, "[web-root]/sites/default/settings.php": {"path": "./assets/scaffold/settings.php", "overwrite": false}}'
out=$(run "$scaffold" staging branch main)
expect "scaffold: a settings file written only once is refused" "$out" '^::error::composer\.json maps assets/scaffold/settings\.php with "overwrite": false'
scaffold_map '{"[web-root]/.htaccess": {"prepend": "assets/scaffold/prepend.htaccess", "append": "assets/scaffold/append.htaccess"}, "[web-root]/robots.txt": {"append": "assets/scaffold/append.robots.txt"}, "[web-root]/sites/default/settings.php": false}'
out=$(run "$scaffold" staging branch main)
expect "scaffold: a settings file mapped to false is refused" "$out" 'add "\[web-root\]/sites/default/settings\.php": "assets/scaffold/settings\.php"'
mkdir -p "$scaffold/assets/scaffold/sub"
echo 'parameters: {}' >"$scaffold/assets/scaffold/sub/extra.services.yml"
echo 'parameters: {}' >"$scaffold/assets/scaffold/my site.services.yml"
scaffold_map '{"[web-root]/.htaccess": {"prepend": "assets/scaffold/prepend.htaccess", "append": "assets/scaffold/append.htaccess"}, "[web-root]/robots.txt": {"append": "assets/scaffold/append.robots.txt"}}'
out=$(run "$scaffold" staging branch main)
expect "scaffold: a file in a folder there needs a mapping" "$out" "^::error::Composer's scaffold reads assets/scaffold/sub/extra\.services\.yml only where composer\.json maps it, and it does not: map it"
scaffold_map '{"[web-root]/.htaccess": {"prepend": "assets/scaffold/prepend.htaccess", "append": "assets/scaffold/append.htaccess"}, "[web-root]/robots.txt": {"append": "assets/scaffold/append.robots.txt"}, "[web-root]/modules/extra.services.yml": "assets/scaffold/sub/extra.services.yml"}'
out=$(run "$scaffold" staging branch main)
expect_not "scaffold: a file in a folder there, mapped anywhere, and a name with a space, mapped to its place, pass" "$out" '::error::'
rm -r "$scaffold/assets/scaffold/sub" "$scaffold/assets/scaffold/my site.services.yml"
scaffold_map '{"[web-root]/.htaccess": {"prepend": "assets/scaffold/prepend.htaccess", "append": "assets/scaffold/append.htaccess"}, "[web-root]/robots.txt": {"append": "assets/scaffold/append.robots.txt"}, "[web-root]/php.ini": "deploy/php/missing.ini"}'
out=$(run "$scaffold" staging branch main)
expect "scaffold: a mapped file of deploy/ that the commit lacks is refused" "$out" '^::error::composer\.json maps deploy/php/missing\.ini in extra\.drupal-scaffold\.file-mapping, and the commit lacks it'
echo 'User-agent: *' >"$scaffold/assets/scaffold/humans.txt"
out=$(run "$scaffold" staging branch main)
expect "scaffold: another unmapped file is refused" "$out" "^::error::Composer's scaffold reads assets/scaffold/humans\.txt only where composer\.json maps it, and it does not: map it in extra\.drupal-scaffold\.file-mapping, or remove it\.$"
scaffold_map '{"[web-root]/.htaccess": {"prepend": "assets/scaffold/prepend.htaccess", "append": "assets/scaffold/append.htaccess"}, "[web-root]/robots.txt": {"append": "assets/scaffold/append.robots.txt"}, "[web-root]/humans.txt": "assets/scaffold/humans.txt"}'
out=$(run "$scaffold" staging branch main)
expect_not "scaffold: another mapped file passes" "$out" '::error::'
rm "$scaffold/assets/scaffold/humans.txt" "$scaffold/assets/scaffold/append.robots.txt"
out=$(run "$scaffold" staging branch main)
expect "scaffold: a mapped file that the commit lacks is refused" "$out" '^::error::composer\.json maps assets/scaffold/append\.robots\.txt in extra\.drupal-scaffold\.file-mapping, and the commit lacks it'
echo 'Disallow: /search' >"$scaffold/assets/scaffold/append.robots.txt"
mkdir -p "$scaffold/deploy/apache"
echo 'Options -Indexes' >"$scaffold/deploy/apache/prepend.htaccess"
out=$(run "$scaffold" staging branch main)
expect "deploy files: Composer's files are refused there" "$out" '^::error::Nothing reads deploy/apache/prepend\.htaccess: the files of deploy/ are apache-decoupled/routing\.htaccess, cron/crontab, modsecurity/waf\.conf and php/php\.ini'
rm -r "$scaffold/deploy/apache"
mkdir -p "$scaffold/deploy/cron"
ln -s ../php/php.ini "$scaffold/deploy/cron/crontab"
out=$(run "$scaffold" staging branch main)
expect "deploy files: a link is refused" "$out" '^::error::deploy/cron/crontab is a link in the commit'
rm -r "$scaffold/deploy/cron"
mkdir -p "$scaffold/deploy/apache-decoupled/routing.htaccess cron"
echo '* * * * * drush cron' >"$scaffold/deploy/apache-decoupled/routing.htaccess cron/crontab"
out=$(run "$scaffold" staging branch main)
expect "deploy files: a name is matched whole" "$out" '^::error::Nothing reads deploy/apache-decoupled/routing\.htaccess cron/crontab:'
rm -rf "$scaffold/deploy"
echo 'not a folder' >"$scaffold/deploy"
scaffold_map '{}'
out=$(run "$scaffold" staging branch main)
expect "deploy files: deploy as a file is refused" "$out" '^::error::deploy is no folder in the commit'
rm "$scaffold/deploy"
rm -r "$scaffold/assets/scaffold"
echo 'not a folder' >"$scaffold/assets/scaffold"
out=$(run "$scaffold" staging branch main)
expect "scaffold files: assets/scaffold as a file is refused" "$out" '^::error::assets/scaffold is no folder in the commit'

# A "." in a path is refused: git on the server cannot read "./nextjs".
dot=$(project dot-path '
known_hosts: ["h ssh-ed25519 AAAA"]
decoupled: true
app_dir: ./nextjs
environments:
  staging:
    drupal: [ { host: h, user: d } ]
    app: [ { host: h, user: n, port: 40001, restart: x } ]
  webroot-dot:
    app_dir: nextjs
    drupal: [ { host: h, user: d, webroot: . } ]
    app: [ { host: h, user: n, port: 40001, restart: x } ]')
out=$(run "$dot" staging branch main)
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
expect "a docroot other than composer.json's web root is refused" "$out" "^::error::docroot in deploy\\.yml is webroot, but Composer's scaffold writes Drupal's web root and settings into web/ \\(extra\\.drupal-scaffold\\.locations\\.web-root in composer\\.json\\): make them the same folder\\.$"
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
    drupal: [ { host: h, user: d, links: { etc: files, etc/notes.txt: files/notes.txt } } ]')
out=$(run "$strict" typo branch main)
expect "unknown keys are refused" "$out" 'keys it does not know \(misspelled\?\): maintainance, environments.typo.drupal: paht, environments.links: maintainance'
sed -i.bak -e '/^maintainance: true$/d' -e '/^    maintainance: ~$/d' -e 's/ paht: project//' "$strict/deploy.yml"
out=$(run "$strict" typo branch main)
expect "x- keys at the top are free" "$out" '== d@h: drupal'
out=$(run "$strict" links branch main)
expect "links in each other are refused" "$out" 'etc/notes.txt and etc lie in each other'
sed -i.bak 's#links: { etc: files, etc/notes.txt: files/notes.txt }#links: { cnf/php.ini: files/notes.txt }#' "$strict/deploy.yml"
out=$(run "$strict" links branch main)
expect "a link over a file the deploy writes into cnf is refused" "$out" 'the deploy writes ~/cnf/php.ini and ~/cnf/waf.conf from deploy/php/php.ini and deploy/modsecurity/waf.conf: remove the link cnf/php.ini'
sed -i.bak 's#links: { cnf/php.ini: files/notes.txt }#links: { cnf: files }#' "$strict/deploy.yml"
out=$(run "$strict" links branch main)
expect "a link of cnf is refused" "$out" 'remove the link cnf\.'
sed -i.bak 's#links: { cnf: files }#links: { cnf/waf.conf: files/notes.txt }#' "$strict/deploy.yml"
out=$(run "$strict" links branch main)
expect "a link of cnf/waf.conf is refused" "$out" 'remove the link cnf/waf\.conf\.'
sed -i.bak 's#links: { cnf/waf.conf: files/notes.txt }#links: { etc: files, etc/notes.txt: files/notes.txt }#' "$strict/deploy.yml"
mkdir -p "$strict/theme"
sed -i.bak 's/^theme: .*$/theme: theme/' "$strict/deploy.yml"
out=$(run "$strict" typo branch main)
expect "a theme without package-lock.json is refused" "$out" 'theme/package-lock.json is not in the commit'
echo '{}' >"$strict/theme/package-lock.json"
echo '{"scripts": {"dev": "x"}}' >"$strict/theme/package.json"
out=$(run "$strict" typo branch main)
expect "a theme without its script is refused" "$out" 'theme/package.json has no script "build"'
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
  staging:
    drupal: [ { host: h, user: d } ]")
out=$(run "$folded" staging branch main)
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
  staging:
    drupal: [ { host: h, user: d, path: project } ]')
mkdir -p "$cron/deploy/cron"
printf '%s\n' '# Comments and empty lines stay out.' '' \
  '*/5  *	* * *  drush cron' '@hourly drush php:eval '\''echo "it\x27s 100\%";'\''' \
  '0,30 2-4/2 1-31 JAN mon bin/nightly --flag' >"$cron/deploy/cron/crontab"
out=$(run "$cron" staging branch main)
expect "cron: jobs counted" "$out" '^Cron jobs from deploy/cron/crontab: 3\.$'
expect "cron: fields joined by one space, a tab before the command" "$out" \
  "^export DEPLOY_CRON=\\$'\\*/5 \\* \\* \\* \\*\\\\tdrush cron\\\\n@hourly\\\\tdrush php:eval"
expect "cron: @hourly and the quotes of a command" "$out" "\\\\n@hourly\\\\tdrush php:eval \\\\'echo \"it"
expect "cron: lists, ranges, steps and names" "$out" '0,30 2-4/2 1-31 JAN mon\\tbin/nightly --flag'
expect_not "cron: no comment sent" "$out" 'Comments and empty lines'
: >"$cron/deploy/cron/crontab"
out=$(run "$cron" staging branch main)
expect "cron: an empty deploy/cron/crontab sends no jobs" "$out" "^export DEPLOY_CRON=''$"
expect_not "cron: no count without jobs" "$out" 'Cron jobs from'
rm "$cron/deploy/cron/crontab"
out=$(run "$cron" staging branch main)
expect "cron: no deploy/cron/crontab sends no jobs" "$out" "^export DEPLOY_CRON=''$"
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
  printf '%s\n' "${refused%%|*}" >"$cron/deploy/cron/crontab"
  out=$(run "$cron" staging branch main)
  expect "cron: refuses ${refused%%|*}" "$out" "deploy/cron/crontab, ${refused#*|}"
done
printf '* * * * * echo %0600d\n' 0 >"$cron/deploy/cron/crontab"
out=$(run "$cron" staging branch main)
expect "cron: refuses a long command" "$out" 'line 1: the command is longer than 500 characters'
# 150 quotes in 300 characters: 750 once quoted.
printf "* * * * * echo %0150d%s\n" 0 "$(printf "'%.0s" $(seq 150))" >"$cron/deploy/cron/crontab"
out=$(run "$cron" staging branch main)
expect "cron: counts a quote four times" "$out" "line 1: the command is longer than 500 characters \\(a ' counts four\\)"
printf '%s\n' '* * * * * echo 100\%' >"$cron/deploy/cron/crontab"
out=$(run "$cron" staging branch main)
expect "cron: an escaped % passes" "$out" '^Cron jobs from deploy/cron/crontab: 1\.$'

# Ruby (YAML 1.1) would read 010 as 8, yq (YAML 1.2) as 10.
if ! command -v yq >/dev/null 2>&1; then
  octal=$(project octal '
known_hosts: ["h ssh-ed25519 AAAA"]
dumps_keep: 010
environments:
  staging:
    drupal: [ { host: h, user: d } ]')
  out=$(run "$octal" staging branch main)
  expect "Ruby: a number that YAML 1.2 reads otherwise is refused" "$out" 'write numbers as plain decimals'
  sed -i.bak 's/^dumps_keep: 010$/dumps_keep: !!int 010/' "$octal/deploy.yml"
  out=$(run "$octal" staging branch main)
  expect "Ruby: a tagged number is refused" "$out" 'use no tags such as !!int'
fi

# The checks before and after a deploy, the time limits and the rollback.
out=$(run "$plain" staging branch main)
expect "every website is checked before the first deploys" "$out" '^Would check two-staging@h \(drupal\) before any website changes\.$'
expect_not "the checks come first" "$(sed -n '/^== one-staging@h: drupal$/,$p' <<<"$out")" 'before any website changes'
expect "staging: older code warns" "$out" '^export DEPLOY_OLDER_CODE=warn$'
expect "changed config warns by default" "$out" '^export DEPLOY_CONFIG_CHANGES=warn$'
expect "the status report warns by default" "$out" '^export DEPLOY_STATUS_REPORT=warn$'
expect "staging: no development modules named" "$out" "^export DEPLOY_DEV_MODULES=''$"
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
  staging:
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
out=$(run "$settings" staging branch main)
expect "config_changes: stop" "$out" '^export DEPLOY_CONFIG_CHANGES=stop$'
expect "older_code set on staging" "$out" '^export DEPLOY_OLDER_CODE=stop$'
expect "status_report: ignore" "$out" '^export DEPLOY_STATUS_REPORT=ignore$'
expect "dev_modules listed" "$out" '^export DEPLOY_DEV_MODULES=devel\\ kint$'
expect "a time limit changed, the others kept" "$out" 'drush_deploy=90\\ drush=10'
expect "the url first" "$out" '^Would check https://s\.example/\.$'
expect "a path below the url" "$out" '^Would check https://s\.example/user/login\.$'
expect "a path with status and text" "$out" '^Would check https://s\.example/jsonapi for 200, containing "jsonapi"\.$'
expect "{commit} and {short} in the text" "$out" '^Would check https://s\.example/health, containing "commit 0123456789abcdef0123456789abcdef01234567 0123456"\.$'

for refused in \
  'older_code: maybe|older_code of staging in deploy.yml must be stop or warn, not "maybe"' \
  'config_changes: always|config_changes of staging in deploy.yml must be stop, warn or ignore' \
  'status_report: true|status_report in deploy.yml must be stop, warn or ignore' \
  'timeouts: { composer: 0 }|timeouts in deploy.yml must be a map of kinds of steps to minutes' \
  'timeouts: { npm: 5 }|timeouts in deploy.yml knows no step "npm"' \
  'dev_modules: [Devel]|dev_modules in deploy.yml: "Devel" is no module' \
  'dev_modules: devel|dev_modules in deploy.yml must be a list of module names'; do
  bad=$(project "bad-${refused%%:*}" "
known_hosts: [\"h ssh-ed25519 AAAA\"]
${refused%%|*}
environments:
  staging:
    drupal: [ { host: h, user: s } ]")
  out=$(run "$bad" staging branch main)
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
  staging:
    drupal:
      - { host: h, user: s, url: \"https://s.example\", ${refused%%|*} }")
  out=$(run "$bad" staging branch main)
  expect "refuses ${refused%%|*}" "$out" "${refused#*|}"
done
bad=$(project checks-without-url '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  staging:
    drupal: [ { host: h, user: s, checks: [/user/login] } ]')
out=$(run "$bad" staging branch main)
expect "checks need the url" "$out" 'checks of s@h in deploy.yml need the website.s url'

no_lock=$(project no-lock '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  staging:
    drupal: [ { host: h, user: s } ]')
rm "$no_lock/composer.lock"
out=$(run "$no_lock" staging branch main)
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
    DEPLOY_DRY_RUN=1 DEPLOY_ENVIRONMENT=staging GITHUB_REPOSITORY=example/site \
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
# All of the input, as ssh reads it: the scripts are larger than a pipe holds.
if grep -q '^export DEPLOY_PHASE=check$' <<<"$(cat)"; then
  printf '::group::Checks before any change\n::warning::Configuration was changed on ~/web since the last deploy; drush deploy overwrites it: system.site.\r\n'
else
  printf '::group::Checks after the deploy\n::warning::3 errors were logged on ~/web during the deploy.\n::warning::Development modules are on in staging (~/web): devel.\n::warning::A fourth.\n'
fi
SSH
warned=$(project warned '
known_hosts: ["h ssh-ed25519 AAAA"]
environments:
  staging:
    drupal: [ { host: h, user: d } ]')
: >"$work/state-warnings"
out=$( (cd "$warned" && PATH="$work/bin:$PATH" GITHUB_ACTIONS=true DEPLOY_STATE="$work/state-warnings" \
  DEPLOY_ENVIRONMENT=staging GITHUB_REPOSITORY=example/site GITHUB_SHA=0123456789abcdef0123456789abcdef01234567 \
  GITHUB_REF_TYPE=branch GITHUB_REF_NAME=main bash "$package_dir/bin/deploy" 2>&1) || true)
expect "the checks run first" "$out" '^== d@h: drupal, checks$'
expect "then the deploy" "$out" '^Deployed main \(0123456\) to staging\.$'
out=$(notify production success "" "$work/state-warnings")
expect "notify: how many warnings" "$out" 'Warnings \(4\):'
expect "notify: the first warning, without the carriage return" "$out" '^• Configuration was changed on ~/web since the last deploy; drush deploy overwrites it: system\.site\.$'
expect "notify: three warnings shown" "$out" '^• Development modules are on in staging \(~/web\): devel\.$'
expect_not "notify: not the fourth" "$out" '^• A fourth\.$'
expect "notify: the rest counted" "$out" '^… and 1 more in the run log\.$'

echo "$passed passed, $failed failed."
[ "$failed" = 0 ]
