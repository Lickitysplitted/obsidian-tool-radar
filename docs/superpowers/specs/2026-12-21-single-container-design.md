# Single container with pinned, PR-driven updates

## Why
The Obsidian LiveSync plugin keeps updating on the user's devices. A headless LiveSync CLI that drifts away
from it risks sync failing (LiveSync refuses incompatible chunk formats or mismatched settings) or worse.
The user wants one container (watcher + Claude Code + LiveSync CLI), with upstream bumps arriving as
reviewable PRs instead of a floating `latest`.

## Goals / non-goals
- Goal: one image, published to GHCR, that a Portainer stack can pull. The stack compose itself is written
  later in the user's separate Config repo; secrets are entered in Portainer.
- Goal: Renovate opens PRs for the LiveSync CLI, Claude Code and the Node base image.
- Non-goal: the Config compose, the Portainer deploy, automatic merging.
- Anti-goal: anything that needs `docker` commands on the host to set up (the lab host is Portainer-only).
- Anti-goal: secrets in tracked files or in the image.

## Approaches considered
1. Follow `latest` + scheduled re-pull: simplest, but unreviewed and drifts ahead of devices. Rejected.
2. Read device versions from CouchDB and match them: exact, but needs new code and image control. Rejected.
3. **Pinned versions + Renovate PRs + publish on merge (chosen).** The user merges the LiveSync PR when their
   Obsidian plugin updates, so versions move together and every bump is reviewed.
- Renovate over Dependabot: Dependabot can't update the Claude Code npm version in a Dockerfile `ARG`.
- Publish to GHCR over host rebuild: the user's Config stacks all use `image:` (no `build:`), so the
  stack needs a pullable image. (My call, from that fact.)

## Design
**Dockerfile** (`docker/Dockerfile`)
- `FROM ghcr.io/vrtmrz/livesync-cli:1.0.57-cli AS livesync` (literal tag so Renovate can bump it), then
  `FROM node:22-slim` (upstream's own runtime base, so its prebuilt native modules match) and
  `COPY --from=livesync /app /opt/livesync`.
- `ARG CLAUDE_CODE_VERSION=<current version>` with a `# renovate: datasource=npm depName=@anthropic-ai/claude-code`
  comment. No `latest` default.
- `/usr/local/bin/livesync` wrapper: `node /opt/livesync/dist/index.cjs /data/livesync "$@"`.

**Entrypoint** (`docker/entrypoint.sh`, POSIX sh)
- As root: permission checks as today, then drop to `PUID:PGID` with `gosu` for everything below.
- `LIVESYNC=off` skips LiveSync entirely (vault synced some other way). Default: on if settings exist or
  a setup URI is given; otherwise the watcher runs alone and logs that LiveSync isn't configured.
- First run, no `/data/livesync/.livesync/settings.json` and `LIVESYNC_SETUP_URI` set:
  `printf '%s\n' "$LIVESYNC_SETUP_PASSPHRASE" | livesync setup "$LIVESYNC_SETUP_URI"`, then one
  `livesync --vault /vault sync` (first pull). Refuse the first pull if `/vault` has notes but no settings
  existed (protects an existing vault from a wrong database).
- `unset LIVESYNC_SETUP_URI LIVESYNC_SETUP_PASSPHRASE` before starting either long-running process.
- Start `livesync --vault /vault daemon` and the watcher in the background; poll with `kill -0` (dash has
  no `wait -n`). When either exits, TERM the other and exit non-zero so `restart: unless-stopped` restarts
  both. `tini -g` forwards SIGTERM to the whole group.

**Compose** (`compose.yaml`, the example for people not using Portainer)
- One `watcher` service using `image: ghcr.io/lickitysplitted/obsidian-tool-radar:latest`, with `build:`
  kept for local builds. `vault-research.env` becomes `required: false`; `environment:` passes through
  `CLAUDE_CODE_OAUTH_TOKEN`, `ANTHROPIC_API_KEY`, `LIVESYNC_SETUP_URI`, `LIVESYNC_SETUP_PASSPHRASE`, `LIVESYNC`.
- Delete the `livesync` profile service, `compose.livesync-build.yaml` and the `LIVESYNC_*` entries in
  `.env.example`. LiveSync's DB/settings live in the existing `watcher-data` volume (`/data/livesync`).

**CI** (`.github/workflows/image.yml`)
- On `pull_request`: build amd64, then run `claude --version`, `livesync --help` and
  `python3 test_vault_research_watcher.py` inside the image. Renovate PRs get this check before merge.
- On push to `main`: build amd64 + arm64, push `ghcr.io/lickitysplitted/obsidian-tool-radar` tagged
  `latest` and `sha-<short>`. Uses `GITHUB_TOKEN` with `packages: write`; no other secrets.

**Renovate** (`renovate.json`)
- Dockerfile manager (handles `FROM ... AS livesync` and `node:22-slim`), plus a regex custom manager for
  the `# renovate:` ARG comment.
- Disallow Node major bumps (copied native modules are built for Node 22). Claude Code on a weekly
  schedule (it releases often); LiveSync unscheduled so it can be merged alongside the plugin.
- `-patchN-cli` tags won't be followed automatically; mention this in the docs.

**Docs**: rewrite `docs/docker.md` (single container, env-driven setup, Portainer env vars, updating via
Renovate PRs); update README's Docker rows, the Tuning table (`LIVESYNC`, setup vars) and `.env.example`.

## Security notes
- CouchDB credentials and the E2EE passphrase now live in the same container and UID as the web-enabled
  research run. That run has `--tools "WebSearch,WebFetch"` and `--disallowedTools "mcp__*"`, so it has no
  file or shell access. The setup URI and passphrase are unset before the watcher starts.
- The OAuth token is visible in `docker inspect` like any env var. Accepted (single-user host).

## Left to the builder / blocked on the user
- The user installs the Mend Renovate GitHub app and approves the push; CI and GHCR publishing can't be
  verified before then. The first published package may need its visibility set to public in GitHub.
- A local `docker build` + container smoke test on this PC before pushing, if Docker is available.
