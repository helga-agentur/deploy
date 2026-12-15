# helga-agentur/drupal-deploy

Releases a Drupal project to its websites over SSH, and reports the result to
Slack. A decoupled project with turbo-next gets its app (Next.js) released
to its own website too. One GitHub Action replaces the release scripts and
workflows that each project carried.

## What a release does

The action runs on GitHub Actions in the project's checkout. It reads the
project's `deploy.yml` and checks every setting, the tag rule and the files
the release needs from the project (the app folder, the routing file, the
theme folder, the targets of links, the cron jobs, a host key for every
server) before it connects anywhere. Then it sends the release scripts in `server/` over SSH
to each website of the environment and checks the addresses. Its last step
posts to Slack, also after a failed step or a cancel.

On each Drupal website, in the checkout in the website's home:

1. Fetches the exact commit. Stops, changing nothing, if the checkout has
   local changes, if files that git does not track are where the commit
   puts its own (also ignored ones, such as a `settings.php` that the former
   release scripts wrote and that the commit now adds, or a link where the
   commit needs a folder), if Drush cannot reach the database of a site
   that a release has seen installed, if the project has cron jobs and
   the crontab cannot take them, or, decoupled, if the web root leads
   into the checkout, is no folder or has a `.htaccess` that no release
   wrote. A new checkout takes every commit
   until a release sees Drupal installed. Three cases go on, and the
   database check, maintenance mode and the dump follow
   `composer install`: the commit adds a site's `settings.php`; the code on
   the server does not start while the database answers; Drush itself does
   not run (a new PHP version, a broken `vendor/`). The commit may hold the
   fix; if Drupal still does not start then, the release stops there.
2. Maintenance mode on (production by default), then a database dump
   (`drush sql:dump --gzip`) into `~/db-dumps`, readable by the website's
   user only.
3. Lifts Drupal's write protection of the site folders (`web/sites/*` with
   a `settings.php`) and their `settings.php`, `settings.local.php` and
   `services.yml`, checks out the commit (and that it left no file behind),
   `composer install --no-dev --optimize-autoloader`.
4. `drush deploy`; for a decoupled project `drush turbo-core:setup`; where
   Locale is on, `drush locale:check` and `drush locale:update` (a failure
   there is a warning: localize.drupal.org being down must not keep the site
   offline).
5. Decoupled: writes the web root's `.htaccess` from `conf/routing.htaccess`
   with the app's port, and links `cms` to the checkout's `web/`.
6. The links of `deploy.yml`, the theme build, the project's commands.
7. Write protection again (also when a step fails; not after the stops of
   a first release before Drupal is installed, which leave the site folder
   writable for the settings and the installer until the next release),
   maintenance mode off
   (also when a failed release left it on), `drush cache:rebuild`, the
   jobs of `conf/crontab` in the website's crontab (see
   [Cron jobs](#cron-jobs)), old dumps removed.

The release changes no tracked file: what differs per environment comes
from the environment (settings that read environment variables, Config
Split), and files such as `robots.txt` come from the Composer scaffold. A
tracked file that changes on the server (a committed build, a file edited
by hand) stops the next release. The checkout leaves files that git does
not track where they are, such as `settings.local.php`, keys or the files
visitors upload into an ignored folder (turbo-next's `keys/` and
`private/`); Composer still renews its own (`vendor/`, contributed
modules, scaffold files).

A release that stopped after it began to change the checkout is taken up by
the next one, which forces its checkout (files that git does not track
still stop it) and removes no dump: the dump from before the failed release
stays. When the code of such a release could not reach the database, the
dump and maintenance mode come right after `composer install`.

On each app website, after all Drupal websites:

1. Fetches the commit into `~/app/repository.git`, unpacks `nextjs/` into a
   new folder in `~/app/releases/` and links the files of `~/app/shared/`
   (such as `.env`) into it.
2. `npm ci` and `npm run build` there, while the running release keeps
   serving. Every release builds anew: the build takes in `.env` as it is.
3. Writes the start file (one that does not start this `path`'s releases,
   such as the hoster's sample or one for a former `path`, is kept as
   `~/app.js.before-deploy`), switches `~/app/current` to the new release,
   restarts the app and waits until it answers on its port from a socket
   that did not listen before the restart (a process that still runs the
   former release does not count). If the restart or the check fails, or the release stops after
   the switch, `current` goes back to the former release (on the port of
   `deploy.yml`, as the routing already uses it) and a kept start file
   comes back; what ran before is restarted. Keeps the newest three
   releases that ran and removes builds that failed, were rolled back or did
   not finish.

A failed step stops the release: later websites are not touched, a site in
maintenance mode stays in it, and Slack names the website, the step and the
error (or the last line composer, drush or npm printed). A lock keeps two
releases off one website.

## Set up a project

1. Copy [examples/release.yml](examples/release.yml) to
   `.github/workflows/release.yml`. It releases stage on a push to `main`,
   integration on a published pre-release, and production when started by
   hand on a stable tag `vX.Y.Z`. A tag can be moved by whoever may push to
   this repository: pin a commit
   (`helga-agentur/drupal-deploy@<sha> # v0.2.0`) for a fixed version.
2. Write `deploy.yml` in the project's root: start from
   [examples/deploy.yml](examples/deploy.yml) or, for turbo-next,
   [examples/deploy-decoupled.yml](examples/deploy-decoupled.yml). Remove
   from the workflow what the project has no environment for.
3. Secrets and variables of the repository (on GitHub Free, private
   repositories get no organization secrets):

   | Name | Kind | Content |
   |---|---|---|
   | `PRIVATE_KEY_GHA` | secret | Private SSH key of this project; its public key is in `~/.ssh/authorized_keys` of the project's websites |
   | `SLACK_BOT_TOKEN` | secret | Token of a Slack bot with the scope `chat:write`, invited to the channel |
   | `DEPLOY_APP_CLIENT_ID` | variable | Client ID of the GitHub App that reads the private packages |
   | `DEPLOY_APP_PRIVATE_KEY` | secret | Private key of that App |

4. On each website: the public SSH key in `~/.ssh/authorized_keys`, and the
   environment values the project reads, where both the web server's PHP
   and the login shell that a release runs Drush in see them (for example
   in the hoster's control panel). On a Drupal website, a `settings.local.php` with the database and
   the hash salt, if the project's `settings.php` reads them from there,
   readable by the website's user only (`chmod 600`, where PHP runs as that
   user, as on OpsOne; else `640` with the web server's group). A
   project that is not decoupled needs the website's web root to serve the
   checkout's `web/`: set it at the hoster, or link it from `deploy.yml`
   (`links: { www: web }` makes `~/www` a link to it; a folder there is
   kept as `~/www.before-deploy`). On
   an app website, files such as `.env` in `~/app/shared/`, readable by the
   website's user only (`chmod 600`).
5. Install Drupal once. The first release clones and runs Composer, then
   stops with "Drupal is not installed" (only when the database has no
   tables: one with tables, such as a former site, or with a site that does
   not start is named as such, as `site:install` would drop every table in
   it). Install from the exported config in
   the checkout (for example `drush site:install --existing-config`, plus what
   the project's README adds), then start the release again. With several
   Drupal websites in an environment, the stop comes for each in turn:
   install each one and start the release again. Until Drupal is
   installed, anyone who reaches the site can run its installer: keep the
   website without its domain or behind a password at the hoster until
   then, and install right after the first release.

## Access

Whoever has write access to a project can change its workflow in a branch
and read its secrets. The tag rule protects nothing against them. So:

- One SSH key per project (better: per environment), never used for two
  projects: the key opens every website it is in.
- The servers fetch the project with the job's own token (`github.token`):
  this repository only, what the workflow's `permissions` allow (keep
  `contents: read`), ended with the job. Composer gets it too when the
  release has no package token and the server has no GitHub token of its
  own for Composer (in `COMPOSER_AUTH`, an `auth.json` in the checkout or
  Composer's global `auth.json`).
- The GitHub App only reads the private Composer packages: permission
  "Contents: read", installed on the shared packages only, never on client
  projects. Its key is in every project that uses it, so anyone with write
  access to one of them can read every repository the App is installed on.
  List the packages a project needs in `github-app-repositories`. Its
  token goes to the Drupal websites only and wins over a GitHub token the
  server has for Composer.
- The Slack bot token lets them post as the bot.
- Never start a release on `pull_request` or `pull_request_target`, where
  code of a fork would get the SSH key.

The tokens are valid for one hour (the App's) or the job, and travel to the
servers through SSH's input. There only git and Composer get a token, as
environment of that command, never in a file or a remote URL. Composer's
scripts and plugins get Composer's token too; npm, the theme build, the
commands of `deploy.yml` and the app get none, and the release forgets
both tokens after Composer (the app website after its fetch), before any
of them runs.
When Composer cannot read a repository at all, its last try puts the token
into a git URL, which other users of the server can see in the process list
for a moment. Code that runs as the website's user (npm packages, the site
itself) can change that user's shell profile and so read a later release's
tokens: keep the App's packages to what the project needs.

## deploy.yml

Settings at the top apply to every environment; the same key inside an
environment overrides them, also with an empty value (`theme: ~`), except
`decoupled`, `slack` and `known_hosts`, which are read at the top only.
Write booleans as `true` and `false` and numbers as plain decimals (`10`,
not `010`) without tags such as `!!int`, quote a command that contains ": ",
and put a merge key first in its map, merging anchors only (`<<: *anchor`
or `<<: [*a, *b]`, not a map written in place). Name environments with
letters, digits, `.`, `_` and `-`. A key that the table
does not name is refused, except at the top a key that starts with `x-`
(a place for anchors: `x-site: &site { host: … }`).

| Key | Default | Meaning |
|---|---|---|
| `decoupled` | `auto` | `auto`: decoupled when `<app_dir>/package.json` exists and the project is `helga-agentur/turbo-next` itself (name in `composer.json`) or requires it (`composer.lock`); app websites listed while this does not hold are refused. Or `true`, `false` (leaves the app websites out). A decoupled project needs `conf/routing.htaccess` with a proxy to `127.0.0.1:3000`. |
| `slack.channel` | none | Slack channel ID. Without it nothing is posted. The bot has to be a member of the channel. |
| `slack.notify` | `[integration, production]` | Environments that report to Slack. |
| `known_hosts` | required | Host keys of the servers, lines as `ssh-keyscan -t ed25519 <host>` prints them (a list, or a block of lines). Check them against a known source. |
| `maintenance` | `true` on production | Maintenance mode during the release. |
| `dumps_keep` | `2` on production, else `1` | Database dumps kept per checkout in `~/db-dumps`. A release that takes up an unfinished one removes none. |
| `composer_dev` | `false` | `true` installs `require-dev` on the servers too. |
| `theme` | none | Theme folder: `npm ci`, then `npm run <theme_script>`, with the `.nvmrc` there if any. Its `package.json` with that script and `package-lock.json` have to be in the commit. |
| `theme_script` | `live` | npm script of the theme build. |
| `commands` | none | Commands run in the checkout at the end, one per line or a list, with `vendor/bin` and nvm's Node.js in `PATH`. |
| `tags` | `stable` for production, `release` for integration, else `any` | The tag rule: `stable` takes only `vX.Y.Z`, `release` also `vX.Y.Z-suffix`, `any` every commit. |
| `docroot` | `web` | Drupal's folder in the checkout. |
| `app_dir` | `nextjs` | The app's folder in the repository, with `package.json` (a `build` script) and `package-lock.json`. |
| `releases_keep` | `3` | Finished app releases kept. |
| `environments.<name>.drupal` | required | The Drupal websites, each with `host`, `user`, `path` (checkout in the home, default `web`), `url` (checked at the end: it has to answer below 400, or 401 behind a password), `webroot` (decoupled: default `www`, outside the checkout), `links` (link in the home: file in the checkout; no link in the checkout, the web root or another link). |
| `environments.<name>.app` | decoupled: required | The app websites, each with `host`, `user`, `port` (1 to 65535), `restart` (command that stops the running app and starts it anew; a reload that keeps the port open, such as `pm2 reload` in cluster mode, never passes the check), `entry` (start file in the home that the daemon runs, default `app.js`, outside `path`), `path` (default `app`), `url`. The Drupal websites' routing uses the first app website's port: it changes with the Drupal release, before the app's, so a new port leaves the site without its app until the app's release is through (release such a change while you watch, and again if the app's release fails). |

Paths (`path`, `webroot`, `entry`, `docroot`, `app_dir`, `theme`, `links`)
are plain and relative: names of letters, digits, `.`, `_` and `-`, joined
by `/`; no leading or trailing `/`, no `.` or `..` as a name. The environments `stage`,
`integration` and `production` are the ones the example workflow knows.

## Cron jobs

A project that has `conf/crontab` gets its jobs into the crontab of each
Drupal website, written anew by every release:

```
# Drupal's cron.
*/5 * * * * drush cron
# A queue of its own, every minute.
* * * * * drush queue:run example_queue --time-limit=30
```

Each line holds five time fields (or `@hourly`, `@daily`, …) and a command,
as in a crontab; comments and empty lines are left out. A time field takes
numbers in its range with `-`, `/` and commas, or a name such as `jan` or
`mon` alone. A job runs in the checkout, in a login shell (environment
values set for it reach Drush, as in a release), with `vendor/bin` in
`PATH`. A job that starts while a release changes the checkout does
nothing, also after a release that failed, until one finishes. Its output
comes out only when it fails, with its exit code, so that cron's mail or
the hoster's log carries failures alone. Refused: a line that sets a
variable (it would apply to the lines after it, also to lines that are
not the project's), a `%` that cron would turn into a new line (write
`\%`), and a command longer than 500 characters, each `'` counted four
times (put it into a script of the project).

The release checks before the checkout that it can write the crontab, and
writes it once the site is out of maintenance mode. Should `crontab`
refuse it then, the release fails with the site online, and the jobs do
nothing until a release finishes.

The jobs stand between two marks that name the checkout, `# BEGIN
helga-agentur/drupal-deploy: ~/<path>, …` and `# END
helga-agentur/drupal-deploy: ~/<path>`; every other line of the crontab
stays, such as the hoster's own lines. Marks with the repository's former
name, `helga-agentur/deploy`, are replaced by the next release. When the
project removes its jobs, the next release removes the marked lines. A job
that the crontab has outside the marks (Drupal's cron set up by hand or by
the hoster) runs in addition: remove it.

## OpsOne Managed Server

What a turbo-next project needs there, measured on 2026-12-14:

- Two websites per environment: one of type PHP or Drupal with the domain
  (`webroot: www` is its web root), one of type Node.js.
- The Node.js website's daemon runs `~/app.js`: `entry: app.js`. The port
  is the website's `WEBSITE_PORT`. Restart:
  `sudo /usr/bin/monit monitor nodejs-<website> >/dev/null 2>&1; sudo /usr/sbin/service nodejs-<website> restart`
  (what OpsOne's `nodejs-restart` alias runs).
- PHP reads a linked `~/cnf/php.ini` (`links: { cnf/php.ini: conf/php.ini }`)
  only after a reload: add
  `sudo /usr/sbin/service php85-$(id -un) reload` to `commands` (the number
  is the website's PHP version). The command line's PHP, which runs
  Composer and Drush, reads the file too, through `PHP_INI_SCAN_DIR`.
- The PHP extension `sodium` is installed but not loaded, and turbo-next
  needs it (`lcobucci/jwt`). DDEV's PHP has it built in, so the line cannot
  go into a `conf/php.ini` that DDEV loads as well. Instead of the link,
  write the file in `commands`, before the reload:
  `(cat conf/php.ini && echo 'extension = sodium.so') > ~/cnf/php.ini.new && mv -f ~/cnf/php.ini.new ~/cnf/php.ini`
  (it replaces OpsOne's template there, which holds comments only).
  Written there, a changed `conf/php.ini` reaches Composer and
  `drush deploy` one release later than a link would. Before the first
  release, add the line by hand, as `composer install` checks it before
  the commands run:
  `(cat ~/cnf/php.ini; echo 'extension = sodium.so') > ~/cnf/php.ini.new && mv -f ~/cnf/php.ini.new ~/cnf/php.ini`
  (safe also where `~/cnf/php.ini` is still a link into the checkout).
- Cron: the crontab starts with a `SHELL=` line, a wrapper that sends the
  jobs' output to syslog (`grep 'CRON \[<website>\]' /var/log/syslog`);
  it stays. The wrapper evaluates each job once more: runs of spaces
  inside quotes become one, and a word with `*` may turn into file names,
  so keep a job's command simple or put it into a script. A website of an
  application type such as Drupal comes with cron jobs of its own,
  according to OpsOne's documentation: remove the one for Drupal's cron
  with `crontab -e`, or it runs twice.
- A website of type PHP has no Node.js: a theme build there needs `"nvm": true`
  in the website's Custom JSON.
- The firewall needs the rule of turbo-next's
  `examples/modsecurity-jsonapi.conf` (`proxy/modsecurity-jsonapi.conf` in
  turbo-next before its framework release) in `~/cnf/waf.conf` of the
  Drupal website.

## Run it from a machine

For a first try: from the project's root, with the commit to release
checked out (and pushed: the servers fetch it from GitHub) and SSH access to
the websites,

```bash
DEPLOY_ENVIRONMENT=stage bash /path/to/deploy/bin/deploy
```

`DEPLOY_DRY_RUN=1` runs every check and shows what would be sent to each
website, and connects nowhere. Without `DEPLOY_GITHUB_TOKEN`, the servers
fetch the project with their deploy keys (one per website user, and
`github.com` in each user's `~/.ssh/known_hosts`); `DEPLOY_COMPOSER_TOKEN`
gives Composer a token. Give both only a fine-grained token that reads the
repositories needed and expires soon, never the token of your own account:
the servers' Composer scripts and plugins get it. With
`DEPLOY_SLACK_TOKEN`, the result goes to Slack.

## Moving a project to it

Remove the old release scripts (`release*.sh`, `drupal_release.sh`,
`remove_webconfig.sh`, `rollback_*.sh` once nothing needs them) and the
release workflows (`release-*.yml`, `deploy-ssh.yml`, `slack-notify.yml`,
`version-check.yml`). What they did that this action does not:

- `.htaccess` additions: into the Composer scaffold (`addOns/` with
  `append`/`prepend`), where they survive every `composer install`. A
  redirect for production only (such as one to `www`) cannot go there, since
  the scaffold is the same for every environment: write it with a condition
  on the host name, or set it at the hoster.
- `web.config` removal: the scaffold maps `web.config` to `false`.
- A `robots.txt` closed outside production, or one of the project's own:
  `robots.txt` comes from the scaffold, the same for every environment.
  Keep crawlers off other environments with a password or a header at the
  hoster.
- `settings.php` written on the server: track it, with what differs per
  environment read from environment variables (and Config Split for
  config), and secrets such as the database in a `settings.local.php` that
  stays on the server. Right before the first release that adds the
  tracked `settings.php`, move the server's own one away (its database and
  hash salt into `settings.local.php`): the release stops while it is in
  the way, and the site is offline from the move until that release ran.
- Decoupled: a `.htaccess` in the web root (file or link, such as one to
  `proxy/.htaccess`) and a `cms` there that is not a link stop the first
  release. Move them away right before it: the site outside `/cms` is down
  from the move until that release ran.
- Git submodules, a committed `composer.phar`, `mysqldump` with `.cnf`
  files: not used.
- Restoring a database: by hand from `~/db-dumps`. Going back to older code
  is a release of the older tag.

Check that the site runs without `require-dev` first, or set
`composer_dev: true`.

## Development

`bash test/dry-run.sh` checks config reading, the decoupled detection, the
tag rule and the values for the servers without connecting anywhere.
`bash test/crontab.sh` checks the cron jobs step with a stand-in `crontab`,
and runs the written jobs as cron does.

## License

MIT, see [LICENSE](LICENSE).
