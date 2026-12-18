#!/usr/bin/env bash
# cpa-box-template installer (idempotent; keeps config.yaml, secrets and state). Default = CPA + Tailscale:
#
#   [CF_HOSTNAME=api.example.com] [TS_AUTHKEY=tskey-...] ./install.sh [--no-tunnel] [--no-tailscale] [--no-plugins]
#        [--with-backup <public-key.asc>] [--no-start] [--reset-config]
#
#  1. box/install-box.sh   layout under $HOME, apt deps, CPA built from foxelcv/CLIProxyAPI@dev, panel built from
#                          foxelcv/Cli-Proxy-API-Management-Center@dev, Tailscale binaries, boot hook
#  2. config.yaml + secrets/{client-api-key,management-secret} (generated, never printed)
#  3. CPA watchdog (CPA + cloudflared supervised; restarts them, survives box sleep/wake)
#  4. plugins: cpa-key-billing, claude-keep-rolling, claude-cache-keepalive, usage-dashboard-zduu built from the foxelcv forks
#  5. Cloudflare named tunnel for CF_HOSTNAME (prints a login URL the owner must open the first time)
#  6. Tailscale with SSH (TS_AUTHKEY env, or existing state)
#  7. optional: encrypted daily backup to Cloudflare R2 (needs R2_* env vars, see box/backup/setup-backup.sh)
#  8. boot-services.sh + selfcheck.sh
#  9. bot-screen clipboard fix (x11vnc wrapper, see box/desktop/x11vnc-clipboard-fix.sh; opt-out BOX_X11VNC_CLIPBOARD_FIX=0)
# Entry point for bots: AGENTS.md / skills/cpa-box-setup/SKILL.md
set -euo pipefail
R="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RESET=0; PLUGINS=1; TUNNEL=1; TSC=1; START=1; BACKUP=0; PUB=""; NOSKIP=()
while [ $# -gt 0 ]; do case "$1" in
  --reset-config) RESET=1;; --no-plugins) PLUGINS=0; NOSKIP+=("$1");; --no-tunnel) TUNNEL=0; NOSKIP+=("$1");;
  --no-tailscale) TSC=0; NOSKIP+=("$1");; --no-start) START=0;;
  --with-backup) BACKUP=1; PUB=${2:-}; [ -n "$PUB" ] && [ "${PUB#--}" = "$PUB" ] && shift || PUB="";;
  -h|--help) sed -n '2,18p' "$0"; exit 0;; *) echo "unknown option $1" >&2; exit 2;; esac; shift; done
[ $BACKUP = 1 ] || NOSKIP+=(--no-backup)
[ "$(uname -s)" = Linux ] || { echo "only Linux is supported" >&2; exit 1; }
for c in curl tar openssl sed; do command -v "$c" >/dev/null || { echo "missing $c" >&2; exit 1; }; done
command -v jq >/dev/null || { sudo apt-get update -qq && sudo apt-get install -y -qq jq; } >/dev/null
CFG="${CPA_BOX_ENV:-$HOME/.config/cpa-box/box.env}"
bash "$R/box/install-box.sh"
# shellcheck disable=SC1090
. "$CFG"
PERSIST_ROOT=${PERSIST_ROOT:-$HOME}; BIN="$PERSIST_ROOT/cpa-box-bin"; CF_CONFIG_PATH="$CPA_DIR/cloudflared/config.yml"
C="$CPA_DIR/config.yaml"
if [ ! -s "$C" ] || [ $RESET = 1 ]; then
  [ -s "$C" ] && cp -p "$C" "$C.bak-$(date +%Y%m%d-%H%M%S)"
  K="sk-cpa-$(openssl rand -hex 24)"; M="$(openssl rand -hex 24)"
  t="$(cat "$R/templates/config.yaml.tmpl")"
  t="${t//@PORT@/${CPA_PORT:-8317}}"; t="${t//@AUTH_DIR@/$CPA_DIR/auths}"; t="${t//@CPA_DIR@/$CPA_DIR}"; t="${t//@ALLOW_REMOTE@/${ALLOW_REMOTE:-false}}"
  t="${t//@API_KEY@/$K}"; t="${t//@MGMT_SECRET@/$M}"
  ( umask 077; printf '%s\n' "$t" > "$C"; printf '%s' "$K" > "$CPA_DIR/secrets/client-api-key"; printf '%s' "$M" > "$CPA_DIR/secrets/management-secret" )
  unset K M t; echo "wrote $C (client key: $CPA_DIR/secrets/client-api-key, management secret: $CPA_DIR/secrets/management-secret)"
else echo "kept existing $C"; fi
[ $START = 1 ] || { echo "installed, not started (--no-start). Start: $CPA_DIR/start-watchdog.sh"; exit 0; }
mkdir -p "$TS_DIR"
if [ $TSC = 0 ]; then touch "$TS_DIR/.watchdog-stopped"; echo "Tailscale skipped (--no-tailscale)"; else rm -f "$TS_DIR/.watchdog-stopped"; fi
if [ $TUNNEL = 0 ]; then touch "$CPA_DIR/.tunnel-disabled"; else rm -f "$CPA_DIR/.tunnel-disabled"; fi
"$CPA_DIR/start-watchdog.sh"
if [ $PLUGINS = 1 ]; then "$CPA_DIR/install-plugins.sh" || echo "WARNING: some plugins failed; re-run $CPA_DIR/install-plugins.sh"; fi
if [ $TUNNEL = 1 ]; then
  if [ -z "${CF_HOSTNAME:-}" ]; then echo "Cloudflare: set CF_HOSTNAME in $CFG, then: $CPA_DIR/cf-setup.sh login && $CPA_DIR/cf-setup.sh setup"
  elif [ -s "$CPA_DIR/secrets/cf-cert.pem" ] || [ -s "$CF_CONFIG_PATH" ]; then CF_CERT_WAIT=5 "$CPA_DIR/cf-setup.sh" setup || echo "WARNING: cf-setup failed"
  else "$CPA_DIR/cf-setup.sh" login || true; echo ">>> open the URL above (Cloudflare login, pick the zone of $CF_HOSTNAME), then run: $CPA_DIR/cf-setup.sh setup"; fi
fi
if [ $TSC = 1 ]; then
  if [ -n "${TS_AUTHKEY:-}" ] && ! sudo -n test -s "$TS_DIR/tailscaled.state" 2>/dev/null; then TS_AUTHKEY="$TS_AUTHKEY" bash "$TS_DIR/set-authkey.sh" || true
  elif [ -s "$TS_DIR/authkey" ] || sudo -n test -s "$TS_DIR/tailscaled.state" 2>/dev/null; then timeout 150 bash "$TS_DIR/ensure-up.sh" || true
  else echo "Tailscale: TS_AUTHKEY=tskey-... $TS_DIR/set-authkey.sh"; fi
fi
if [ $BACKUP = 1 ]; then
  bash "$R/box/backup/setup-backup.sh" ${PUB:+"$PUB"} --now || echo "WARNING: backup setup failed; fix and re-run $BIN/setup-backup.sh"
fi
"$BOOT_SERVICES" || true   # ensures everything else (swap, apt, watchdogs, backup scheduler) is up
if [ "${BOX_X11VNC_CLIPBOARD_FIX:-1}" != 0 ]; then bash "$BIN/x11vnc-clipboard-fix.sh" --restart || echo "WARNING: x11vnc clipboard fix failed"; fi
echo; "$BIN/selfcheck.sh" "${NOSKIP[@]}" || true
echo; echo "next: $CPA_DIR/claude-login.sh start  |  $BIN/selfcheck.sh  |  $CPA_DIR/status.sh"
