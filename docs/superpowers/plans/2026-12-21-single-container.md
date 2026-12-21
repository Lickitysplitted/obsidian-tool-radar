# Single Container Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** One image (watcher + Claude Code + LiveSync CLI) published to GHCR, with pinned versions bumped by Renovate PRs.

**Architecture:** The LiveSync CLI's `/app` is copied from the official image into the watcher image. A POSIX-sh entrypoint does an env-driven first-run setup, then supervises the LiveSync daemon and the watcher. A GitHub Actions workflow smoke-tests every PR and publishes on push to `main`. Renovate bumps the pinned tags.

**Tech Stack:** Docker (BuildKit), POSIX sh (dash), GitHub Actions, Renovate (Mend app).

**Spec:** `docs/superpowers/specs/2026-12-21-single-container-design.md`

## Global Constraints
- LiveSync pin: `ghcr.io/vrtmrz/livesync-cli:1.0.57-cli`, as a literal tag in a `FROM ... AS livesync` stage.
- Runtime base: `node:22-slim`. Claude Code pin: `ARG CLAUDE_CODE_VERSION=2.1.353` with `# renovate: datasource=npm depName=@anthropic-ai/claude-code` on the line above.
- Published image: `ghcr.io/lickitysplitted/obsidian-tool-radar`, tags `latest` and `sha-<short>`, linux/amd64 + linux/arm64.
- LiveSync DB and settings: `/data/livesync` (settings file `/data/livesync/.livesync/settings.json`). Vault: `/vault`.
- Env vars: `LIVESYNC` (`off` disables), `LIVESYNC_SETUP_URI`, `LIVESYNC_SETUP_PASSPHRASE`, `CLAUDE_CODE_OAUTH_TOKEN`, `ANTHROPIC_API_KEY`, `PUID`, `PGID`.
- No secrets in tracked files or the image. No private IPs, hostnames or lab names in tracked files.
- Commits: one concern each, imperative subject, body says why, repo-local identity (don't touch `user.email`). Don't push: the maintainer approves pushes.
- Docker is available on the dev machine for local testing.

## Review Focus
1. Vault already has notes but no LiveSync settings, and a setup URI is given: must refuse before `setup` or `sync` runs (could overwrite or mix in the wrong database). Covered by smoke case D.
2. LiveSync daemon crashes while the watcher is healthy: the container must exit so the restart policy recovers both, not leave a watcher with sync silently dead. Smoke case E.
3. Setup secrets leaking to the research run: `LIVESYNC_SETUP_URI`/`_PASSPHRASE` must be absent from the watcher's environment. Smoke case C.
4. Existing deployments with `vault-research.env` and no Portainer vars must keep working: the env file is optional, not removed. Task 2 `docker compose config` check.
5. `docker stop` must stop both processes promptly (tini `-g`), not hang 10 s and get SIGKILLed. Smoke case G.

---

### Task 1: Image with LiveSync, entrypoint supervisor, smoke test

**Files:**
- Modify: `docker/Dockerfile`, `docker/entrypoint.sh`
- Create: `docker/livesync` (wrapper), `docker/smoke-test.sh`

**Interfaces:**
- Produces: `docker/smoke-test.sh <image>`: exits 0 when all cases pass and prints `smoke: ok`. Used by Task 3 CI.
- Produces: in-image command `livesync <args>` = `node /opt/livesync/dist/index.cjs /data/livesync "$@"`.

- [ ] **Step 1: Write `docker/smoke-test.sh`** (POSIX sh, `set -eu`). It builds a derived stub image from stdin (`FROM $1`, replaces `/usr/local/bin/livesync` with a stub). The stub appends `$*` to `/data/calls`. On `setup` it writes stdin to `/data/passphrase` and creates the settings file. On `sync` it exits 0. On `daemon` it sleeps, or exits 3 at once if `/data/daemon-fail` exists. Use named volumes seeded with `--entrypoint sh` and `chown -R 1000:1000`, removed on exit (trap). Cases:
  - A: the real image runs `claude --version` and `livesync --help`, both exit 0.
  - B: `LIVESYNC=off`, CMD `sh -c 'echo watcher-ran'`: output contains `watcher-ran`, and `/data/calls` doesn't exist.
  - C: empty vault, `LIVESYNC_SETUP_URI=obsidian://x`, `LIVESYNC_SETUP_PASSPHRASE=pw`, CMD `sh -c 'env > /data/env; sleep 3'`: `calls` has the lines `setup obsidian://x`, `--vault /vault sync`, `--vault /vault daemon` in order. `/data/passphrase` is `pw`. `/data/env` has no `LIVESYNC_SETUP`. The container exits non-zero after the CMD ends.
  - D: vault has `note.md`, no settings, URI set: exits non-zero, logs contain `refusing`, and `calls` doesn't exist.
  - E: settings exist, `daemon-fail` set, CMD `sleep 60`: the container exits non-zero in under 20 s.
  - F: no settings, no URI, `LIVESYNC` unset, CMD `sh -c 'echo watcher-ran'`: output has `LiveSync not configured` and `watcher-ran`.
  - G: settings exist, CMD `sleep 60`, run detached: `docker stop -t 10` returns in under 8 s.

- [ ] **Step 2: Run it against the current image, confirm it fails**
  Run: `docker build -f docker/Dockerfile -t otr:test . && sh docker/smoke-test.sh otr:test`
  Expected: FAIL at case A (`livesync: not found`).

- [ ] **Step 3: Update `docker/Dockerfile`** following the Global Constraints. Keep `tini gosu python3 ca-certificates`, `DISABLE_AUTOUPDATER=1` and the existing env. Add `COPY --from=livesync /app /opt/livesync` and install `docker/livesync` at `/usr/local/bin/livesync` with mode 755. Change the entrypoint to `["tini", "-g", "--", "entrypoint"]`. Drop the `claude --version` line from the npm install `RUN` if it gets in the way; case A covers it.

- [ ] **Step 4: Rewrite `docker/entrypoint.sh`** (POSIX sh, `set -e`):
  - Root pass: the existing `/data` and `$STATE_DIR` chown and the `/vault` writability check, plus `mkdir -p /data/livesync` and chown. Then `exec gosu "$PUID:$PGID" "$0" "$@"`.
  - Unprivileged pass: settings exist → mode `run`. If not, and the URI is set → check the vault is empty, ignoring dot paths (`find /vault -mindepth 1 -name '.*' -prune -o -print`). If it isn't empty: log `entrypoint: refusing first LiveSync pull: /vault has notes but LiveSync has no settings. Start from an empty vault folder.` and exit 1. Otherwise run `printf '%s\n' "$LIVESYNC_SETUP_PASSPHRASE" | livesync setup "$LIVESYNC_SETUP_URI"` and `livesync --vault /vault sync`, then mode `run`. No settings and no URI → log `entrypoint: LiveSync not configured; running the watcher only.` `LIVESYNC=off` → skip all of this.
  - `unset LIVESYNC_SETUP_URI LIVESYNC_SETUP_PASSPHRASE`.
  - Watcher only: `exec "$@"`. Run mode: start `livesync --vault /vault daemon &` and `"$@" &`, then loop `while kill -0 "$ls" && kill -0 "$w"; do sleep 2; done`. Then kill both, `wait`, log which process exited, and `exit 1`.

- [ ] **Step 5: Run the smoke test**
  Run: `docker build -f docker/Dockerfile -t otr:test . && sh docker/smoke-test.sh otr:test`
  Expected: `smoke: ok`.

- [ ] **Step 6: Commit** `docker/` with the subject `Bundle the LiveSync CLI into the watcher image`. The body says one container, versions pinned for Renovate, env-driven setup for Portainer-only hosts.

### Task 2: Compose and env templates

**Files:**
- Modify: `compose.yaml`, `.env.example`, `vault-research.env.example`
- Delete: `compose.livesync-build.yaml`

**Interfaces:**
- Consumes: the env var names and the image name from Global Constraints.

- [ ] **Step 1: Edit `compose.yaml`**: a single `watcher` service with `image: ghcr.io/lickitysplitted/obsidian-tool-radar:latest`, keeping the `build:` block (drop the `args`, so the Dockerfile pins apply). Set `env_file` `vault-research.env` to `required: false`. Add an `environment:` pass-through using `${VAR:-}` for the five secret or switch vars, plus `PUID`/`PGID`. Remove the `livesync` service and update the header comment.
- [ ] **Step 2: Edit `.env.example`**: remove `CLAUDE_CODE_VERSION` and the `LIVESYNC_*` block. Add commented `LIVESYNC_SETUP_URI=` and `LIVESYNC_SETUP_PASSPHRASE=`, marked as secret first-run settings that can be removed after the first start. In `vault-research.env.example`, add `# LIVESYNC=on`.
- [ ] **Step 3: Delete `compose.livesync-build.yaml`.**
- [ ] **Step 4: Verify**
  Run: `cp .env.example .env.tmp && VAULT_DIR=/tmp/v docker compose --env-file .env.tmp config >/dev/null && echo ok; rm .env.tmp`. Run it with no `vault-research.env` present.
  Expected: `ok`.
- [ ] **Step 5: Commit** with the subject `Run LiveSync inside the watcher service`. The body says the separate profile is replaced and the env file is optional so Portainer env vars work.

### Task 3: CI and Renovate

**Files:**
- Create: `.github/workflows/image.yml`, `renovate.json`

**Interfaces:**
- Consumes: `docker/smoke-test.sh <image>` (Task 1).

- [ ] **Step 1: Write `.github/workflows/image.yml`**, triggered on `pull_request` and on `push` to `main`, with `permissions: contents: read, packages: write`:
  - Job `test`: checkout, run `python3 test_vault_research_watcher.py`, use buildx to build amd64 with `load: true` as tag `otr:test`, then `sh docker/smoke-test.sh otr:test`.
  - Job `publish`: needs `test`, only on push to `main`. QEMU and buildx, log in to `ghcr.io` with `GITHUB_TOKEN`, then build and push `linux/amd64,linux/arm64` with tags `latest` and `sha-${GITHUB_SHA::7}`.
  - Use `docker/*-action` and `actions/checkout` at current major versions.
- [ ] **Step 2: Write `renovate.json`**: `extends: ["config:recommended", "customManagers:dockerfileVersions"]`, and `packageRules`:
  - Disable `major` for `matchDatasources: ["docker"]`, `matchPackageNames: ["node"]`.
  - `@anthropic-ai/claude-code`: `schedule: ["before 6am on monday"]`.
  - `ghcr.io/vrtmrz/livesync-cli`: no schedule, and `prBodyNotes` reminding the maintainer to merge it with the Obsidian plugin update.
- [ ] **Step 3: Verify**
  - Run `npx --yes --package renovate -- renovate-config-validator` and expect `Config validated successfully`. That command downloads the package: ask the maintainer first; skip if declined.
  - Run `python3 -c "import yaml"` and, if PyYAML is available, parse the workflow. Otherwise review the file by eye; CI proves it on the first PR.
- [ ] **Step 4: Commit** with the subject `Build, smoke-test and publish the image; let Renovate bump pins`.

### Task 4: Docs

**Files:**
- Modify: `docs/docker.md`, `README.md` (Install table, Docker quick start, Files table, Tuning table, Notes), `docs/livesync-cli-settings.md` (point Docker users at the env-driven setup)

- [ ] **Step 1: Rewrite `docs/docker.md`**:
  - The new diagram, with one container.
  - The setup checklist: the Portainer env vars path and the plain-compose path.
  - The first-run behaviour, including the refuse-on-non-empty-vault rule, and removing the setup vars afterwards.
  - Updating through Renovate PRs: merge the LiveSync PR with the plugin update, and `-patchN-cli` tags aren't followed.
  - The Renovate install steps (github.com/apps/renovate, Only select repositories, close any "Configure Renovate" PR).
  - GHCR package visibility.
  - A troubleshooting row for `refusing first LiveSync pull` and one for the daemon exit-1 "many files missing" case.
  - Drop the ARM64 build section.
- [ ] **Step 2: Update `README.md`**: add `LIVESYNC`, `LIVESYNC_SETUP_URI` and `LIVESYNC_SETUP_PASSPHRASE` to the Tuning table, and point the quick start at the published image.
- [ ] **Step 3: Verify** that `grep -rn "compose.livesync-build\|--profile livesync\|LIVESYNC_TAG\|LIVESYNC_REF" README.md docs` prints nothing.
- [ ] **Step 4: Commit** with the subject `Document the single-container setup and Renovate updates`. Also update the Layout line in the untracked local `CLAUDE.md`, without committing it.
