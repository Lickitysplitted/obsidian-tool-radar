#!/bin/sh
# 1. As root: fix ownership, check the vault is writable, then re-run this script as PUID:PGID.
# 2. First run: import LiveSync settings from LIVESYNC_SETUP_URI and pull the vault.
# 3. Run the LiveSync daemon next to the watcher; if either stops, stop both so Docker restarts them.
set -e
SETTINGS=/data/livesync/.livesync/settings.json
PULLED=/data/livesync/.first-pull-done   # written only after the first full pull succeeds

if [ "$(id -u)" = "0" ]; then
  # Only /data itself is touched as root: anything inside it is writable by PUID, and a planted
  # symlink there would make a root chown follow it. Subfolders are created after dropping root.
  mkdir -p /data
  chown "$PUID:$PGID" /data
  if [ ! -w /vault ] || ! gosu "$PUID:$PGID" test -w /vault; then
    echo "entrypoint: /vault is not writable by $PUID:$PGID. Set PUID/PGID to the owner of your vault folder (id -u / id -g)." >&2
    exit 1
  fi
  exec gosu "$PUID:$PGID" "$0" "$@"
fi
mkdir -p "$STATE_DIR" /data/livesync

run_livesync=no
if [ "${LIVESYNC:-on}" != "off" ]; then
  if [ -f "$SETTINGS" ]; then
    run_livesync=yes
  elif [ -n "${LIVESYNC_SETUP_URI:-}" ]; then
    # Never mix a database into a vault that already has notes (dot folders like .obsidian don't count).
    if [ -n "$(find /vault -mindepth 1 -name '.*' -prune -o -print | head -n 1)" ]; then
      echo "entrypoint: refusing first LiveSync pull: /vault has notes but LiveSync has no settings. Start from an empty vault folder." >&2
      exit 1
    fi
    echo "entrypoint: importing LiveSync settings and pulling the vault (first run)"
    printf '%s\n' "${LIVESYNC_SETUP_PASSPHRASE:-}" | livesync setup "$LIVESYNC_SETUP_URI"
    run_livesync=yes
  else
    echo "entrypoint: LiveSync not configured; running the watcher only."
  fi
fi
# Settings without a recorded pull: the first pull failed part-way, or setup was done by hand.
if [ "$run_livesync" = yes ] && [ ! -e "$PULLED" ]; then
  echo "entrypoint: running the first full LiveSync pull"
  livesync --vault /vault sync
  touch "$PULLED"
fi
# The research run must never see sync credentials.
unset LIVESYNC_SETUP_URI LIVESYNC_SETUP_PASSPHRASE

[ "$run_livesync" = yes ] || exec "$@"

livesync --vault /vault daemon &
ls_pid=$!
"$@" &
w_pid=$!
# Without this, the shell dies on SIGTERM, tini exits and the kernel kills both children
# mid-shutdown. Wait for them so LiveSync can push in-flight changes.
trap 'kill -TERM "$ls_pid" "$w_pid" 2>/dev/null; wait; exit 143' TERM INT
# ponytail: 2 s poll because dash has no `wait -n`; worst case a dead process is noticed 2 s late
while kill -0 "$ls_pid" 2>/dev/null && kill -0 "$w_pid" 2>/dev/null; do sleep 2; done
if kill -0 "$ls_pid" 2>/dev/null; then echo "entrypoint: watcher exited; stopping LiveSync" >&2
else echo "entrypoint: LiveSync exited; stopping the watcher" >&2; fi
kill "$ls_pid" "$w_pid" 2>/dev/null || true
wait || true
exit 1
