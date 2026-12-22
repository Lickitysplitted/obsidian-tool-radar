#!/bin/sh
# Smoke test for the watcher image: sh docker/smoke-test.sh <image>
# Builds a derived image whose `livesync` is a stub that records its calls, then checks the
# entrypoint's first-run setup, refusals, supervision and shutdown. Prints "smoke: ok".
set -eu
IMAGE=${1:?usage: smoke-test.sh <image>}
STUB=otr-smoke-stub:$$
export MSYS_NO_PATHCONV=1   # Git Bash on Windows would rewrite /vault and /data
DATA=otr-smoke-data-$$ VAULT=otr-smoke-vault-$$

fail() { echo "smoke: FAIL: $*" >&2; exit 1; }
cleanup() { docker rm -f otr-smoke-g-$$ >/dev/null 2>&1 || true
            docker volume rm -f "$DATA" "$VAULT" >/dev/null 2>&1 || true
            docker rmi -f "$STUB" >/dev/null 2>&1 || true; }
trap cleanup EXIT

docker build -q -t "$STUB" - >/dev/null <<EOF
# syntax=docker/dockerfile:1
FROM $IMAGE
COPY --chmod=755 <<'S' /usr/local/bin/livesync
#!/bin/sh
echo "\$*" >> /data/calls
case "\$*" in
  setup*) cat > /data/passphrase
          mkdir -p /data/livesync/.livesync && echo '{}' > /data/livesync/.livesync/settings.json ;;
  *daemon) [ -e /data/daemon-fail ] && exit 3
           trap 'sleep 1; touch /data/ls-graceful; exit 0' TERM; sleep 600 & wait ;;
esac
exit 0
S
EOF

# fresh volumes, then run a shell snippet in them as root (seeding / reading results)
reset() { docker volume rm -f "$DATA" "$VAULT" >/dev/null 2>&1 || true
          in_vols "chown 1000:1000 /data /vault; $1"; }
in_vols() { docker run --rm --entrypoint sh -v "$DATA:/data" -v "$VAULT:/vault" "$STUB" -c "$1"; }
SETTINGS_ONLY='mkdir -p /data/livesync/.livesync && echo {} > /data/livesync/.livesync/settings.json && chown -R 1000:1000 /data'
SETTINGS="$SETTINGS_ONLY && touch /data/livesync/.first-pull-done && chown 1000:1000 /data/livesync/.first-pull-done"
run() { docker run --rm -v "$DATA:/data" -v "$VAULT:/vault" "$@" 2>&1; }

# A: real tools are in the real image
docker run --rm --entrypoint sh "$IMAGE" -c 'claude --version && livesync --help' >/dev/null 2>&1 \
  || fail "A: claude --version or livesync --help failed"
docker run --rm --user 1000:1000 -e HOME=/tmp --entrypoint sh "$IMAGE" -c 'claude --version && livesync --help' >/dev/null 2>&1 \
  || fail "A: claude or livesync can't run as a non-root user (file permissions)"

# A2: LiveSync never gets the Claude credentials (fake node prints the env it receives)
docker run --rm --entrypoint sh -e CLAUDE_CODE_OAUTH_TOKEN=t -e ANTHROPIC_API_KEY=k "$IMAGE" -c \
  'mkdir /tmp/f && printf "#!/bin/sh\nenv\n" > /tmp/f/node && chmod +x /tmp/f/node && PATH=/tmp/f:$PATH livesync' \
  | grep -qE 'CLAUDE_CODE_OAUTH_TOKEN|ANTHROPIC_API_KEY' && fail "A2: Claude credentials passed to LiveSync"

# B: LIVESYNC=off runs only the watcher
reset ""
out=$(run -e LIVESYNC=off "$STUB" sh -c 'echo watcher-ran') || fail "B: exit $?: $out"
echo "$out" | grep -q watcher-ran || fail "B: watcher did not run: $out"
in_vols '[ ! -e /data/calls ]' || fail "B: livesync was called"

# C: first run from a setup URI: setup, first pull, daemon; secrets don't reach the watcher
reset ""
if out=$(run -e LIVESYNC_SETUP_URI=obsidian://x -e LIVESYNC_SETUP_PASSPHRASE=pw "$STUB" \
           sh -c 'env > /data/env; sleep 3'); then fail "C: exited 0 after watcher ended"; fi
calls=$(in_vols 'cat /data/calls')
[ "$calls" = "setup obsidian://x
--vault /vault sync
--vault /vault daemon" ] || fail "C: calls were: $calls"
[ "$(in_vols 'cat /data/passphrase')" = pw ] || fail "C: passphrase not passed on stdin"
in_vols '! grep -q LIVESYNC_SETUP /data/env' || fail "C: setup vars leaked to the watcher"
in_vols '[ -e /data/livesync/.first-pull-done ]' || fail "C: first pull not recorded"

# H: settings but no recorded first pull (it failed, or setup was done by hand): pull before the daemon
reset "$SETTINGS_ONLY"
if run "$STUB" sh -c 'sleep 3' >/dev/null; then fail "H: exited 0"; fi
calls=$(in_vols 'cat /data/calls')
[ "$calls" = "--vault /vault sync
--vault /vault daemon" ] || fail "H: calls were: $calls"
in_vols '[ -e /data/livesync/.first-pull-done ]' || fail "H: first pull not recorded"

# J: symlinks planted in /data must not make the root phase chown system paths
reset "ln -s /usr/share /data/state; ln -s /usr/lib /data/livesync"
out=$(run -e LIVESYNC=off "$STUB" stat -c %u /usr/share /usr/lib) || true
[ "$(echo "$out" | tail -n 2 | tr '\n' ' ')" = "0 0 " ] || fail "J: system paths re-owned: $out"

# D: never do a first pull into a vault that already has notes
reset "echo hi > /vault/note.md"
if out=$(run -e LIVESYNC_SETUP_URI=obsidian://x "$STUB" sh -c 'echo watcher-ran'); then fail "D: exited 0"; fi
echo "$out" | grep -q refusing || fail "D: no refusal message: $out"
in_vols '[ ! -e /data/calls ]' || fail "D: livesync was called"

# E: a crashed daemon takes the container down
reset "$SETTINGS; touch /data/daemon-fail"
t=$(date +%s)
if run "$STUB" sleep 60 >/dev/null; then fail "E: exited 0"; fi
[ $(( $(date +%s) - t )) -lt 20 ] || fail "E: took too long to exit"

# F: no settings and no URI: watcher alone, with a note in the log
reset ""
out=$(run "$STUB" sh -c 'echo watcher-ran') || fail "F: exit $?: $out"
echo "$out" | grep -q 'LiveSync not configured' || fail "F: no notice: $out"
echo "$out" | grep -q watcher-ran || fail "F: watcher did not run"

# G: docker stop is prompt, and both processes get to finish their own shutdown
reset "$SETTINGS"
docker run -d --name otr-smoke-g-$$ -v "$DATA:/data" -v "$VAULT:/vault" "$STUB" \
  sh -c 'trap "sleep 1; touch /data/w-graceful; exit 0" TERM; sleep 60 & wait' >/dev/null
sleep 3
t=$(date +%s)
docker stop -t 10 otr-smoke-g-$$ >/dev/null
[ $(( $(date +%s) - t )) -lt 8 ] || fail "G: docker stop took too long"
in_vols '[ -e /data/ls-graceful ]' || fail "G: LiveSync was killed before finishing its shutdown"
in_vols '[ -e /data/w-graceful ]' || fail "G: watcher was killed before finishing its shutdown"

echo "smoke: ok"
