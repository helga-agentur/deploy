# helga-agentur/drupal-deploy

Deploys a Drupal project to its websites over SSH, and reports the result to
Slack. A decoupled project with turbo-next gets its app (Next.js) deployed
to its own website too. One GitHub Action replaces the deploy scripts and
workflows that each project carried.

## What a deploy does

The action runs on GitHub Actions in the project's checkout. It reads the
project's `deploy.yml` and checks every setting, the tag rule and the files
the deploy needs from the project (the app folder, the routing file, the
theme folder, the targets of links, the cron jobs, a host key for every
server, a `composer.lock` that `composer validate` finds up to date with
`composer.json` where the runner has Composer, as GitHub's Ubuntu runners
do) before it connects anywhere. Then it sends the deploy scripts in
`server/` over SSH to each website of the environment, twice: first every
website fetches the commit and runs the checks below that change nothing,
and only when all of them pass does the first website change. Then it
checks the addresses and the paths of `checks`. Its last step posts to
Slack, also after a failed step or a cancel.

Before any website changes, each Drupal website says what runs there (see
[What the servers keep](#what-the-servers-keep)) and stops the deploy if:

- the commit does not contain the one the website runs (it is older, or
  on a branch beside it): its code would meet a database that newer update
  hooks may have changed (`older_code`; a [rollback](#rollback) goes on);
- its PHP or a PHP extension does not meet what `composer.lock` requires
  (`composer check-platform-reqs`);
- nvm cannot switch to the Node.js version of the theme's `.nvmrc` (or of
  the project's, when there are `commands`);
- configuration was changed on the site since the last deploy, which
  `drush deploy` would overwrite (`config_changes: stop`; by default a
  warning), compared with what still differed after the last deploy, so
  that Drupal's own changes (such as translations) do not count;
- a rollback with `restore-dump` finds no complete dump to import.

On each Drupal website, in the checkout in the website's home:

1. Fetches the exact commit. Stops, changing nothing, if the checkout has
   local changes, if files that git does not track are where the commit
   puts its own (also ignored ones, such as a `settings.php` that the former
   deploy scripts wrote and that the commit now adds, or a link where the
   commit needs a folder), if Drush cannot reach the database of a site
   that a deploy has seen installed, if the project has cron jobs and
   the crontab cannot take them, or, decoupled, if the web root leads
   into the checkout, is no folder or has a `.htaccess` that no deploy
   wrote. A new checkout takes every commit
   until a deploy sees Drupal installed. Three cases go on, and the
   database check, maintenance mode and the dump follow
   `composer install`: the commit adds a site's `settings.php`; the code on
   the server does not start while the database answers; Drush itself does
   not run (a new PHP version, a broken `vendor/`). The commit may hold the
   fix; if Drupal still does not start then, the deploy stops there.
2. Maintenance mode on (production by default), then a database dump
   (`drush sql:dump --gzip`) into `~/db-dumps`, readable by the website's
   user only. The dump counts only when gzip reads it to its end, it is not
   near empty, and a dump of mysqldump, MariaDB or pg_dump ends with their
   last line; otherwise the deploy stops before the checkout, and
   maintenance mode goes off again (unless it was on before).
3. Lifts Drupal's write protection of the site folders (`web/sites/*` with
   a `settings.php`) and their `settings.php`, `settings.local.php` and
   `services.yml`, checks out the commit (and that it left no file behind),
   `composer install --no-dev --optimize-autoloader`. A rollback with
   `restore-dump` imports its dump here.
4. `drush deploy` (a warning names configuration that still differs from
   the export after it); for a decoupled project `drush turbo-core:setup`; where
   Locale is on, `drush locale:check` and `drush locale:update` (a failure
   there is a warning: localize.drupal.org being down must not keep the site
   offline).
5. Decoupled: writes the web root's `.htaccess` from `deploy/routing.htaccess`
   with the app's port, and links `cms` to the checkout's `web/`. Its first
   lines mark it as the deploy's, for this version and, in a rollback to
   one of their tags, for v0.3.0 to v0.5.0.
6. The links of `deploy.yml`, the theme build, the project's commands.
7. Write protection again (also when a step fails; not after the stops of
   a first deploy before Drupal is installed, which leave the site folder
   writable for the settings and the installer until the next deploy),
   maintenance mode off
   (also when a failed deploy left it on), `drush cache:rebuild`, the
   jobs of `deploy/crontab` in the website's crontab (see
   [Cron jobs](#cron-jobs)), old dumps removed.
8. Checks what the deploy left: errors (also critical ones and alerts)
   that Drupal logged since it began (dblog), errors of the status report that it did not have before
   (`status_report`: a warning by default, or a failed deploy), and
   development modules that are on (`dev_modules`). Each is a warning, as
   the site runs the new code by then; `status_report: stop` fails the
   deploy instead.

The deploy changes no tracked file: what differs per environment comes
from the environment (settings that read environment variables, Config
Split), and files such as `robots.txt` come from the Composer scaffold. A
tracked file that changes on the server (a committed build, a file edited
by hand) stops the next deploy. The checkout leaves files that git does
not track where they are, such as `settings.local.php`, keys or the files
visitors upload into an ignored folder (turbo-next's `keys/` and
`private/`); Composer still renews its own (`vendor/`, contributed
modules, scaffold files).

A deploy that stopped after it began to change the checkout is taken up by
the next one, which forces its checkout (files that git does not track
still stop it) and removes no dump: the dump from before the failed deploy
stays. When the code of such a deploy could not reach the database, the
dump and maintenance mode come right after `composer install`.

On each app website, after all Drupal websites (its checks, the order of
the code and the Node.js version of the app's `.nvmrc`, run with the
others before any change):

1. Fetches the commit into `~/app/repository.git`, unpacks `nextjs/` into a
   new folder in `~/app/releases/` and links the files of `~/app/shared/`
   (such as `.env`) into it.
2. `npm ci` and `npm run build` there, while the running release keeps
   serving. Every deploy builds anew: the build takes in `.env` as it is.
3. Writes the start file (one that does not start this `path`'s releases,
   such as the hoster's sample or one for a former `path`, is kept as
   `~/app.js.before-deploy`), switches `~/app/current` to the new release,
   restarts the app and waits until it answers on its port from a socket
   that did not listen before the restart (a process that still runs the
   former release does not count). If the restart or the check fails, or the deploy stops after
   the switch, `current` goes back to the former release (on the port of
   `deploy.yml`, as the routing already uses it) and a kept start file
   comes back; what ran before is restarted. Keeps the newest three
   releases that ran and removes builds that failed, were rolled back or did
   not finish.

A [rollback](#rollback) to a commit whose release is still kept and ran
before switches to that release and restarts it, without a fetch or a
build.

A failed step stops the deploy: later websites are not touched, a site in
maintenance mode stays in it, and Slack names the website, the step and the
error (or the last line composer, drush or npm printed). A step that runs
longer than its limit (`timeouts`) is stopped and fails the deploy. The
Slack message lists the first three warnings, too. A lock keeps two
deploys off one website.

## Set up a project

1. Copy [examples/release.yml](examples/release.yml) to
   `.github/workflows/release.yml`. It deploys stage on a push to `main`,
   integration on a published pre-release, and production when started by
   hand on a stable tag `vX.Y.Z`; started by hand, it also takes a
   [rollback](#rollback). A tag can be moved by whoever may push to
   this repository: pin a commit
   (`helga-agentur/drupal-deploy@<sha> # v0.6.0`) for a fixed version.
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
   and the login shell that a deploy runs Drush in see them (for example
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
5. Install Drupal once. The first deploy clones and runs Composer, then
   stops with "Drupal is not installed" (only when the database has no
   tables: one with tables, such as a former site, or with a site that does
   not start is named as such, as `site:install` would drop every table in
   it). Install from the exported config in
   the checkout (for example `drush site:install --existing-config`, plus what
   the project's README adds), then start the deploy again. With several
   Drupal websites in an environment, the stop comes for each in turn:
   install each one and start the deploy again. Until Drupal is
   installed, anyone who reaches the site can run its installer: keep the
   website without its domain or behind a password at the hoster until
   then, and install right after the first deploy.

## Access

Whoever has write access to a project can change its workflow in a branch
and read its secrets. The tag rule protects nothing against them. So:

- One SSH key per project (better: per environment), never used for two
  projects: the key opens every website it is in.
- The servers fetch the project with the job's own token (`github.token`):
  this repository only, what the workflow's `permissions` allow (keep
  `contents: read`), ended with the job. Composer gets it too when the
  deploy has no package token and the server has no GitHub token of its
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
- Never start a deploy on `pull_request` or `pull_request_target`, where
  code of a fork would get the SSH key.

The tokens are valid for one hour (the App's) or the job, and travel to the
servers through SSH's input. There only git and Composer get a token, as
environment of that command, never in a file or a remote URL. Composer's
scripts and plugins get Composer's token too; npm, the theme build, the
commands of `deploy.yml` and the app get none, and the deploy forgets
both tokens after Composer (the app website after its fetch), before any
of them runs.
When Composer cannot read a repository at all, its last try puts the token
into a git URL, which other users of the server can see in the process list
for a moment. Code that runs as the website's user (npm packages, the site
itself) can change that user's shell profile and so read a later deploy's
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
| `decoupled` | `auto` | `auto`: decoupled when `<app_dir>/package.json` exists and the project is `helga-agentur/turbo-next` itself (name in `composer.json`) or requires it (`composer.lock`); app websites listed while this does not hold are refused. Or `true`, `false` (leaves the app websites out). A decoupled project needs `deploy/routing.htaccess` with a proxy to `127.0.0.1:3000`. |
| `slack.channel` | none | Slack channel ID. Without it nothing is posted. The bot has to be a member of the channel. |
| `slack.notify` | `[integration, production]` | Environments that report to Slack. |
| `known_hosts` | required | Host keys of the servers, lines as `ssh-keyscan -t ed25519 <host>` prints them (a list, or a block of lines). Check them against a known source. |
| `maintenance` | `true` on production | Maintenance mode during the deploy. |
| `dumps_keep` | `2` on production, else `1` | Database dumps kept per checkout in `~/db-dumps`. A deploy that takes up an unfinished one removes none, nor does a rollback. |
| `composer_dev` | `false` | `true` installs `require-dev` on the servers too. |
| `theme` | none | Theme folder: `npm ci`, then `npm run <theme_script>`, with the `.nvmrc` there if any. Its `package.json` with that script and `package-lock.json` have to be in the commit. |
| `theme_script` | `live` | npm script of the theme build. |
| `commands` | none | Commands run in the checkout at the end, one per line or a list, with `vendor/bin` and nvm's Node.js in `PATH`. |
| `tags` | `stable` for production, `release` for integration, else `any` | The tag rule: `stable` takes only `vX.Y.Z`, `release` also `vX.Y.Z-suffix`, `any` every commit. |
| `older_code` | `warn` where `tags` is `any`, else `stop` | A website that runs code the commit does not contain (older code, or a branch beside it): `stop` stops the deploy before any change, `warn` goes on with a warning. A [rollback](#rollback) goes on either way. |
| `config_changes` | `warn` | Configuration changed on a Drupal site since the last deploy, which `drush deploy` overwrites: `stop` stops the deploy before any change, `warn` warns, `ignore` does not check. |
| `status_report` | `warn` | Errors of Drupal's status report that it did not have before the deploy: `stop` fails the deploy (the site runs the new code then), `warn` warns, `ignore` does not check. |
| `dev_modules` | on production: `devel`, `devel_generate`, `devel_kint_extras`, `kint`, `webprofiler`, `upgrade_status`, `stage_file_proxy`; else none | Modules that warn when they are on after the deploy: a list of machine names. |
| `timeouts` | `fetch: 10`, `composer: 20`, `dump: 30`, `drush_deploy: 30`, `drush: 10`, `theme: 15`, `commands: 15`, `build: 20`, `restart: 5` | Minutes a kind of step may run before it is stopped and the deploy fails; a map that changes some of them. `dump` also covers the import of `restore-dump`, `drush` every other Drush call, `commands` each command, `build` the app's `npm ci` and build, `restart` the app's restart. |
| `docroot` | `web` | Drupal's folder in the checkout. |
| `app_dir` | `nextjs` | The app's folder in the repository, with `package.json` (a `build` script) and `package-lock.json`. |
| `releases_keep` | `3` | Finished app releases kept. |
| `environments.<name>.drupal` | required | The Drupal websites, each with `host`, `user`, `path` (checkout in the home, default `web`), `url` (checked at the end: it has to answer below 400, or 401 behind a password), `checks` (paths below `url` checked after it, with the same rule: a path such as `/user/login`, or a map with `path`, `status` (the code it has to answer with; redirects are followed unless it is a 3xx) and `contains` (text the answer has to hold; `{commit}` and `{short}` become the deployed commit), such as `{ path: /api/version, contains: "{short}" }`), `webroot` (decoupled: default `www`, outside the checkout), `links` (link in the home: file in the checkout; no link in the checkout, the web root or another link). |
| `environments.<name>.app` | decoupled: required | The app websites, each with `host`, `user`, `port` (1 to 65535), `restart` (command that stops the running app and starts it anew; a reload that keeps the port open, such as `pm2 reload` in cluster mode, never passes the check), `entry` (start file in the home that the daemon runs, default `app.js`, outside `path`), `path` (default `app`), `url`, `checks` (as for Drupal). The Drupal websites' routing uses the first app website's port: it changes with the Drupal deploy, before the app's, so a new port leaves the site without its app until the app's deploy is through (deploy such a change while you watch, and again if the app's deploy fails). |

Paths (`path`, `webroot`, `entry`, `docroot`, `app_dir`, `theme`, `links`)
are plain and relative: names of letters, digits, `.`, `_` and `-`, joined
by `/`; no leading or trailing `/`, no `.` or `..` as a name. The environments `stage`,
`integration` and `production` are the ones the example workflow knows.

## Files for the servers

What a project gives its servers besides the code (cron jobs, PHP's
settings, the web root's routing) sits in the folder `deploy/` at the
project's root, next to `deploy.yml`, one file for each program, named
after it:

| File | Read by | Content |
|---|---|---|
| `deploy/crontab` | the deploy | The cron jobs of the Drupal websites ([Cron jobs](#cron-jobs)) |
| `deploy/routing.htaccess` | the deploy, decoupled | The web root's `.htaccess`: Drupal below `/cms`, the app everywhere else |
| `deploy/php.ini` | the project: a link or a command in `deploy.yml`, DDEV | PHP's settings ([OpsOne](#opsone-managed-server)) |

A program that needs several files gets a folder of its own, such as
`deploy/nginx/`. What Drupal reads stays where Drupal reads it:
`settings.php` (and a `settings.local.php` on the server) in
`web/sites/default`, the configuration in `config/sync`.

Up to v0.5.0 the folder was `conf/`. Move the files in the commit that
changes the workflow to v0.6.0, not before: v0.5.0 would find no
`conf/crontab` and take the cron jobs off the servers. Move each file
(`mkdir -p deploy`, then `git mv conf/<file> deploy/<file>`; `git mv conf
deploy` puts the folder inside an existing `deploy/`), and change the
paths that name them: `commands` and `links` in `deploy.yml`, DDEV's
`PHP_INI_SCAN_DIR`. Refused: a commit that still has `conf/crontab` or
`conf/routing.htaccess` (except in a [rollback](#rollback) to a commit from
before the move, which reads them there), a folder `deploy/conf/`, and a
command that names `conf` (also `./conf/` or `$PWD/conf/`) when the commit
has none.

A link into the folder, such as `~/cnf/php.ini`, leads nowhere from the
checkout until the links step of the deploy that moves it, and Composer
and `drush deploy` run without the file. If it holds something they need,
such as a PHP extension, commit a link `conf` to `deploy` (`ln -s deploy
conf`) with the move, and remove it only when every website of every
environment has deployed a commit that has it: integration and production
deploy tags, and may skip commits.

## Cron jobs

A project that has `deploy/crontab` gets its jobs into the crontab of each
Drupal website, written anew by every deploy:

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
values set for it reach Drush, as in a deploy), with `vendor/bin` in
`PATH`. A job that starts while a deploy changes the checkout does
nothing, also after a deploy that failed, until one finishes. Its output
comes out only when it fails, with its exit code, so that cron's mail or
the hoster's log carries failures alone. Refused: a line that sets a
variable (it would apply to the lines after it, also to lines that are
not the project's), a `%` that cron would turn into a new line (write
`\%`), and a command longer than 500 characters, each `'` counted four
times (put it into a script of the project).

The deploy checks before the checkout that it can write the crontab, and
writes it once the site is out of maintenance mode. Should `crontab`
refuse it then, the deploy fails with the site online, and the jobs do
nothing until a deploy finishes.

The jobs stand between two marks that name the checkout, `# BEGIN
helga-agentur/drupal-deploy: ~/<path>, …` and `# END
helga-agentur/drupal-deploy: ~/<path>`; every other line of the crontab
stays, such as the hoster's own lines. The marks of v0.2.0, which name
`helga-agentur/deploy`, count as well. When the project removes
its jobs, the next deploy removes the marked lines. A job that the crontab has
outside the marks (Drupal's cron set up by hand or by the hoster) runs in
addition: remove it.

## Rollback

Going back to an older tag is a deploy of that tag as a rollback: start the
workflow by hand, "Use workflow from" the older tag, with the environment
and `rollback` ticked ([examples/release.yml](examples/release.yml) has
the inputs). Without `rollback`, a commit that does not contain the one a
website runs stops the deploy where `older_code` is `stop`, as on
production and integration by default.

The run uses the workflow file and the action of that tag: a tag from
before the project's workflow had the `rollback` input cannot be rolled
back to this way. [From a machine](#run-it-from-a-machine), with
`DEPLOY_ROLLBACK=1`, any commit can; one from before the move to
`deploy/` (v0.6.0) gets its files for the servers from `conf/`. Across that
move a link into the folder, such as `~/cnf/php.ini`, leads nowhere until
the rollback's links step: if Composer or `drush deploy` need the file,
replace the link on each website with a copy of its file first.

On each Drupal website, a rollback is a deploy: maintenance mode, a dump,
the checkout, `composer install`, `drush deploy`. The database stays as it
is, so what the newer code's update hooks changed stays changed, and the
older code may not work with it. With `restore-dump` ticked as well, each
Drupal website imports a dump from its history (`drush sql:drop`, then the
dump), after `composer install` and before `drush deploy`: the one taken
when the website last left the commit it goes back to, which holds the
database as it was under that code; for a commit that never ran there,
the one taken before the deploy that brought the code it runs now. What
reached the database since that dump (content, users, submissions) is
lost; the database until then is in the dump that the rollback takes
first. The checks before any change stop the deploy when a website has no
such dump, or it is gone (`dumps_keep`) or not complete, and the check of
changed configuration is left out. A rollback removes no dump.

When Drupal does not start with the rollback's code (a deploy that stopped
halfway through its update hooks), the import comes right after `composer
install`, before maintenance mode, which a site that does not start
cannot take. A rollback that stops during or after its import leaves the
website on its commit: run it again, and it imports the same dump.

On each app website, a rollback switches to the release of the commit that
ran before and is still kept (`releases_keep`), without a fetch or a build;
with none kept, it builds the commit as any deploy does.

## What the servers keep

In `~/.deploy` of each website's user, per checkout (named after its
`path`, each `/` as `-`):

- `<path>.revision`: what runs, as `key=value` lines: `commit`, `ref`,
  `environment`, `deployed` (UTC), `by` (the GitHub user who started the
  run, or the user of the machine), `run` (the link to the workflow run),
  `kind` (`deploy` or `rollback`) and `result` (`ok`, or the step a deploy
  failed at after its checkout).
- `<path>.history`: a line per deploy that changed something, its columns
  separated by tabs: started, finished, kind, result, commit, ref, from
  (the commit that ran before), dump (the one taken before the changes, in
  `~/db-dumps`), restored (the dump a rollback imported, or began to), by,
  run.
- `<path>.config-status`: the configuration that still differed from the
  export after the last deploy, for the next one's check.

Each app release holds a `.deploy-revision` with the commit and ref it was
built from and when.

## OpsOne Managed Server

What a turbo-next project needs there, measured on 2026-12-14:

- Two websites per environment: one of type PHP or Drupal with the domain
  (`webroot: www` is its web root), one of type Node.js.
- The Node.js website's daemon runs `~/app.js`: `entry: app.js`. The port
  is the website's `WEBSITE_PORT`. Restart:
  `sudo /usr/bin/monit monitor nodejs-<website> >/dev/null 2>&1; sudo /usr/sbin/service nodejs-<website> restart`
  (what OpsOne's `nodejs-restart` alias runs).
- PHP reads a linked `~/cnf/php.ini` (`links: { cnf/php.ini: deploy/php.ini }`)
  only after a reload: add
  `sudo /usr/sbin/service php85-$(id -un) reload` to `commands` (the number
  is the website's PHP version). The command line's PHP, which runs
  Composer and Drush, reads the file too, through `PHP_INI_SCAN_DIR`.
- The PHP extension `sodium` is installed but not loaded, and turbo-next
  needs it (`lcobucci/jwt`). DDEV's PHP has it built in, so the line cannot
  go into a `deploy/php.ini` that DDEV loads as well. Instead of the link,
  write the file in `commands`, before the reload:
  `(cat deploy/php.ini && echo 'extension = sodium.so') > ~/cnf/php.ini.new && mv -f ~/cnf/php.ini.new ~/cnf/php.ini`
  (it replaces OpsOne's template there, which holds comments only).
  Written there, a changed `deploy/php.ini` reaches Composer and
  `drush deploy` one deploy later than a link would. Before the first
  deploy, add the line by hand, as `composer install` checks it before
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

For a first try: from the project's root, with the commit to deploy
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
`DEPLOY_SLACK_TOKEN`, the result goes to Slack. `DEPLOY_ROLLBACK=1` makes
it a [rollback](#rollback), and `DEPLOY_RESTORE_DUMP=1` adds the import
of the dumps.

## Moving a project to it

Remove the old deploy scripts (`release*.sh`, `drupal_release.sh`,
`remove_webconfig.sh`, `rollback_*.sh` once nothing needs them) and the
deploy workflows (`release-*.yml`, `deploy-ssh.yml`, `slack-notify.yml`,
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
  stays on the server. Right before the first deploy that adds the
  tracked `settings.php`, move the server's own one away (its database and
  hash salt into `settings.local.php`): the deploy stops while it is in
  the way, and the site is offline from the move until that deploy ran.
- Decoupled: a `.htaccess` in the web root (file or link, such as one to
  `proxy/.htaccess`) and a `cms` there that is not a link stop the first
  deploy. Move them away right before it: the site outside `/cms` is down
  from the move until that deploy ran.
- Git submodules, a committed `composer.phar`, `mysqldump` with `.cnf`
  files: not used.
- Going back to older code and its database: a [rollback](#rollback),
  with `restore-dump`. Any other dump of `~/db-dumps` by hand: `drush
  sql:drop`, then `gzip -dc <dump> | drush sql:cli`.

Check that the site runs without `require-dev` first, or set
`composer_dev: true`.

## Development

`bash test/dry-run.sh` checks config reading, the decoupled detection, the
tag rule and the values for the servers without connecting anywhere.
`bash test/crontab.sh` checks the cron jobs step with a stand-in `crontab`,
and runs the written jobs as cron does. `bash test/server.sh` checks the
order of commits, the check of a dump, the records and the dump a rollback
restores, the time limits, and the checks of changed configuration and of
the status report, with a stand-in Drush.

## License

MIT, see [LICENSE](LICENSE).
