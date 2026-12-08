---
name: cpa-box-ops
description: Operate and troubleshoot a cpa-box-template install (CPA + panel + plugins, Cloudflare tunnel, Tailscale, watchdogs, boot autostart, optional R2 backup) - status, start/stop, logs, tunnel restart, upgrades and rebuilds, backups and restores. Never print secrets.
---

# cpa-box operations

Settings: `~/.config/cpa-box/box.env` (`CPA_DIR` = `~/cli-proxy-api`, `TS_DIR` = `~/tailscale`, `CF_HOSTNAME`,
`CPA_PORT` 8317, source repos/refs, `LOG_TZ`, `BACKUP_*`).

## Hard rules
1. Never print `$CPA_DIR/secrets/*`, `$CPA_DIR/auths/*`, `config.yaml` key lines, `$CPA_DIR/cloudflared/*.json`,
   `$TS_DIR/authkey`, `$TS_DIR/tailscaled.state`.
2. Use the scripts; do not `kill` processes ad hoc (the watchdogs would fight you).
3. Back up a file before editing it (`cp -p f f.bak-$(date +%Y%m%d-%H%M%S)`).
4. Daemons start with a clean environment (`env -i`) on purpose so agent-session secrets never leak into them.

## Commands
```bash
D=~/cli-proxy-api; T=~/tailscale; B=~/cpa-box-bin
$D/status.sh                     # overview (read-only)
$B/selfcheck.sh [--no-backup]    # PASS/FAIL for everything
$D/healthcheck.sh                # check + self-heal; RESULT: OK|FIXED|FAILED
$D/start-watchdog.sh             # start the watchdog (CPA + tunnel), clears .watchdog-stopped
$D/stop-all.sh                   # stop watchdog (sets .watchdog-stopped), tunnel, CPA
$D/stop.sh && $D/start.sh        # restart CPA only (the watchdog adopts it)
$D/restart-tunnel.sh [fast]      # serialized tunnel restart
touch $D/.maintenance            # pause CPA restarts and backups (rm to resume)
$D/cf-setup.sh login|setup|status
$D/claude-login.sh start|status|paste URL|stop
$D/install-plugins.sh [--force]  # rebuild the 4 plugins from the foxelcv forks, restarts CPA if needed
$D/build-panel.sh                # rebuild static/management.html from PANEL_REPO@PANEL_REF
bash $T/ensure-up.sh             # bring Tailscale up (TS_AUTHKEY=... $T/set-authkey.sh if the state was lost)
touch $T/.watchdog-stopped       # keep the Tailscale watchdog from being relaunched
```
Logs: `$D/logs/{watchdog.log,cpa.out,tunnel.log,boot.log,backup.log}`, `$T/{ensure-up.log,watchdog.log,tailscaled.log}`.

## Onboarding an account to its own key (cpa-acct)

Use `~/cpa-box-bin/cpa-acct` instead of hand-editing the management APIs. It covers the CPA key list, the key's credential group, the account's credential_group/note/subscription/panel group, and key-billing label/concurrency/plan/**account whitelist**. The whitelist is the step most often missed.
- Always dry-run first (no `--apply`), read the printed diff (`was ...`), then `--apply --test`. `--test` must report `served by <the account> (inside the whitelist)`.
- Several `--account` share one key by default; `--per-account` gives one each. credential_group defaults to the email local part.
- Spec files: `~/cpa-box-bin/cpa-acct.example.yaml`. Plan `""` unbinds; an omitted field is left unchanged.
- A 401 after apply means this CPA did not hot-reload the key: restart CPA, re-run with `--test` (idempotent: it reuses the key file).
- `cpa-acct list` / `cpa-acct verify` for audits. It never prints full keys; neither should you.

## How it runs
- `~/boot-services.sh` (from the shell boot hook): swap + apt, then CPA watchdog, backup scheduler, Tailscale.
- `$D/watchdog.sh`: single instance, runs CPA as its child, health checks, hang kill with backoff, VM resume and stale
  tunnel detection, log rotation, relaunches the Tailscale watchdog. `$T/watchdog.sh` relaunches it back.
- While MemAvailable < 1024 MB no watchdog hang-kills (it logs "memory pressure"); an 8G `/swapfile` is kept on.
- Public 530/502: the tunnel lost its edge connections (usually after a pause). The watchdog refreshes it; manually
  `$D/restart-tunnel.sh fast`. Box DNS can return fake 198.18.x.x addresses, so `start-tunnel.sh` resolves real edge IPs.
- After a VM swap the SSH host key changes and the tailnet name may get a `-1` suffix: remove the offline duplicate in
  the Tailscale admin, clients run `ssh-keygen -R <host>`.

## Upgrades / rebuilds
```bash
git -C ~/cpa-box-template pull --ff-only && cd ~/cpa-box-template && bash box/install-box.sh   # refresh scripts
mv $D/bin/cli-proxy-api $D/bin/cli-proxy-api.prev && bash ~/cpa-bootstrap.sh   # rebuild CPA from CPA_SOURCE_REF, restarts
$D/install-plugins.sh --force    # rebuild plugins
$D/build-panel.sh                # rebuild the panel
```
Roll back CPA: `mv $D/bin/cli-proxy-api.prev $D/bin/cli-proxy-api && $D/stop.sh` (the watchdog starts it again).
Hot-swap one plugin without a restart: CPA only reloads a plugin when a new .so path appears (overwriting the same
file only reconfigures the old instance). Copy the build as `plugins/linux/<arch>/<id>-v<version>.so`, move the old .so
out of that dir, and if the log shows no `hot reloaded plugin_id=<id>`, make a harmless edit inside that plugin's
`plugins.configs.<id>` block (back up config.yaml first). Check `active_version=` in `logs/main.log`.

## Claude client policy (SDK entrypoint rewrite / client gate)
Both are off by default (`upstream.claude.sdk-entrypoint-rewrite.mode`, `upstream.claude.client-gate`; see the commented
block in `config.yaml`). Don't turn them on site-wide unasked.
- Gray per account: `PATCH /v0/management/auth-files/fields` with `{"name":"<auth file>","sdk_entrypoint_rewrite":"label"}`
  (`off | label | full | inherit`; the account field beats the global mode, hot-reloads). Back up the auth JSON first.
- Pick accounts from real SDK traffic: key-billing `request_events.user_agent` containing `sdk-ts` / `sdk-cli`.
- Verify: rewrite logs are Debug only; the one Warn is `outgoing User-Agent was overridden and not rewritten`.
  Compare failure rate and 5h-quota cost per 1% before/after over the account's usual hours. Roll back = set `off`.
- Before enabling `blocked-clients.t3-code` / `openclaw`, check who uses them (rejected requests get 403).
- Smoke-test model: `claude-haiku-4-5-20251001` (the undated alias returns 400).

## Backup (optional, R2)
- `$D/backup.sh`: data only - config.yaml, auths (incl. `kv.db`), plugin DBs (sqlite `.backup`) and plugin state JSON,
  usage statistics, secrets (except the R2 token and gpg dir), cloudflared (tunnel credentials), `~/.cli-proxy-api`,
  `box.env` and `VERSIONS` (what was running); no logs, request-audit, binaries, plugin .so, panel or scripts (those
  come from git). `MANIFEST.sha256`; gpg-encrypted to the owner's public key; uploads `${R2_PREFIX}daily/`, Sunday
  `weekly/`, `latest.tar.gz.gpg`; retention 7 daily / 28 days weekly.
- `$D/backup-scheduler.sh`: every 5 min, runs once a day after `BACKUP_HOUR` (catch-up if the box was off), retries 1h
  after a failure. Stop: `touch $D/.backup-scheduler-stopped`. State: `$D/logs/backup-state.json`.
- Rotate the R2 token or the key: re-run `~/cpa-box-bin/setup-backup.sh [new-public.asc]` with the new env vars.
- Restore (same box or a new one): see `skills/cpa-box-setup/SKILL.md` section "Restore onto a new box";
  the box side is `~/cpa-box-bin/restore.sh <cpa-data dir | tar.gz> [--no-tunnel]`.

## Uninstall
`~/cpa-box-template/uninstall.sh` (dry run) · `--yes` (stop + remove boot hook) · `--yes --purge` (also deletes CPA_DIR/TS_DIR incl. secrets).
