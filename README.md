# helga-agentur/drupal-deploy

Deploys a Drupal project to its websites over SSH, and reports the result to
Slack. A decoupled project with turbo-next gets its app (Next.js) deployed
to its own website too. One GitHub Action replaces the deploy scripts and
workflows that each project carried.

## What a deploy does

The action runs on GitHub Actions in the project's checkout. It reads the
project's `deploy.yml` and checks every setting, the tag rule and the files
the deploy needs from the project (the app folder, the routing file, the
theme folder, the targets of links, the cron jobs, the files of `deploy/`
and `assets/scaffold/` and their mapping in `composer.json`, Drupal's
settings of the environment, a host key for every server, a
`composer.lock` that `composer validate` finds up to date with
`composer.json` where the runner has Composer, as GitHub's Ubuntu runners
do) before it connects anywhere. Then it sends the deploy scripts in
`server/` over SSH to each website of the environment, twice: first every
website fetches the commit and runs the checks below that change nothing,
and only when all of them pass does the first website change. Then it
checks the addresses and the paths of `checks`. Its last step posts to
Slack, also after a failed step or a cancel.

Before any website changes, each Drupal website says what runs there (see
[What the servers keep](#what-the-servers-keep)) and stops the deploy if:

- `DRUPAL_ENVIRONMENT` is missing in the website's login shell (not
  exported, or empty) or names another environment than the one the deploy
  goes to: Drupal picks its settings by it ([Set up a
  project](#set-up-a-project), step 4);
- the commit does not contain the one the website runs (it is older, or
  on a branch beside it): its code would meet a database that newer update
  hooks may have changed (`older_code`; a [rollback](#rollback) goes on);
- its PHP or a PHP extension, with the `~/cnf/php.ini` that the deploy
  writes on Ops One, does not meet what `composer.lock` requires
  (`composer check-platform-reqs`);
- a file for Ops One's `~/cnf` would not apply: PHP does not start cleanly
  with that `php.ini` or would lose an extension it loads by hand,
  `waf-apply` would refuse a line of `deploy/modsecurity/waf.conf`, two of
  its rules share an id, or the website's user may not run the command that
  applies a file ([Ops One](#ops-one-managed-server));
- a services file of the environment does not parse as Drupal reads it,
  with the Symfony YAML of the code that runs there (a new checkout has
  none yet, and is not checked; [Files for
  Composer](#files-for-composer));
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
   puts its own (also ignored ones, or a link where the commit needs a
   folder), if Drush cannot reach the database of a site
   that a deploy has seen installed, if the project has cron jobs and
   the crontab cannot take them, or, decoupled, if the web root leads
   into the checkout, is no folder or has a `.htaccess` that no deploy
   wrote. A new checkout takes every commit
   until a deploy sees Drupal installed. Two cases go on, and the
   database check, maintenance mode and the dump follow
   `composer install`: the code on the server does not start while the
   database answers; Drush itself does not run (a new PHP version, a broken
   `vendor/`). The commit may hold the
   fix; if Drupal still does not start then, the deploy stops there.
2. On Ops One's Managed Server: writes `~/cnf/waf.conf` from
   `deploy/modsecurity/waf.conf` and applies it with `waf-apply` (on every
   deploy: it applies nothing when its rules run already), then
   `~/cnf/php.ini` from `deploy/php/php.ini` and the extensions that
   `composer.lock` requires, and
   reloads the website's PHP when that file changed ([Ops One](#ops-one-managed-server)).
   A file that does not apply is put back, and the deploy stops there.
3. Maintenance mode on (production by default), then a database dump
   (`drush sql:dump --gzip`) into `~/db-dumps`, readable by the website's
   user only. The dump counts only when gzip reads it to its end, it is not
   near empty, and a dump of mysqldump, MariaDB or pg_dump ends with their
   last line; otherwise the deploy stops before the checkout, and
   maintenance mode goes off again (unless it was on before).
4. Lifts Drupal's write protection of the site folders (`web/sites/*` with
   a `settings.php`) and of the files in them that Drupal's status report
   protects (`settings.php`, `settings.local.php` and `services.yml`),
   since Composer's scaffold writes into the site folder, checks out the
   commit (and that it left no file behind), runs `composer install --no-dev
   --optimize-autoloader`, then removes each copy that Composer's scaffold
   made from a file of the project for the commit before and that the new
   `composer.json` no longer maps, where it still holds what it was copied
   from and git does not track it. A rollback with
   `restore-dump` imports its dump here.
5. `drush deploy` (a warning names configuration that still differs from
   the export after it); for a decoupled project `drush turbo-core:setup`; where
   Locale is on, `drush locale:check` and `drush locale:update` (a failure
   there is a warning: localize.drupal.org being down must not keep the site
   offline).
6. Decoupled: writes the web root's `.htaccess` from
   `deploy/apache-decoupled/routing.htaccess` with the app's port, and links
   `cms` to the checkout's `web/`. Its first line marks it as the deploy's.
7. The links of `deploy.yml`, the theme build, the project's commands.
8. Write protection again (also when a step fails; not after the stops of
   a first deploy before Drupal is installed, which leave the site folder
   writable for the installer until the next deploy),
   maintenance mode off
   (also when a failed deploy left it on), `drush cache:rebuild`, the
   jobs of `deploy/cron/crontab` in the website's crontab (see
   [Cron jobs](#cron-jobs)), old dumps removed.
9. Checks what the deploy left: errors (also critical ones and alerts)
   that Drupal logged since it began (dblog), errors of the status report that it did not have before
   (`status_report`: a warning by default, or a failed deploy), and
   development modules that are on (`dev_modules`). Each is a warning, as
   the site runs the new code by then; `status_report: stop` fails the
   deploy instead.

The deploy changes no tracked file. What differs per environment is
tracked as well, and the environment's name picks it: Drupal's settings
by `DRUPAL_ENVIRONMENT` ([Files for Composer](#files-for-composer)),
its configuration by Config Split. From the website's environment
variables come only that name, the secrets and what the hoster gives
(such as the database). Drupal's `.htaccess`, `robots.txt` and the
project's files in `web/sites/default` come from Composer's scaffold,
with the project's own content from `assets/scaffold/`. A tracked file that changes on the server (a
committed build, a file edited by hand) stops the next deploy. The
checkout leaves files that git does not track where they are, such as
keys or the files visitors upload into an ignored folder (turbo-next's
`keys/` and `private/`); Composer still renews its own (`vendor/`,
contributed modules, scaffold files), and the deploy removes the
scaffold's copies that `composer.json` no longer maps (step 4).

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
   `.github/workflows/release.yml`. It deploys staging on a push to `main`,
   integration on a published pre-release, and production when started by
   hand on a stable tag `vX.Y.Z`; started by hand, it also takes a
   [rollback](#rollback). A tag can be moved by whoever may push to
   this repository: pin a commit
   (`helga-agentur/drupal-deploy@<sha> # v0.8.3`) for a fixed version.
2. Write `deploy.yml` in the project's root: start from
   [examples/deploy.yml](examples/deploy.yml) or, for turbo-next,
   [examples/deploy-decoupled.yml](examples/deploy-decoupled.yml). Remove
   from the workflow what the project has no environment for. Drupal's
   settings go into `assets/scaffold/`, mapped in `composer.json` ([Files
   for Composer](#files-for-composer)).
3. Secrets and variables of the repository (on GitHub Free, private
   repositories get no organization secrets):

   | Name | Kind | Content |
   |---|---|---|
   | `PRIVATE_KEY_GHA` | secret | Private SSH key of this project; its public key is in `~/.ssh/authorized_keys` of the project's websites |
   | `SLACK_BOT_TOKEN` | secret | Token of a Slack bot with the scope `chat:write`, invited to the channel |
   | `DEPLOY_APP_CLIENT_ID` | variable | Client ID of the GitHub App that reads the private packages |
   | `DEPLOY_APP_PRIVATE_KEY` | secret | Private key of that App |

4. On each website: the public SSH key in `~/.ssh/authorized_keys`, and the
   website's environment variables, where the web server's PHP and the
   login shell that a deploy, Drush and the cron jobs run in all see them
   (on Ops One the website's Custom JSON, see
   [Ops One](#ops-one-managed-server)). They hold secrets only, with one
   more on a Drupal website: `DRUPAL_ENVIRONMENT`, the environment's name
   in `deploy.yml` (such as `staging` or `production`), by which Drupal
   picks its settings. The secrets are what the project reads: the database
   where the hoster does not give it (Ops One gives `DB_HOST`, `DB_NAME`,
   `DB_USERNAME`, `DB_PASSWORD`), the hash salt, the keys of other
   services. No `settings.local.php` or other file of settings is kept on
   a server by hand. A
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
| `decoupled` | `auto` | `auto`: decoupled when `<app_dir>/package.json` exists and the project is `helga-agentur/turbo-next` itself (name in `composer.json`) or requires it (`composer.lock`); app websites listed while this does not hold are refused. Or `true`, `false` (leaves the app websites out). A decoupled project needs `deploy/apache-decoupled/routing.htaccess` with a proxy to `127.0.0.1:3000`. |
| `slack.channel` | none | Slack channel ID. Without it nothing is posted. The bot has to be a member of the channel. |
| `slack.notify` | `[integration, production]` | Environments that report to Slack. |
| `known_hosts` | required | Host keys of the servers, lines as `ssh-keyscan -t ed25519 <host>` prints them (a list, or a block of lines). Check them against a known source. |
| `maintenance` | `true` on production | Maintenance mode during the deploy. |
| `dumps_keep` | `2` on production, else `1` | Database dumps kept per checkout in `~/db-dumps`. A deploy that takes up an unfinished one removes none, nor does a rollback. |
| `composer_dev` | `false` | `true` installs `require-dev` on the servers too. |
| `theme` | none | Theme folder: `npm ci`, then `npm run <theme_script>`, with the `.nvmrc` there if any. Its `package.json` with that script and `package-lock.json` have to be in the commit. |
| `theme_script` | `build` | npm script of the theme build. |
| `commands` | none | Commands run in the checkout at the end, one per line or a list, with `vendor/bin` and nvm's Node.js in `PATH`. |
| `tags` | `stable` for production, `release` for integration, else `any` | The tag rule: `stable` takes only `vX.Y.Z`, `release` also `vX.Y.Z-suffix`, `any` every commit. |
| `older_code` | `warn` where `tags` is `any`, else `stop` | A website that runs code the commit does not contain (older code, or a branch beside it): `stop` stops the deploy before any change, `warn` goes on with a warning. A [rollback](#rollback) goes on either way. |
| `config_changes` | `warn` | Configuration changed on a Drupal site since the last deploy, which `drush deploy` overwrites: `stop` stops the deploy before any change, `warn` warns, `ignore` does not check. |
| `status_report` | `warn` | Errors of Drupal's status report that it did not have before the deploy: `stop` fails the deploy (the site runs the new code then), `warn` warns, `ignore` does not check. |
| `dev_modules` | on production: `devel`, `devel_generate`, `devel_kint_extras`, `kint`, `webprofiler`, `upgrade_status`, `stage_file_proxy`; else none | Modules that warn when they are on after the deploy: a list of machine names. |
| `timeouts` | `fetch: 10`, `composer: 20`, `dump: 30`, `drush_deploy: 30`, `drush: 10`, `theme: 15`, `commands: 15`, `build: 20`, `restart: 5` | Minutes a kind of step may run before it is stopped and the deploy fails; a map that changes some of them. `dump` also covers the import of `restore-dump`, `drush` every other Drush call, `commands` each command, `build` the app's `npm ci` and build, `restart` the app's restart. |
| `docroot` | `web` | Drupal's folder in the checkout: the web root that `composer.json` names (`extra.drupal-scaffold.locations.web-root`, such as `web/`), which `composer install` creates where the project tracks nothing in it. |
| `app_dir` | `nextjs` | The app's folder in the repository, with `package.json` (a `build` script) and `package-lock.json`. |
| `releases_keep` | `3` | Finished app releases kept. |
| `environments.<name>.drupal` | required | The Drupal websites, each with `host`, `user`, `path` (checkout in the home, default `web`), `url` (checked at the end: it has to answer below 400, or 401 behind a password), `checks` (paths below `url` checked after it, with the same rule: a path such as `/user/login`, or a map with `path`, `status` (the code it has to answer with; redirects are followed unless it is a 3xx) and `contains` (text the answer has to hold; `{commit}` and `{short}` become the deployed commit), such as `{ path: /api/version, contains: "{short}" }`), `webroot` (decoupled: default `www`, outside the checkout), `links` (link in the home: file in the checkout; no link in the checkout, the web root or another link, nor at `~/cnf`, `~/cnf/php.ini` or `~/cnf/waf.conf`, which the deploy writes). |
| `environments.<name>.app` | decoupled: required | The app websites, each with `host`, `user`, `port` (1 to 65535), `restart` (command that stops the running app and starts it anew; a reload that keeps the port open, such as `pm2 reload` in cluster mode, never passes the check), `entry` (start file in the home that the daemon runs, default `app.js`, outside `path`), `path` (default `app`), `url`, `checks` (as for Drupal). The Drupal websites' routing uses the first app website's port: it changes with the Drupal deploy, before the app's, so a new port leaves the site without its app until the app's deploy is through (deploy such a change while you watch, and again if the app's deploy fails). |

Paths (`path`, `webroot`, `entry`, `docroot`, `app_dir`, `theme`, `links`)
are plain and relative: names of letters, digits, `.`, `_` and `-`, joined
by `/`; no leading or trailing `/`, no `.` or `..` as a name. The environments `staging`,
`integration` and `production` are the ones the example workflow knows.

## Files for the servers

What the deploy writes for the servers' programs besides the code (Apache's
routing, the cron jobs, the firewall's rules, PHP's settings) sits in the
folder `deploy/` at the project's root, next to `deploy.yml`, in a folder
for each program, named after it, as DDEV names its own (`.ddev/php/`). A
file keeps the name it has where it goes, or says what it is:

| File | Where the deploy writes it | Content |
|---|---|---|
| `deploy/apache-decoupled/routing.htaccess` | The `.htaccess` of the web root in front of Drupal and the app, in a decoupled project | Drupal below `/cms`, the app everywhere else |
| `deploy/cron/crontab` | The crontab of each Drupal website | The cron jobs ([Cron jobs](#cron-jobs)) |
| `deploy/modsecurity/waf.conf` | `~/cnf/waf.conf` on Ops One | The firewall's rules: Ops One's recommended ones and the project's, such as turbo-next's for JSON:API ([Ops One](#ops-one-managed-server)) |
| `deploy/php/php.ini` | `~/cnf/php.ini` on Ops One; DDEV reads it as well | PHP's settings, the same in every environment ([Ops One](#ops-one-managed-server)) |

A project has only the files it needs. Another file in `deploy/` stops the
deploy before it connects anywhere, as it would do nothing, and so does a
link there, of which the servers would read the target's name. Drupal's
own `.htaccess`, in the web root that serves Drupal, is Composer's to
write ([Files for Composer](#files-for-composer)).

## Files for Composer

What Composer's plugins read sits in the folder `assets/` at the project's
root, in a folder for each plugin: `assets/scaffold/` for Composer's
scaffold (`drupal/core-composer-scaffold`), which writes Drupal's web root
on every `composer install`, in DDEV as on the servers, and
`assets/patches/` for the patches that `cweagans/composer-patches` applies,
which the deploy does not read. Nothing in `web/sites/default` is tracked:
its files come from `assets/scaffold/`, the same for every environment,
and the project's `.gitignore` ignores the folder (`/web/sites/default/*`),
so the scaffold adds no `.gitignore` of its own there.

| File in `assets/scaffold/` | Written to | Content |
|---|---|---|
| `prepend.htaccess` | Before core's `.htaccess` in the web root | Rules before core's |
| `append.htaccess` | After core's `.htaccess` | Rules after core's |
| `append.robots.txt` | After core's `robots.txt` | Lines after core's. Where the project is decoupled, crawlers get the app's `/robots.txt` instead. |
| `settings.php` | `web/sites/default/settings.php` | It requires core's `default.settings.php`, then loads and lists the files below in the order below. |
| `settings.project.php` | `web/sites/default/`, as each file below | The settings of every environment. |
| `settings.<environment>.php` | | On a server, the settings of its environment (`production`, `staging`, `integration`). |
| `settings.local.php` | | In DDEV, the settings of `local`, after DDEV's own `settings.ddev.php`, so they can override DDEV's defaults. It requires core's `web/sites/example.settings.local.php`, which lists core's `web/sites/development.services.yml`, then lists `local.services.yml`. |
| `project.services.yml` | | The services settings of every environment. |
| `<environment>.services.yml` | | The services settings of that environment, on top of `project.services.yml`. |
| `local.services.yml` | | What local development adds to core's `development.services.yml`: Twig's debugging (`twig.config` with `debug: true`, `auto_reload: true` and `cache: false`). |

`composer.json` maps each file to the place its name says, as the scaffold
takes no wildcards:

```json
"extra": {
  "drupal-scaffold": {
    "locations": { "web-root": "web/" },
    "file-mapping": {
      "[web-root]/.htaccess": {
        "prepend": "assets/scaffold/prepend.htaccess",
        "append": "assets/scaffold/append.htaccess"
      },
      "[web-root]/robots.txt": { "append": "assets/scaffold/append.robots.txt" },
      "[web-root]/sites/default/settings.php": "assets/scaffold/settings.php",
      "[web-root]/sites/default/settings.project.php": "assets/scaffold/settings.project.php",
      "[web-root]/sites/default/settings.staging.php": "assets/scaffold/settings.staging.php",
      "[web-root]/sites/default/settings.production.php": "assets/scaffold/settings.production.php",
      "[web-root]/sites/default/settings.local.php": "assets/scaffold/settings.local.php",
      "[web-root]/sites/default/local.services.yml": "assets/scaffold/local.services.yml"
    }
  }
}
```

A project has only the files it needs. Before it connects anywhere, the
deploy stops on a web root other than `docroot` of `deploy.yml`, on a
tracked file in `web/sites/default`, on a commit without
`assets/scaffold/settings.php` or the `settings.<environment>.php` of the
environment it goes to, on a file of `assets/scaffold/` that
`composer.json` does not map (one of the names above: not to its place),
which would do nothing, on one of the names above mapped with
`"overwrite": false`, which would leave an older file in the web root,
and on a mapping to a file of `assets/` or `deploy/` that the commit
lacks, which would stop `composer install` on each server. The scaffold is the same for every environment, so a rule
for production only takes a condition on the host name.

Drupal picks the files of its environment by `DRUPAL_ENVIRONMENT`: on a
server the environment's name in `deploy.yml`, in DDEV `local`.
`settings.php` loads `settings.project.php`, then on a server
`settings.<environment>.php`, in DDEV `settings.ddev.php` and
`settings.local.php`; a missing name, or one without a file, stops Drupal.
The services files (YAML in `$settings['container_yamls']`) follow in the
same order: `project.services.yml`, then the environment's (in DDEV core's
`development.services.yml` and `local.services.yml`). A services file is
there only where something differs from core's defaults; core skips a
listed one that does not exist. Every server gets every file, and reads
only its environment's: the deploy stops unless `DRUPAL_ENVIRONMENT` names
the environment it goes to.

Drupal replaces a whole parameter with each services file, so a file
copies each parameter it changes whole, from the current
`default.services.yml`. The project keeps no `services.yml` of its own
and no file of one developer's own: their switches for Twig and the render
caches are on Drupal's Development settings page. The deploy checks
before any change that the services files of the environment parse, and
has nothing else to do for them: `composer install` writes them, and
`drush deploy` rebuilds the container.

A change in `assets/scaffold/` reaches the web root with the next
`composer install` or `composer drupal:scaffold` (`ddev composer
drupal:scaffold`), which also overwrites a change made by hand in the
web root. The scaffold never removes a file, and `settings.php` loads
each services file it lists that exists, so an old copy would still
count: when a file leaves `composer.json`'s mapping, the deploy removes
its copy on each server (step 4 of [What a deploy does](#what-a-deploy-does));
in DDEV, remove the copy by hand. DDEV writes `web/sites/default/settings.ddev.php`, and
adds a line that loads it to a `settings.php` that does not name it: keep
the name in `assets/scaffold/settings.php`. DDEV's part, in
`.ddev/config.yaml` (the `:` at the start keeps PHP's own folder):

```yaml
web_environment:
  - DRUPAL_ENVIRONMENT=local
  - PHP_INI_SCAN_DIR=:/var/www/html/deploy/php
```

Secrets come from the website's environment variables (step 4 of [Set up
a project](#set-up-a-project)).

## Cron jobs

A project that has `deploy/cron/crontab` gets its jobs into the crontab of each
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
stays, such as the hoster's own lines. When the project removes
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
`DEPLOY_ROLLBACK=1`, any commit that the checks before any change let
through can, but one from before a change of the servers (such as the
move of the settings to `assets/scaffold/`) may not start there.

On each Drupal website, a rollback is a deploy: maintenance mode, a dump,
the checkout, `composer install` (and the removal of the copies that
the older `composer.json` no longer maps), `drush deploy`. The database stays as it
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

On Ops One, `~/.deploy/cnf/` keeps a copy of each `php.ini` and `waf.conf`
that a deploy replaced in `~/cnf` without the deploy's mark (Ops One's
own, or one changed by hand), named with the time
(`php.ini.20261216T093000Z`); `~/.deploy/php.ini.applied` is the
`~/cnf/php.ini` of the last reload of PHP.

Each app release holds a `.deploy-revision` with the commit and ref it was
built from and when.

## Ops One Managed Server

What a turbo-next project needs there, measured on 2026-12-14 and
2026-12-16:

- A website's environment variables go into its Custom JSON:
  `{"envvar": {"DRUPAL_ENVIRONMENT": "staging", "…": "…"}}`. Ops One gives
  its own (`DB_*`, `WEBSITE_*`) to PHP through Apache, and exports them
  in `~/.zshenv`, which the login shell of a deploy and the cron jobs
  read (`~/.bash_profile` loads it). Ops One documents Custom JSON values
  for PHP only, and the deploy checks before any change that the shell
  exports `DRUPAL_ENVIRONMENT`. Should it say the shell lacks it, export
  it and the other values that Drush and the cron jobs need in
  `~/cnf/environment` as well (`export DRUPAL_ENVIRONMENT=staging`), which
  `~/.zshenv` loads last: the shell and the cron jobs see that file, PHP
  does not, also not after `php-restart`. The deploy checks the shell's
  value only; a wrong value in the Custom JSON shows in the site.
- Two websites per environment: one of type PHP or Drupal with the domain
  (`webroot: www` is its web root), one of type Node.js.
- A new website's name: `<project>-<environment>-backend` for Drupal's and
  `<project>-<environment>-frontend` for the app's, or
  `<project>-<environment>` where a project has one website per
  environment; the environment is `production`, `staging` or
  `integration`, the project at most 11 characters long. Ops One allows
  32 and cannot rename a website, so existing websites keep their names:
  the deploy takes each from `user`.
- The Node.js website's daemon runs `~/app.js`: `entry: app.js`. The port
  is the website's `WEBSITE_PORT`. Restart:
  `sudo /usr/bin/monit monitor nodejs-<website> >/dev/null 2>&1; sudo /usr/sbin/service nodejs-<website> restart`
  (what Ops One's `nodejs-restart` alias runs).
- The deploy writes `~/cnf/php.ini` and `~/cnf/waf.conf` from the commit,
  each with a first line that marks it as the deploy's, and applies them
  before maintenance mode and the dump (step 2 of [What a deploy
  does](#what-a-deploy-does)); `links` cannot put a link there. Change them in
  the project only: the next deploy replaces them. Where the commit
  brings `deploy/php/php.ini` or a file for `~/cnf`, a website without `~/cnf`,
  or whose PHP does not read it, stops the deploy before any change: the
  deploy supports Ops One's Managed Server only. Both apply before the new
  code: an extension that the new commit no longer requires is gone while
  the old code runs in maintenance mode.
- PHP reads every `*.ini` in `~/cnf` (`PHP_INI_SCAN_DIR`): the command
  line's PHP, which runs Composer and Drush, at its next start, the web
  server's after `sudo /usr/sbin/service $PHP_VERSION-<website> reload`
  (`php-reload`), which the deploy runs when `~/cnf/php.ini` changed or
  no deploy saw it applied. That file holds `deploy/php/php.ini`, and below it
  a line `extension = <name>.so` for each extension that `composer.lock`
  requires and Ops One has installed but does not load (on 2026-12-16:
  imagick, ldap, redis, smbclient, sodium, ssh2 and xsl). turbo-next
  needs sodium (`lcobucci/jwt`). DDEV's PHP has these built in or loaded
  (sodium, redis, imagick, ldap, xsl) and warns at each start about a
  second load, so their lines cannot go into `deploy/php/php.ini`: require
  each extension the project needs in `composer.json` (`"ext-redis":
  "*"`), also one that a package only suggests. The check before any
  change runs `composer check-platform-reqs` with that file in place of
  `~/cnf/php.ini`; where no deploy wrote `~/cnf/php.ini`, it also stops
  when PHP would no longer load an extension that the file loads. A
  rollback to a commit without `deploy/php/php.ini` writes the extensions
  alone.
- Cron: the crontab starts with a `SHELL=` line, a wrapper that sends the
  jobs' output to syslog (`grep 'CRON \[<website>\]' /var/log/syslog`);
  it stays. The wrapper evaluates each job once more: runs of spaces
  inside quotes become one, and a word with `*` may turn into file names,
  so keep a job's command simple or put it into a script. A website of an
  application type such as Drupal comes with cron jobs of its own,
  according to Ops One's documentation: remove the one for Drupal's cron
  with `crontab -e`, or it runs twice.
- A website of type PHP has no Node.js: a theme build there needs `"nvm": true`
  in the website's Custom JSON.
- The firewall (ModSecurity with the OWASP Core Rule Set) answers the
  app's JSON:API requests (`application/vnd.api+json`) and the form's file
  upload (`application/octet-stream`) with 403. `deploy/modsecurity/waf.conf` holds a
  website's rules whole: Ops One's recommended ones, which a new website's
  `~/cnf/waf.conf` holds (copy them into the project once), and
  turbo-next's `examples/modsecurity-jsonapi.conf`, which lets those
  requests through. A project without the file keeps each website's own.
  `waf-apply` takes only comments and rules (`SecRule`, `SecAction`,
  `SecRuleRemoveById` and a few more; no `Include`, no `<IfModule>`): the
  check before any change refuses other lines. It then tests Apache's
  whole configuration with the file and only then applies it, with a
  reload of Apache; a file that fails the test, such as one with an id
  that another rule has, keeps the rules that ran before and stops the
  deploy. While another apply runs on the server ("Another configtest is
  already running."), the deploy tries again, up to 6 times in a minute.
  A rollback to a commit without `deploy/modsecurity/waf.conf` keeps the rules that
  run.

## Run it from a machine

For a first try: from the project's root, with the commit to deploy
checked out (and pushed: the servers fetch it from GitHub) and SSH access to
the websites,

```bash
DEPLOY_ENVIRONMENT=staging bash /path/to/deploy/bin/deploy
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

GitHub starts a workflow by hand only when it is on the repository's
default branch, and the example deploys on a push to `main`: while the
move is on another branch, deploy from a machine ([Run it from a
machine](#run-it-from-a-machine)).

Remove the old deploy scripts (`release*.sh`, `drupal_release.sh`,
`remove_webconfig.sh`, `rollback_*.sh` once nothing needs them) and the
deploy workflows (`release-*.yml`, `deploy-ssh.yml`, `slack-notify.yml`,
`version-check.yml`). What they did that this action does not:

- `.htaccess` additions (such as `addOns/htaccess_pre.txt` and
  `addOns/htaccess_post.txt`): into `assets/scaffold/prepend.htaccess` and
  `assets/scaffold/append.htaccess`, mapped in `composer.json` ([Files for
  Composer](#files-for-composer)), where they survive every `composer
  install`. A redirect for production only (such as one to `www`) cannot
  go there, since the scaffold is the same for every environment: write it
  with a condition on the host name, or set it at the hoster.
- `web.config` removal: the scaffold maps `web.config` to `false`.
- A `robots.txt` closed outside production, or one of the project's own:
  `robots.txt` comes from the scaffold, the same for every environment, with
  the project's lines from `assets/scaffold/append.robots.txt`. Keep crawlers
  off other environments with a password or a header at the hoster.
- Patches for Composer's patches plugin (often in `patches/`): into
  `assets/patches/`, with their new paths in `composer.json` or
  `patches.json`.
- Settings written on the server or tracked in `web/sites/default` (such
  as `settings.php`, `services.yml` or `settings.environment.php`): into
  `assets/scaffold/`, mapped in `composer.json` ([Files for
  Composer](#files-for-composer)), and out of git in `web/sites/default`.
  The first deploy's checkout removes the files that were tracked there,
  and its `composer install` writes the new ones over the server's own.
  Before that deploy, give each Drupal website `DRUPAL_ENVIRONMENT` with
  its environment's name in `deploy.yml` and the secrets the server's
  files held, as environment variables (the database from the hoster's,
  where it has them). After it, remove the other files of the site folder
  that were written by hand (`chmod u+w web/sites/default` first; the next
  deploy protects the folder again).
- On Ops One, settings in `~/cnf/php.ini` and rules in `~/cnf/waf.conf`:
  into `deploy/php/php.ini` and `deploy/modsecurity/waf.conf` (Ops One's
  recommended rules too). The first deploy with them replaces both files and keeps a copy of
  the old ones in `~/.deploy/cnf/`. A link of `~/cnf/php.ini` into the
  checkout goes as well, and so does its line in `links`.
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
tag rule, the files of `deploy/` and `assets/scaffold/`, Drupal's settings
and the values for the servers without connecting anywhere.
`bash test/crontab.sh` checks the cron jobs step with a stand-in `crontab`,
and runs the written jobs as cron does. `bash test/server.sh` checks the
check of `DRUPAL_ENVIRONMENT`, the mark of the routing `.htaccess`, the
order of commits, the check of a dump, the records and the dump a rollback
restores, the time limits, the checks of changed configuration and of
the status report, with a stand-in Drush, the check of the services files
with Symfony's YAML parser where Composer can fetch it, and the files for
Ops One's `~/cnf`, with stand-ins for PHP, Composer and sudo.

## License

MIT, see [LICENSE](LICENSE).
