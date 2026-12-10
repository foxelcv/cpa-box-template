#!/usr/bin/env bash
# cpa-box-template self-check: PASS/FAIL per component + summary. Read-only (starts nothing), never prints secrets.
#   selfcheck.sh [--no-tunnel] [--no-tailscale] [--no-plugins] [--no-backup]
BOX_ENV="${CPA_BOX_ENV:-$HOME/.config/cpa-box/box.env}"; [ -f "$BOX_ENV" ] && . "$BOX_ENV"
PERSIST_ROOT=${PERSIST_ROOT:-$HOME}; CPA_DIR=${CPA_DIR:-$PERSIST_ROOT/cli-proxy-api}; TS_DIR=${TS_DIR:-$PERSIST_ROOT/tailscale}
. "$CPA_DIR/common.sh" 2>/dev/null || { echo "FAIL  cpa: $CPA_DIR/common.sh missing (run install.sh)"; exit 1; }
declare -A SKIP=(); for a in "$@"; do SKIP[${a#--no-}]=1; done
P=0; F=0; W=0
ok()   { echo "PASS  $*"; P=$((P+1)); }
bad()  { echo "FAIL  $*"; F=$((F+1)); }
warn() { echo "WARN  $*"; W=$((W+1)); }
chk()  { local d="$1"; shift; if "$@" >/dev/null 2>&1; then ok "$d"; else bad "$d"; fi; }
code() { curl -s -o /dev/null -m "${3:-10}" -w '%{http_code}' ${2:+-H "Authorization: Bearer $2"} "$1"; }
KEY=$(cat "$CPA_DIR/secrets/client-api-key" 2>/dev/null); MS=$(cat "$CPA_DIR/secrets/management-secret" 2>/dev/null)

echo "== persistence (PERSIST_ROOT=$PERSIST_ROOT)"
for v in CPA_DIR TS_DIR BOOT_SERVICES CPA_BOOTSTRAP; do
  p="${!v:-}"; [ -n "$p" ] || continue
  case "$p" in "$PERSIST_ROOT"/*) ok "$v under PERSIST_ROOT";; *) bad "$v=$p is outside PERSIST_ROOT (lost on reboot)";; esac
done
for b in "$CPA_BIN" "$CF_BIN" "$TS_DIR/tailscaled"; do case "$(readlink -f "$b" 2>/dev/null || echo "$b")" in "$PERSIST_ROOT"/*) ;; *) bad "binary $b not under PERSIST_ROOT";; esac; done
miss=""; for p in ${BOOT_APT_PKGS:-}; do dpkg -s "$p" >/dev/null 2>&1 || dpkg -s "${p}t64" >/dev/null 2>&1 || miss="$miss $p"; done
[ -z "$miss" ] && ok "boot apt packages present" || warn "apt packages missing (boot-services.sh reinstalls):$miss"

echo "== memory"
ma=$(awk '/^MemAvailable:/ {printf "%d", $2/1024}' /proc/meminfo); [ "${ma:-0}" -ge 1024 ] && ok "MemAvailable ${ma}MB" || warn "MemAvailable ${ma}MB < 1024MB (watchdogs will not hang-kill until it recovers)"
if [ "${BOOT_SWAP_SIZE:-8G}" != 0 ]; then
  grep -q "^${BOOT_SWAP_FILE:-/swapfile} " /proc/swaps && ok "swap ${BOOT_SWAP_FILE:-/swapfile} active" || warn "swap ${BOOT_SWAP_FILE:-/swapfile} not active (boot-services.sh creates it; needs sudo -n)"
fi

echo "== CPA"
chk "cpa process running" cpa_running
c=$(code "http://$CPA_HOST:$CPA_PORT/v1/models" "$KEY"); [ "$c" = 200 ] && ok "local /v1/models HTTP 200" || bad "local /v1/models HTTP $c"
c=$(code "http://$CPA_HOST:$CPA_PORT/v0/management/plugins" "$MS"); [ "$c" = 200 ] && ok "management API HTTP 200" || bad "management API HTTP $c"
n=$(find "$CPA_DIR/auths" -maxdepth 1 -name '*.json' 2>/dev/null | wc -l); [ "$n" -gt 0 ] && ok "upstream auth files: $n" || warn "no upstream accounts yet (claude-login.sh start)"
chk "secrets dir mode 700" test "$(stat -c %a "$CPA_DIR/secrets" 2>/dev/null)" = 700
if [ -z "${SKIP[plugins]:-}" ]; then
  pl=$(curl -s -m 10 -H "Authorization: Bearer $MS" "http://$CPA_HOST:$CPA_PORT/v0/management/plugins")
  for id in cpa-key-billing claude-keep-rolling claude-cache-keepalive usage-dashboard-zduu; do
    e=$(printf '%s' "$pl" | jq -r --arg id "$id" '[.. | objects | select(.id? == $id)][0] | if . == null then "missing" elif (.registered == false) then "not-loaded" else (.enabled // "unknown" | tostring) end' 2>/dev/null)
    case "$e" in true) ok "plugin $id enabled + loaded";; not-loaded) bad "plugin $id not loaded (CPA built without cgo? restart: stop.sh)";; missing|"") bad "plugin $id not installed";; *) bad "plugin $id enabled=$e";; esac
  done
  printf '%s' "$pl" | jq -e '[.. | objects | select(.id? == "lamplighter")] | length == 0' >/dev/null 2>&1 && ok "lamplighter not installed" || warn "lamplighter is installed"
fi

echo "== watchdogs + boot"
chk "CPA watchdog running" wd_running
chk "CPA watchdog heartbeat < 120s" test "$(file_age "$WD_HEARTBEAT")" -lt 120
chk "boot-services.sh present" test -x "$BOOT_SERVICES"
chk "boot hook in ~/.profile" grep -qF "# >>> cpa-box boot hook >>>" "$HOME/.profile"
chk "boot hook in ~/.bashrc" grep -qF "# >>> cpa-box boot hook >>>" "$HOME/.bashrc"
if [ "${BOX_MAINT:-1}" != 0 ]; then
  lock_held "$LOG_DIR/.box-maint.lock" && ok "box-maint running (heartbeat, swap log, daily janitor)" || warn "box-maint not running (boot-services.sh starts it)"
  [ -s "$HOME/.box-heartbeat" ] && [ $(( $(date +%s) - $(cat "$HOME/.box-heartbeat") )) -lt 180 ] && ok "box heartbeat fresh" || warn "~/.box-heartbeat missing or stale"
  r=$(python3 "${PERSIST_ROOT:-$HOME}/cpa-box-bin/box-janitor.py" redirect --dry-run 2>/dev/null)
  case "$r" in *"already point"*) ok "tool caches redirected to /var/tmp/box-cache";; *) warn "tool cache redirect pending: $r";; esac
fi

if [ -z "${SKIP[tunnel]:-}" ]; then echo "== Cloudflare tunnel"
  chk "cloudflared config ($CF_CONFIG)" test -s "$CF_CONFIG"
  chk "tunnel process running" tunnel_running
  chk "tunnel connection registered" tunnel_ready
  tid=$(sed -n 's/^tunnel:[[:space:]]*//p' "$CF_CONFIG" 2>/dev/null | head -1)
  if [ -n "$tid" ] && [ -s "$CPA_DIR/secrets/cf-cert.pem" ]; then
    nc=$(timeout 30 "$CF_BIN" --origincert "$CPA_DIR/secrets/cf-cert.pem" tunnel info -o json "$tid" 2>/dev/null | jq '[.conns[]?] | length' 2>/dev/null)
    case "$nc" in ''|0) warn "tunnel connectors: could not read";; 1) ok "tunnel $tid used by this box only";;
      *) bad "tunnel $tid has $nc connectors: another box runs the same tunnel (traffic is split, see cf-setup.sh)";; esac
  fi
  if [ -n "${CF_HOSTNAME:-}" ]; then c=$(code "https://$CF_HOSTNAME/v1/models" "$KEY" 20)
    case "$c" in 200|401) ok "public https://$CF_HOSTNAME/v1/models HTTP $c";; *) bad "public https://$CF_HOSTNAME/v1/models HTTP $c";; esac
  else bad "CF_HOSTNAME not set"; fi
fi
if [ -z "${SKIP[tailscale]:-}" ]; then echo "== Tailscale"
  j=$(sudo -n timeout 10 "$TS_DIR/tailscale" --socket="$TS_DIR/tailscaled.sock" status --json 2>/dev/null)
  st=$(printf '%s' "$j" | jq -r .BackendState 2>/dev/null); [ "$st" = Running ] && ok "tailscale Running ($(printf '%s' "$j" | jq -r '.Self.HostName + " " + (.TailscaleIPs[0] // "-")'))" || bad "tailscale state: ${st:-down}"
  s=$(sudo -n timeout 10 "$TS_DIR/tailscale" --socket="$TS_DIR/tailscaled.sock" debug prefs 2>/dev/null | jq -r .RunSSH 2>/dev/null)
  if [ "${TS_SSH:-1}" = 1 ]; then [ "$s" = true ] && ok "tailscale SSH enabled" || bad "tailscale SSH not enabled"; fi
  chk "tailscale watchdog running" lock_held "$TS_WD_LOCK"
  want=${TS_HOSTNAME:-}; [ -n "$want" ] || { [ -n "${CF_HOSTNAME:-}" ] && want="cpa-$(site_slug)"; }
  got=$(printf '%s' "$j" | jq -r '.Self.DNSName // ""' 2>/dev/null | cut -d. -f1)
  [ -z "$want" ] || [ -z "$got" ] || [ "$got" = "$want" ] || warn "tailnet name is '$got', not '$want': another device already uses '$want' (set a unique TS_HOSTNAME)"
  chk "tailscale state persisted" sudo -n test -s "$TS_DIR/tailscaled.state"
fi
if [ -z "${SKIP[backup]:-}" ] && [ -x "$CPA_DIR/backup.sh" ]; then echo "== backup (R2)"
  chk "backup scheduler running" lock_held "$CPA_DIR/logs/.backup-scheduler.lock"
  chk "backup credentials (secrets/r2-backup.env)" test -s "$CPA_DIR/secrets/r2-backup.env"
  chk "backup public key imported" test -s "$CPA_DIR/secrets/backup-key.fpr"
  [ -n "${R2_PREFIX:-}" ] && ok "backup folder R2_PREFIX=$R2_PREFIX" || bad "R2_PREFIX empty: backups would mix with other sites (setup-backup.sh sets it)"
  if [ -s "$CPA_DIR/logs/backup-state.json" ]; then
    [ "$(jq -r .ok "$CPA_DIR/logs/backup-state.json")" = true ] && [ "$(file_age "$CPA_DIR/logs/backup-state.json")" -lt 180000 ] \
      && ok "last backup ok: $(jq -r '.name + " " + .at' "$CPA_DIR/logs/backup-state.json")" || bad "last backup failed or older than 2 days (logs/backup.log)"
  else warn "no backup has run yet ($CPA_DIR/backup.sh)"; fi
fi
echo "== SUMMARY: $P passed, $F failed, $W warnings"
[ $F = 0 ] && { echo "SELFCHECK: PASS"; exit 0; } || { echo "SELFCHECK: FAIL"; exit 1; }
