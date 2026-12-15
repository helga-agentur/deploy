# Release of the decoupled app (Next.js) on its own website. Runs on the
# server as the website's user: bin/deploy sends it after common.sh and the
# DEPLOY_* variables, and calls main.
#
# Every release gets a new folder in releases/, built while the running
# release keeps serving: the build takes in what is in shared/ (such as
# .env) at that time. Then the link "current" switches and the app restarts.
# When the restart or the check fails, or the release stops after the
# switch, "current" goes back to the former release.
#
#   ~/<path>/repository.git          bare copy of the repository
#   ~/<path>/releases/<time>-<sha>   the app folder of each release
#   ~/<path>/current                 link to the running release
#   ~/<path>/shared/                 files every release links, such as .env

main() {
  exec </dev/null
  set -euo pipefail
  trap on_exit EXIT

  local base="$HOME/$DEPLOY_PATH"
  local short=${DEPLOY_SHA:0:7}
  local release kept old_sockets
  release="$base/releases/$(date -u +%Y%m%dT%H%M%SZ)-$short"

  [ -n "$DEPLOY_APP_PORT" ] || fail "deploy.yml names no port of the app."
  [ -n "$DEPLOY_APP_RESTART" ] || fail "deploy.yml names no restart command of the app."

  # Only this user reads what the release writes: the app runs as this user.
  umask 077
  cd "$HOME"
  lock
  mkdir -p "$base/releases" "$base/shared"
  # Builds that failed or were rolled back make room before the next one.
  prune_releases "$base" "$DEPLOY_RELEASES_KEEP"

  step "Fetch $DEPLOY_REF ($short)"
  if [ ! -d "$base/repository.git" ]; then
    git init --quiet --bare "$base/repository.git"
  fi
  # Into a ref: the next fetch then sends only what is new.
  with_git_token git --git-dir="$base/repository.git" fetch --quiet --no-tags "$(remote_url)" "+$DEPLOY_SHA:refs/deploy/last"
  # Its last use: npm and the build run in this shell.
  unset DEPLOY_GITHUB_TOKEN
  # The upkeep that the fetch left out, without the token.
  git --git-dir="$base/repository.git" gc --auto --quiet 9>&- || true

  step "Unpack $DEPLOY_APP_DIR/"
  mkdir "$release"
  # Archiving the folder's own tree leaves out the repository root's
  # .gitattributes, so a root "export-ignore" cannot empty the release.
  git --git-dir="$base/repository.git" archive "$DEPLOY_SHA:$DEPLOY_APP_DIR" | tar -x -C "$release"
  link_shared "$base" "$release"

  step "npm ci"
  cd "$release"
  use_node "$release"
  # 9>&-: a build left running after a cut must not hold the lock.
  npm ci --no-audit --no-fund --include=dev 9>&-

  step "Build"
  npm run build 9>&-
  cd "$HOME"

  step "Switch to $short"
  DEPLOY_PREVIOUS=""
  # A link that leads nowhere (the home was moved) gives nothing to go back to.
  if [ -L "$base/current" ] && [ -d "$base/current" ]; then
    DEPLOY_PREVIOUS=$(readlink -f "$base/current")
  fi
  # A start file that does not start this path's releases (the hoster's
  # sample, the former setup's, one for another path) is kept: a release
  # that fails puts it back.
  DEPLOY_KEPT_ENTRY=""
  if [ -e "$HOME/$DEPLOY_APP_ENTRY" ] &&
    [ "$(head -n 2 "$HOME/$DEPLOY_APP_ENTRY" | tail -n 1)" != "// Starts the release that $base/current leads to." ]; then
    kept="$HOME/$DEPLOY_APP_ENTRY.before-deploy"
    if [ -e "$kept" ] || [ -L "$kept" ]; then
      kept+="-$(date -u +%Y%m%dT%H%M%SZ)"
    fi
    cp -p "$HOME/$DEPLOY_APP_ENTRY" "$kept"
    DEPLOY_KEPT_ENTRY=$kept
    echo "Kept the former ~/$DEPLOY_APP_ENTRY as ~/${kept#"$HOME"/}."
  fi
  # Set before the start file and the switch: a stop right after either
  # still goes back.
  DEPLOY_SWITCHED=1
  write_launcher "$HOME/$DEPLOY_APP_ENTRY" "$base/current"
  switch_to "$base" "$release"

  step "Restart"
  # The sockets that listen before the restart: an answer from one of them
  # comes from a process that ran before.
  old_sockets=$(listening_sockets)
  DEPLOY_RESTARTED=1
  bash -c "$DEPLOY_APP_RESTART" </dev/null 9>&- || fail "The restart command failed."

  step "Check the app on port $DEPLOY_APP_PORT"
  if ! app_answers "$old_sockets"; then
    port_is_mine || fail "Another user's process listens on port $DEPLOY_APP_PORT: the app could not start there."
    if [ "$app_old" = 1 ]; then
      fail "The app on port $DEPLOY_APP_PORT still answers from the process that ran before the restart: the restart did not start the new release in time."
    fi
    fail "The app does not answer on port $DEPLOY_APP_PORT (last answer: $app_code). Its log is with the website's daemon."
  fi
  port_is_mine || fail "Another user's process listens on port $DEPLOY_APP_PORT: the app could not start there."
  DEPLOY_SWITCHED=0
  # The mark of a release that ran: pruning keeps the newest of these.
  touch "$release/.deploy-built"
  echo "The app answers with $app_code."

  step "Old releases"
  prune_releases "$base" "$DEPLOY_RELEASES_KEEP"

  echo "::endgroup::"
  echo "Released the app at $DEPLOY_REF ($short)."
}

# Runs when the release ends, also after an error (see on_exit): a release
# that was switched to but not confirmed gives way to the former one. It has
# no mark, so the next release removes it.
after_release() {
  local back=""
  [ "${DEPLOY_SWITCHED:-0}" = 1 ] || return 0
  DEPLOY_SWITCHED=0
  if [ -n "${DEPLOY_KEPT_ENTRY:-}" ]; then
    # The start file the daemon ran before this release.
    cp -p "$DEPLOY_KEPT_ENTRY" "$HOME/$DEPLOY_APP_ENTRY"
    back="the former ~/$DEPLOY_APP_ENTRY"
  fi
  if [ -n "${DEPLOY_PREVIOUS:-}" ] && [ -d "$DEPLOY_PREVIOUS" ]; then
    switch_to "$HOME/$DEPLOY_PATH" "$DEPLOY_PREVIOUS"
    back=${back:-$(basename "$DEPLOY_PREVIOUS")}
  fi
  [ -n "$back" ] || return 0
  if [ "${DEPLOY_RESTARTED:-0}" != 1 ]; then
    echo "Went back to $back."
  elif bash -c "$DEPLOY_APP_RESTART" </dev/null 9>&-; then
    echo "Went back to $back and restarted it."
  else
    echo "::warning::Went back to $back, but its restart failed too."
  fi
}

# Removes old releases in $1: unfinished, failed and rolled-back builds
# always, of the finished ones all but the newest $2. The running release
# always stays.
prune_releases() {
  local base=$1 keep=$2 current old kept=0
  current=$(readlink -m "$base/current")
  while IFS= read -r old; do
    if [ "$(readlink -f "$old")" = "$current" ] || { [ -f "$old/.deploy-built" ] && [ "$kept" -lt "$keep" ]; }; then
      kept=$((kept + 1))
      continue
    fi
    # The mark first: an interrupted removal leaves no finished-looking half.
    rm -f "$old/.deploy-built"
    rm -rf "$old"
    echo "Removed $(basename "$old")."
  done < <(find "$base/releases" -mindepth 1 -maxdepth 1 -type d | sort -r)
  echo "Kept $kept releases."
}

# Links the files of shared/ (such as .env) into the release $2.
link_shared() {
  local shared
  for shared in "$1/shared"/.[!.]* "$1/shared"/*; do
    [ -e "$shared" ] || continue
    ln -sfn "$shared" "$2/$(basename "$shared")"
    echo "Linked shared/$(basename "$shared")."
  done
}

# Points "current" in $1 at the release $2, in one step.
switch_to() {
  ln -sfn "$2" "$1/current.new"
  mv -Tf "$1/current.new" "$1/current"
}

# Whether the app answers on its port with anything below 500, within about
# 90 seconds also when it hangs, from a socket that did not listen before
# the restart ($1, from listening_sockets): a restart that returned before
# the old process ended does not count, nor an answer from a process that
# stopped listening meanwhile. Where the kernel's socket tables cannot be
# read, any answer counts. Leaves the last answer in $app_code, and
# app_old=1 when an old socket answered.
app_answers() {
  local old=$1 until=$((SECONDS + 90)) before after socket fresh
  app_code=000
  app_old=0
  while :; do
    # The last try decides the message.
    app_old=0
    before=$(listening_sockets)
    # -q first: no ~/.curlrc; no proxy from the login environment either.
    app_code=$(curl -q --noproxy '*' -s -o /dev/null -w '%{http_code}' --max-time 10 "http://127.0.0.1:$DEPLOY_APP_PORT/" || true)
    if [ "$app_code" != 000 ] && [ "$app_code" -lt 500 ]; then
      [ -r /proc/net/tcp ] || return 0
      after=$(listening_sockets)
      fresh=1
      for socket in $after; do
        if [[ " $old " == *" $socket "* ]]; then
          fresh=0
          app_old=1
        fi
      done
      if [ -n "$after" ] && [ "$after" = "$before" ] && [ "$fresh" = 1 ]; then
        return 0
      fi
    fi
    [ "$SECONDS" -lt "$until" ] || return 1
    sleep 2
  done
}

# The sockets (inodes) that take connections to 127.0.0.1 on the app's
# port: listeners on 127.0.0.1 and on every address (0.0.0.0, ::,
# ::ffff:127.0.0.1), on one line.
listening_sockets() {
  local hex
  hex=$(printf '%04X' "$DEPLOY_APP_PORT")
  awk -v port="$hex" '
    $4 == "0A" {
      split(toupper($2), local_address, ":")
      address = local_address[1]
      if (local_address[2] == port && (address ~ /^0+$/ || address == "0100007F" ||
        address == "0000000000000000FFFF00000100007F")) print $10
    }' /proc/net/tcp /proc/net/tcp6 2>/dev/null | sort -n | paste -sd ' ' - || true
}

# Whether the processes that take the proxy's connections to
# 127.0.0.1:<port> run as this user: on a shared server another user may
# hold a free port. Counted are listeners on 127.0.0.1 and on every address
# (0.0.0.0, ::, ::ffff:127.0.0.1). Where the kernel's socket tables cannot be
# read or show no such listener, it cannot tell: yes.
port_is_mine() {
  local hex owners
  hex=$(printf '%04X' "$DEPLOY_APP_PORT")
  owners=$(awk -v port="$hex" '
    $4 == "0A" {
      split(toupper($2), local_address, ":")
      address = local_address[1]
      if (local_address[2] == port && (address ~ /^0+$/ || address == "0100007F" ||
        address == "0000000000000000FFFF00000100007F")) print $8
    }' /proc/net/tcp /proc/net/tcp6 2>/dev/null | sort -u || true)
  [ -z "$owners" ] || [ "$owners" = "$(id -u)" ]
}

# Writes the file that the website's Node.js daemon starts. It runs
# "next start" in the release that "current" leads to when the daemon starts,
# on the configured port, for the local proxy only.
write_launcher() {
  local entry=$1 current=$2
  mkdir -p "$(dirname "$entry")"
  cat >"$entry.new" <<JS
// Written by helga-agentur/drupal-deploy on every release; changes are overwritten.
// Starts the release that ${current} leads to.
const fs = require('node:fs');
const path = require('node:path');
const release = fs.realpathSync('${current}');
process.chdir(release);
const next = path.join(release, 'node_modules/next/dist/bin/next');
process.argv = [process.argv[0], next, 'start', '--port', '${DEPLOY_APP_PORT}', '--hostname', '127.0.0.1'];
require(next);
JS
  mv -f "$entry.new" "$entry"
}
