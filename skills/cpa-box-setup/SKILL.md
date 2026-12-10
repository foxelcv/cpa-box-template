---
name: cpa-box-setup
description: PRIMARY ENTRY POINT. Deploy CLIProxyAPI (CPA) on a Grok Bot box from the cpa-box-template repo - CPA and its management panel built from the foxelcv forks, four plugins (all built from the foxelcv forks' source), watchdogs and boot autostart, Cloudflare named tunnel, Tailscale with SSH, and optionally a daily encrypted backup to Cloudflare R2. Asks for each secret through a masked secret card, then self-checks.
---

# cpa-box-setup

Repo: `https://github.com/foxelcv/cpa-box-template` (a GitHub template; a copy of it works the same).
Default = **CPA + Tailscale** (with the Cloudflare tunnel). The R2 backup is **optional**: only when the user asks for it.

## Rules
1. **Secrets only through a masked secret card** (SendToUser `type: secret-request`), which saves the value as an env var
   for this bot. Never ask for a secret in plain chat, never echo, log or paste one back. If the user pastes one in chat,
   use it but tell them to rotate it afterwards.
2. **Persistence:** on a Grok Bot box only `/home/box` survives a reset. Everything lives under `$HOME`; apt packages and
   swap are re-ensured by `~/boot-services.sh` on every start. Never move files to `/opt`, `/etc`, `/workspace`.
3. Wrap anything that can hang in `timeout`. Never overwrite an existing `config.yaml`, `secrets/`, `auths/` or Tailscale state.
4. Never print: `~/cli-proxy-api/secrets/*`, `~/cli-proxy-api/auths/*`, `config.yaml` key lines,
   `~/cli-proxy-api/cloudflared/*.json`, `~/tailscale/authkey`, `~/tailscale/tailscaled.state`.
5. The build takes a while (Go toolchain + CPA + three plugins + the panel: about 5-15 minutes on a fresh box). Run it
   in the background (`block_until_ms: 0`) and keep the user posted at milestones.

## 1. Ask (one short message, then the cards)
| Ask | Goes to |
|---|---|
| Public hostname for CPA, e.g. `api.example.com` (its zone must be in their Cloudflare account) | `CF_HOSTNAME` |
| Tailnet device name (default `cpa-<hostname slug>`; must not already exist in the tailnet) | `TS_HOSTNAME` |
| Want the daily encrypted R2 backup? (default no) | `--with-backup` |
| Want the keepalive alert webhook? (default yes) Which monitoring-service account email is this box? | step 4 |

Then the secret card(s):
- `TS_AUTHKEY`: a Tailscale auth key (admin console, Settings, Keys; reusable recommended so a reset can re-join).
- Only with backup: `R2_ACCESS_KEY_ID`, `R2_SECRET_ACCESS_KEY` (a Cloudflare R2 API token with Object Read & Write on
  the bucket) and ask in chat for the S3 endpoint `https://<account-id>.r2.cloudflarestorage.com` and the bucket name
  (default `cpa-backups`; the user creates it in the Cloudflare dashboard). Plus the **public** key file
  `cpa-backup-public.asc`: the user makes it on their own PC with `windows/new-backup-key.ps1` and uploads that one file
  to the chat. The private key and its passphrase never come to the box.

## 2. Install
```bash
timeout 120 git clone https://github.com/foxelcv/cpa-box-template.git ~/cpa-box-template || timeout 60 git -C ~/cpa-box-template pull --ff-only
cd ~/cpa-box-template
CF_HOSTNAME=<host> TS_HOSTNAME=<name> TS_AUTHKEY="$TS_AUTHKEY" ./install.sh            # default
# with backup:
CF_HOSTNAME=<host> TS_HOSTNAME=<name> TS_AUTHKEY="$TS_AUTHKEY" \
  R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" \
  R2_ENDPOINT=https://<account-id>.r2.cloudflarestorage.com R2_BUCKET=cpa-backups \
  ./install.sh --with-backup /path/to/cpa-backup-public.asc
```
Skip flags only if the user asks: `--no-tunnel --no-tailscale --no-plugins`.

**Per-site names must be unique** across the Cloudflare account, the tailnet and the R2 bucket. Leave `CF_TUNNEL`,
`TS_HOSTNAME` and `R2_PREFIX` empty and they are derived from `CF_HOSTNAME` (`cc.example.com` -> tunnel and device
`cpa-cc-example-com`, backup folder `cc-example-com/`); install.sh writes them into box.env and prints them. Before
`cf-setup.sh setup`, check `grep -E '^(CF_TUNNEL|TS_HOSTNAME|R2_PREFIX)=' ~/.config/cpa-box/box.env`, and never edit
box.env with a hand-written sed (values sit next to `#` comments). cf-setup.sh refuses a tunnel another box is
running and a hostname whose DNS already points elsewhere; setup-backup.sh refuses a folder another box already
fills. Use the override variables (`CF_TUNNEL_REUSE=1`, `CF_DNS_OVERWRITE=1`, `R2_PREFIX_REUSE=1`) only when this box
takes over that very site (migration with the old box stopped) and the user agreed. In the keepalive webhook setup,
name the vnckeep notification profile after this site too (`Grok Bot (<TS_HOSTNAME> / <CF_HOSTNAME>)`).

What `install.sh` does, in order:
1. `~/.config/cpa-box/box.env` from `box/box.env.example`, apt deps, Tailscale static binaries in `~/tailscale`, boot hook.
2. CPA built from `foxelcv/CLIProxyAPI@dev` (Go version from go.mod, installed into `~/.local/go`), management panel built
   from `foxelcv/Cli-Proxy-API-Management-Center@dev` with bun into `~/cli-proxy-api/static/management.html`.
3. `config.yaml` + generated `secrets/client-api-key` and `secrets/management-secret`.
4. CPA watchdog (runs CPA and cloudflared, restarts them, handles VM pause/resume).
5. Plugins: `cpa-key-billing`, `claude-keep-rolling`, `claude-cache-keepalive` and `usage-dashboard-zduu` (fork of
   zduu/cpa-usage-plugin) all built from the foxelcv forks (dev); all enabled. Never install Lamplighter, and never
   "update" these plugins from the plugin store (that replaces them with upstream builds).
6. Cloudflare: if not authorized yet it prints a `https://dash.cloudflare.com/argotunnel?...` URL.
7. Tailscale up with SSH (`TS_SSH=1`) and `tailscale serve` of port 8317 on the tailnet.
8. Optional backup: rclone into `~/cli-proxy-api/bin`, credentials into `secrets/r2-backup.env`, public key imported,
   scheduler started, one test backup.
9. `boot-services.sh` (swap, watchdogs, scheduler) and `selfcheck.sh`.

## 3. Finish
1. **Cloudflare authorization:** send the user the printed URL as a link ("open it, log in, pick the zone of
   `<host>`, click Authorize"). When they say done: `timeout 400 ~/cli-proxy-api/cf-setup.sh setup` (creates or reuses
   tunnel `cpa`, routes DNS, starts it). Check `curl -s -o /dev/null -w '%{http_code}' https://<host>/` answers.
2. **Self-check:** `~/cpa-box-bin/selfcheck.sh` (add `--no-backup` without backup, plus the same `--no-*` flags) until
   `SELFCHECK: PASS`; fix each FAIL line and re-run.
3. **Claude accounts (if wanted):** `~/cli-proxy-api/claude-login.sh start`, open the URL in the box browser,
   `claude-login.sh status` = LOGGED_IN. Or upload auth JSON files in the management panel.
4. **Report:** public URL `https://<host>/`, panel `https://<host>/management.html`, tailnet
   `http://<TS_HOSTNAME>:8317` and `ssh <user>@<TS_HOSTNAME>`, where the client key is
   (`~/cli-proxy-api/secrets/client-api-key`, show it only if asked), the management secret file, the selfcheck summary,
   and with backup: the first archive name and that restores happen on their PC with `windows/download-cpa-backup.cmd`.

## Restore onto a new box (disaster recovery)
Use when a site's box is gone and its data has to come back from an R2 backup. Which site and which backup to use is
decided by the user at that time; ask if it is not clear. Code always comes from git; only data comes from the backup.
1. **Install without a new tunnel:** step 2 above with the site's `CF_HOSTNAME`, a new or the old `TS_HOSTNAME`, and
   `--no-tunnel` (the tunnel credentials come from the backup; do not run `cf-setup.sh login`). No backup yet.
   To rebuild the exact code that was running, set `CPA_SOURCE_REF` / `PLUGIN_*_REF` / `PANEL_REF` in box.env from the
   backup's `VERSIONS` (`cpa_version` ends in `-g<commit>`) and re-run `install.sh` or `install-plugins.sh`; otherwise dev.
2. **Decrypt on the owner's PC** (the private key never comes to the box): in the `windows/` folder
   `download-cpa-backup.ps1 [-Prefix <site>/] [-Name cpa-YYYYMMDD-HHMM.tar.gz.gpg]`, then
   `verify-cpa-backup.ps1 -File <that file> -KeepTo <folder>`; pack `<folder>\cpa-data` as a `.tar.gz` and get it to the
   box (upload in chat, or scp/`tailscale file cp` over the tailnet). It contains credentials: delete the plain copies on
   the PC and the box after the restore.
3. **Restore, tunnel off first:** `~/cpa-box-bin/restore.sh <file.tar.gz> --no-tunnel --yes`. It checks the manifest,
   saves the current data to `~/backup/pre-restore-*`, puts the data back, starts CPA and runs selfcheck. Check: keys
   work (`/v1/models` with a client key), credentials listed in the panel, key-billing keys and usage present.
4. **Switch traffic:** make sure the old box is really down (two connectors on one tunnel both take traffic), then
   `rm ~/cli-proxy-api/.tunnel-disabled` (the watchdog starts cloudflared within a minute) and check
   `https://<host>/` answers. DNS does not change.
5. **Backup again:** set the site's `R2_PREFIX` in box.env, then `setup-backup.sh <public.asc> --now` as in step 2.
   Tailscale needs a new auth key (its state is not in the backup).

Drill only: after checking, stop CPA on the drill box (`touch ~/cli-proxy-api/.maintenance && ~/cli-proxy-api/stop-all.sh`); two boxes refreshing the same OAuth credentials will knock out the live box's tokens. Delete the decrypted copies afterwards.

## Boot autostart (how it works, no action needed)
A Grok Bot box has no systemd/cron and XDG autostart does not fire. The chain is: bot wakes, first agent Shell runs
`bash -ilc`, `~/.profile`/`~/.bashrc` contain the marked `cpa-box boot hook` block, which launches `~/boot-services.sh`
(waits for the home restore, re-ensures apt packages + swap, then starts the CPA watchdog, the backup scheduler and
Tailscale `ensure-up.sh` + its watchdog; the CPA and Tailscale watchdogs relaunch each other). Missing binaries after a
reset are rebuilt by `~/cpa-bootstrap.sh`. Check the hook: `~/cpa-box-bin/install-hooks.sh --check`.
Optional extra: a Grok Bot routine `@every 10m` whose prompt is "run `bash ~/boot-services.sh`; reply only on error".

## 4. Keepalive alert webhook (part of setup unless the user says no)
Follow `routines/keepalive-alert/README.md`. In short:
1. Find which monitoring-service account (login email) belongs to this box: ask the user, or read the site mapping table
   in the user's local ops docs on their PC.
2. **This box's own bot** creates the webhook routine `保活告警 webhook (<CF_HOSTNAME>)` with `routines/keepalive-alert/prompt.md`
   (`<CF_HOSTNAME>` replaced). If you are that bot (case A), continue: the routine secret is in your box Shell env var.
   If you are another ops bot (case B), you cannot create it: give the user the filled-in prompt to forward to this box's
   bot, and ask the user to save that routine's URL + key into a local secret file on their PC (path in the local manual).
3. Back up the monitoring service's config, create the notification profile `Grok Bot (<TS_HOSTNAME> / <CF_HOSTNAME>)`
   with the webhook, bind the account to `[new profile, default]`, send a test, and confirm the receipt in the site bot's chat.
   Exact server, login and commands: the local manual on the user's PC.
4. Record profile name/id, bound account and routine name in the local ops docs and the activity log.
Never write the webhook URL or secret into the repo, chat or logs. A local `*.local.txt` secret file on the user's PC is
allowed for case B only.

Day-2 operations: skill `cpa-box-ops`.
