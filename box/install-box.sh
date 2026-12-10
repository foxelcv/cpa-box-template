#!/usr/bin/env bash
# Lay out the cpa-box scheme under PERSIST_ROOT (idempotent; keeps existing config/secrets/state):
#   CPA scripts -> $CPA_DIR, Tailscale scripts + static binaries -> $TS_DIR, boot-services.sh + cpa-bootstrap.sh -> $HOME,
#   selfcheck/install-hooks -> ~/cpa-box-bin, boot hook in ~/.profile + ~/.bashrc, apt deps, then cpa-bootstrap.sh
#   builds CPA (foxelcv fork) and the panel. Does not write config.yaml (install.sh does) and starts nothing.
# Settings: ~/.config/cpa-box/box.env (created from box/box.env.example; env vars override on first run).
set -euo pipefail
R="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CFG="${CPA_BOX_ENV:-$HOME/.config/cpa-box/box.env}"
mkdir -p "${CFG%/*}"
if [ ! -f "$CFG" ]; then
  cp "$R/box/box.env.example" "$CFG"
  # KEY="value", keeping the trailing comment; safe for any value (a failed hand sed once left CF_TUNNEL=cpa)
  setkv() { K="$1" V="$2" python3 -c '
import os, re, sys
p = sys.argv[1]; k = os.environ["K"]; v = os.environ["V"].replace("\\", "\\\\").replace("\"", "\\\"")
s = open(p, encoding="utf-8").read()
s, n = re.subn(r"(?m)^" + re.escape(k) + r"=(\"[^\"]*\"|\S*)", lambda m: k + "=\"" + v + "\"", s, count=1)
s = s if n else s + "\n" + k + "=\"" + v + "\"\n"
open(p, "w", encoding="utf-8").write(s)' "$CFG"; }
  for v in CPA_DIR CPA_PORT CF_TUNNEL CF_HOSTNAME TS_DIR TS_HOSTNAME TS_SSH LOG_TZ CPA_BUILD CPA_SOURCE_REPO CPA_SOURCE_REF \
    PANEL_REPO PANEL_REF PLUGIN_KEY_BILLING_REF PLUGIN_KEEP_ROLLING_REF PLUGIN_CACHE_KEEPALIVE_REF BACKUP_HOUR BOOT_SWAP_SIZE R2_PREFIX; do
    [ -n "${!v:-}" ] && setkv "$v" "${!v}"; done
  # per-site names written out explicitly, unique per site: tunnel, tailnet name, backup folder
  if [ -n "${CF_HOSTNAME:-}" ]; then slug=$(printf '%s' "$CF_HOSTNAME" | tr 'A-Z.' 'a-z-' | tr -cd 'a-z0-9-')
    [ -n "${CF_TUNNEL:-}" ] || setkv CF_TUNNEL "cpa-$slug"
    [ -n "${TS_HOSTNAME:-}" ] || setkv TS_HOSTNAME "cpa-$slug"
    [ -n "${R2_PREFIX:-}" ] || setkv R2_PREFIX "$slug/"
  fi
  grep -E '^(CF_HOSTNAME|CF_TUNNEL|TS_HOSTNAME|R2_PREFIX)=' "$CFG" | sed 's/ *#.*//'
  echo "created $CFG"
fi
# shellcheck disable=SC1090
. "$CFG"
PERSIST_ROOT=${PERSIST_ROOT:-$HOME}; BIN="$PERSIST_ROOT/cpa-box-bin"
mkdir -p "$CPA_DIR"/{bin,logs,cloudflared,auths,secrets,static} "$TS_DIR" "$BIN"
chmod 700 "$CPA_DIR/secrets" "$CPA_DIR/auths" "$CPA_DIR/cloudflared"
for f in "$R"/box/cpa/*.sh; do install -m 755 "$f" "$CPA_DIR/"; done; chmod 644 "$CPA_DIR/common.sh"
install -m 644 "$R/box/cpa/resolve-edge.py" "$CPA_DIR/cloudflared/resolve-edge.py"
for f in "$R"/box/tailscale/*.sh; do install -m 755 "$f" "$TS_DIR/"; done; chmod 644 "$TS_DIR/lib.sh"
install -m 755 "$R/box/boot-services.sh" "$BOOT_SERVICES"; install -m 755 "$R/box/cpa-bootstrap.sh" "$CPA_BOOTSTRAP"
install -m 755 "$R/box/cpa/cpa-acct.py" "$BIN/cpa-acct"; install -m 644 "$R/box/cpa/cpa-acct.example.yaml" "$BIN/cpa-acct.example.yaml"
# box maintenance (cache redirect, heartbeat, swap log, daily janitor) + fleet tools; redirect applies at once
for f in "$R"/box/maint/box-maint.sh "$R"/box/maint/box-janitor.py; do install -m 755 "$f" "$BIN/"; done
mkdir -p "$BIN/fleet"; for f in "$R"/fleet/*; do [ -f "$f" ] && install -m 755 "$f" "$BIN/fleet/"; done; chmod 644 "$BIN/fleet/"*.md 2>/dev/null || true
python3 "$BIN/box-janitor.py" redirect || echo "WARNING: cache redirect failed"
for f in "$R"/box/selfcheck.sh "$R"/box/install-hooks.sh "$R"/box/backup/setup-backup.sh "$R"/box/backup/backup.sh "$R"/box/backup/backup-scheduler.sh "$R"/box/backup/restore.sh "$R"/box/desktop/x11vnc-clipboard-fix.sh; do install -m 755 "$f" "$BIN/"; done
# system packages are not persistent: install now, boot-services.sh re-ensures them on every start
miss=""; for p in $BOOT_APT_PKGS; do dpkg -s "$p" >/dev/null 2>&1 || dpkg -s "${p}t64" >/dev/null 2>&1 || miss="$miss $p"; done
# shellcheck disable=SC2086
[ -z "$miss" ] || { sudo -n timeout 300 apt-get update -qq; sudo -n DEBIAN_FRONTEND=noninteractive timeout 900 apt-get install -y -qq $miss; } || echo "WARNING: apt install failed:$miss"
# tailscale static binaries (kept in $TS_DIR so they survive a box reset)
if [ ! -x "$TS_DIR/tailscaled" ]; then
  case "$(uname -m)" in x86_64) A=amd64;; aarch64|arm64) A=arm64;; *) echo "unsupported arch" >&2; exit 1;; esac
  F=$(curl -fsSL "https://pkgs.tailscale.com/stable/?mode=json" | jq -r ".Tarballs.$A")
  curl -fsSL "https://pkgs.tailscale.com/stable/$F" | tar xz --strip-components=1 -C "$TS_DIR" --wildcards '*/tailscale' '*/tailscaled'
  echo "tailscale installed in $TS_DIR"
fi
# boot trigger: on a Grok Bot box there is no systemd/cron/XDG autostart; the agent's first Shell (bash -ilc) runs the hook
bash "$R/box/install-hooks.sh"
# deps + CPA binary + panel (BOOT_SERVICES_CHILD=1: install only, start nothing)
BOOT_SERVICES_CHILD=1 bash "$CPA_BOOTSTRAP"
[ -x "$CPA_DIR/bin/cli-proxy-api" ] || { echo "CPA binary missing after bootstrap (see output above)" >&2; exit 1; }
echo "box layout installed (CPA_DIR=$CPA_DIR, TS_DIR=$TS_DIR, tools in $BIN)"
