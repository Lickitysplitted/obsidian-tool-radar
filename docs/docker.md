# Docker option

One container runs the research watcher with Claude Code and the deepscope skill built in, plus an optional Self-hosted LiveSync headless CLI daemon, so the vault stays synced with no Obsidian app on the server. The image is published as `ghcr.io/lickitysplitted/obsidian-tool-radar` for amd64 and arm64.

```
host: VAULT_DIR ──bind mount──▶ /vault ◀── watcher (Python + Claude Code)  ┐ one container,
                                /vault ◀── LiveSync daemon (optional)       ┘ both run as PUID:PGID
      volume watcher-data ────▶ /data   research state, Claude Code config,
                                        LiveSync database + .livesync/settings.json (/data/livesync)
```

If either process stops, the container exits and `restart: unless-stopped` starts both again.

## Settings (all gitignored, or kept in your container manager)

| Variable | Where | Purpose |
|---|---|---|
| `VAULT_DIR`, `PUID`, `PGID` | `.env` | Vault folder on the host and its owner (`id -u`, `id -g`) |
| `CLAUDE_CODE_OAUTH_TOKEN` or `ANTHROPIC_API_KEY` | `vault-research.env` or `.env` (secret) | Claude auth: run `claude setup-token` on any machine with a browser |
| `LIVESYNC_SETUP_URI`, `LIVESYNC_SETUP_PASSPHRASE` | `.env` (secret, first run only) | LiveSync setup URI copied from a synced device, and its passphrase |
| `LIVESYNC` | `.env` | `off` = no LiveSync (vault synced some other way). Default `on` |

Leave `VAULT_PATH`, `STATE_DIR` and `DEEPSCOPE_DIR` unset; the image sets them. Compose passes `.env` and `vault-research.env` into the container. Don't add an `environment:` block for these variables, because it would override the files. In Portainer, enter them as stack environment variables, and either use `env_file: stack.env` or list each one as `VAR: ${VAR}` in your own compose.

`<vault>/Lab Profile.md` (from `templates/Lab Profile.example.md`) and `<vault>/Research Queue.md` go in the vault root.

## Setup checklist

- [ ] **1. Configure:**
  ```bash
  cp .env.example .env                              # set VAULT_DIR, PUID, PGID
  cp vault-research.env.example vault-research.env  # set CLAUDE_CODE_OAUTH_TOKEN or ANTHROPIC_API_KEY
  chmod 600 .env vault-research.env
  ```
  The container refuses to start if `PUID:PGID` can't write to the vault.
- [ ] **2. LiveSync (optional).** Back up your CouchDB database first (CouchDB `_replicate` into a new database). In Obsidian, on a device that already syncs, copy the setup URI. Set `LIVESYNC_SETUP_URI` and `LIVESYNC_SETUP_PASSPHRASE` in `.env`, and point `VAULT_DIR` at an **empty** folder. If you don't use LiveSync, set `LIVESYNC=off` or leave both unset.
- [ ] **3. Start:**
  ```bash
  docker compose up -d
  docker compose logs -f watcher
  ```
  On the first start the container imports the setup URI, pulls the whole vault, and then starts the daemon. Once `/data/livesync/.livesync/settings.json` exists, the setup variables are ignored, so remove them from `.env`.
- [ ] **4. Create `Lab Profile.md` and `Research Queue.md`** in the vault root, if the pull didn't bring them. Add a line to the queue and watch for ⏳, then ✅. The first log lines confirm that deepscope and the lab profile were loaded.

**First-run rules:** the container never does a first pull into a vault folder that already has notes (dot folders like `.obsidian` don't count). If the first pull fails part-way, the next start retries it before the daemon runs. The setup URI and passphrase are removed from the environment before the watcher starts. LiveSync never gets the Claude credentials.

### Running other LiveSync commands

The CLI allows only one process per database, so commands like `unlock-remote` or `mark-resolved` can't run next to the daemon. Run them with the daemon stopped, as the container user:
```bash
docker compose stop watcher
docker compose run --rm --user "$PUID:$PGID" --entrypoint livesync watcher unlock-remote
docker compose start watcher
```
In Portainer, set `LIVESYNC=off` and redeploy. Then open the container console as user `PUID:PGID`, run `livesync unlock-remote`, set `LIVESYNC` back to `on`, and redeploy again. See [livesync-cli-settings.md](livesync-cli-settings.md) for the messages you may hit.

**Redo a bad setup** (wrong URI or database): with LiveSync stopped as above, run `rm -rf /data/livesync` in the container, then start again with the setup variables set and an empty vault folder. This leaves research history and Claude config alone.

### Upgrading from the two-service layout

Older versions ran LiveSync as a separate `livesync` service with its database in `LIVESYNC_DB_DIR` (`./livesync-db`). The single container doesn't read that folder:
1. Remove the old service: `docker compose up -d --remove-orphans`. Otherwise, the old `livesync` container keeps running beside the new one.
2. Set it up fresh: move the old vault folder aside, point `VAULT_DIR` at an empty folder, and follow step 2 of the checklist. Your notes come back from CouchDB. Delete the old vault folder and `./livesync-db` once everything is synced.

## Updating

The image pins its versions in `docker/Dockerfile`: the LiveSync CLI image, Claude Code and the Node base image. [Renovate](https://docs.renovatebot.com/) opens a PR for each new upstream release. CI builds and smoke-tests every PR. Merging to `main` publishes a new image, and then you pull it: `docker compose pull && docker compose up -d`, or redeploy the stack in Portainer.

- **LiveSync:** merge its PR when your Obsidian devices move to the same plugin version, so the CLI and the plugin don't drift apart. CLI-only patch tags (`-patchN-cli`) aren't followed automatically; bump those by hand if you need one.
- **Claude Code:** PRs come weekly. Auto-update is disabled inside the container.
- **Node:** major versions are held back, because the LiveSync CLI's native modules are built for Node 22.

**Image tags:**

| Tag | Moves? | Use it for |
|---|---|---|
| `latest` | Every merge to `main` | Always running the newest build |
| `X.Y.Z` (e.g. `1.0.0`) | Never | Pinning a stack to a known release |
| `X.Y` | With each `X.Y.*` release | Getting patch releases without editing the stack |
| `sha-<commit>` | Never | Running exactly one commit |

A release comes from a git tag on `main`: `git tag v1.0.1 && git push origin v1.0.1`. CI tests that commit and publishes `1.0.1` and `1.0`. Bump the patch number for dependency updates and fixes, the minor number for new behaviour, and the major number when your settings or volumes need changes.

**Enable Renovate on your fork** (one time):
1. Open https://github.com/apps/renovate and click **Install**.
2. Choose your account, then **Only select repositories**, and pick the repository.
3. Click **Install**. `renovate.json` is already in the repo. If Renovate opens a "Configure Renovate" PR anyway, close it.

Renovate then opens a **Dependency Dashboard** issue that lists what it tracks. A fork publishes to its own `ghcr.io/<owner>/obsidian-tool-radar` once its Actions run. Make the package public in the package settings, or log in to GHCR on the host.

## Troubleshooting

| Symptom | Fix |
|---|---|
| `entrypoint: /vault is not writable by …` | Set `PUID`/`PGID` in `.env` to the vault folder's owner |
| `entrypoint: refusing first LiveSync pull` | `/vault` has notes but no LiveSync settings exist yet. Point `VAULT_DIR` at an empty folder for the first pull |
| `entrypoint: LiveSync exited; stopping the watcher` on every start | Check the LiveSync lines above it. If the daemon stops because many files are missing from the vault, read the LiveSync CLI README section "Start-up stops because many files are missing" before overriding it |
| `claude reported: Not logged in` | No token or key reached the container, or the token expired; run `claude setup-token` again |
| Lines stay plain, nothing happens | The watcher waits 20s after the last edit; check `docker compose logs watcher` |
| LiveSync `Configuration Mismatch` / `Remote database is locked` | See [livesync-cli-settings.md](livesync-cli-settings.md) |
| Reset everything (research history, Claude config, LiveSync database) | `docker compose down && docker volume rm <project>_watcher-data` |
