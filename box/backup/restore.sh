#!/usr/bin/env bash
# Put a decrypted CPA backup back onto a box that install.sh has already set up (same layout under $HOME).
#
#   restore.sh <backup> [--no-tunnel] [--no-start] [--yes]
#
#   <backup>     the decrypted data: a cpa-data/ folder (verify-cpa-backup.ps1 -KeepTo ...), a folder that contains
#                cpa-data/, or a .tar / .tar.gz of it. Decryption happens on the owner's PC; the private key never
#                comes to the box. Where the backup comes from (which site, which day) is chosen at restore time.
#   --no-tunnel  restore everything but keep the Cloudflare tunnel off (drills, or while the old box may still be up:
#                two boxes on one tunnel would both take traffic). Turn it on later: rm $CPA_DIR/.tunnel-disabled
#   --no-start   leave CPA stopped (and .maintenance in place) after copying
#   --yes        do not ask before overwriting
#
# What it does: checks MANIFEST.sha256, pauses the watchdog (.maintenance) and stops CPA, saves the current data to
# ~/backup/pre-restore-<time>/, copies config.yaml, auths/, secrets/ (keeps this box's own backup creds), plugin
# DBs and state JSON, usage-statistics/, cloudflared/, keepalive settings and ~/.cli-proxy-api into place, then starts
# CPA and runs selfcheck. Plugin .so files, CPA, panel and scripts are NOT taken from the backup (old backups may
# contain plugins/linux; it is ignored): they come from git via install.sh. VERSIONS shows what was running; to
# rebuild exactly that, set the refs in box.env (or env) and re-run install.sh / install-plugins.sh.
set -euo pipefail
BOX_ENV="${CPA_BOX_ENV:-$HOME/.config/cpa-box/box.env}"
[ -f "$BOX_ENV" ] || BOX_ENV="$HOME/.config/grokbot-cpa/box.env"
[ -f "$BOX_ENV" ] && . "$BOX_ENV"
CPA_DIR=${CPA_DIR:-$HOME/cli-proxy-api}; PERSIST_ROOT=${PERSIST_ROOT:-$HOME}
SRC=""; TUNNEL=1; START=1; YES=0
for a in "$@"; do case "$a" in --no-tunnel) TUNNEL=0;; --no-start) START=0;; --yes) YES=1;;
  -h|--help) sed -n '2,22p' "$0"; exit 0;; -*) echo "unknown option $a" >&2; exit 2;; *) SRC=$a;; esac; done
[ -n "$SRC" ] || { sed -n '2,22p' "$0"; exit 2; }
[ -x "$CPA_DIR/start-watchdog.sh" ] || { echo "no CPA install in $CPA_DIR: run install.sh first (--no-start is fine)" >&2; exit 1; }

# 1. locate cpa-data
work=""; cleanup() { [ -n "$work" ] && rm -rf "$work"; }; trap cleanup EXIT
if [ -f "$SRC" ]; then work=$(mktemp -d /tmp/cpa-restore.XXXXXX); tar -xf "$SRC" -C "$work"; SRC=$work; fi
if [ -d "$SRC/cpa-data" ]; then D=$SRC/cpa-data; elif [ -f "$SRC/MANIFEST.sha256" ]; then D=$SRC; else
  echo "no cpa-data/ or MANIFEST.sha256 in $SRC" >&2; exit 1; fi
(cd "$D" && sha256sum --quiet -c MANIFEST.sha256) || { echo "MANIFEST check failed: backup is incomplete or damaged" >&2; exit 1; }
echo "backup OK: $(wc -l < "$D/MANIFEST.sha256") files, $(cat "$D/BACKUP-INFO" 2>/dev/null)"
[ -f "$D/config.yaml" ] || { echo "backup has no config.yaml" >&2; exit 1; }
if [ -f "$D/box.env" ]; then echo "--- site settings in the backup (box.env; not applied, compare with $BOX_ENV):"
  grep -E '^(CF_HOSTNAME|CF_TUNNEL|TS_HOSTNAME|R2_PREFIX|BACKUP_HOUR|LOG_TZ)=' "$D/box.env" || true; fi
[ -f "$D/VERSIONS" ] && { echo "--- what was running (VERSIONS):"; cat "$D/VERSIONS"; }
if [ $YES = 0 ]; then read -r -p "overwrite CPA data in $CPA_DIR with this backup? [y/N] " r; [ "$r" = y ] || exit 1; fi

# 2. stop
touch "$CPA_DIR/.maintenance"
"$CPA_DIR/stop-all.sh" >/dev/null 2>&1 || "$CPA_DIR/stop.sh" >/dev/null 2>&1 || true
sleep 2

# 3. save what is here now
SAVE="$PERSIST_ROOT/backup/pre-restore-$(date +%Y%m%d-%H%M%S)"; mkdir -p "$SAVE"; chmod 700 "$SAVE"
for x in config.yaml auths secrets plugins/*.db plugins/*.json usage-statistics usage-core cloudflared claude-cache-keepalive.*.json; do
  for f in "$CPA_DIR"/$x; do [ -e "$f" ] && { mkdir -p "$SAVE/$(dirname "${f#$CPA_DIR/}")"; cp -a "$f" "$SAVE/${f#$CPA_DIR/}"; }; done; done
[ -d "$HOME/.cli-proxy-api" ] && cp -a "$HOME/.cli-proxy-api" "$SAVE/home-dot-cli-proxy-api"
echo "current data saved to $SAVE"

# 4. copy back (data only)
cp -a "$D/config.yaml" "$CPA_DIR/config.yaml"
rm -rf "$CPA_DIR/auths"; cp -a "$D/auths" "$CPA_DIR/auths"
mkdir -p "$CPA_DIR/secrets"; chmod 700 "$CPA_DIR/secrets"
tar -C "$D" --exclude 'secrets/r2-backup.env' --exclude 'secrets/gnupg' --exclude 'secrets/backup-key.fpr' -cf - secrets | tar -C "$CPA_DIR" -xf -
mkdir -p "$CPA_DIR/plugins"
rm -f "$CPA_DIR"/plugins/*.db-wal "$CPA_DIR"/plugins/*.db-shm
for f in "$D"/plugins/*.db "$D"/plugins/*.json; do [ -f "$f" ] && cp -a "$f" "$CPA_DIR/plugins/"; done
[ -d "$D/usage-statistics" ] && { rm -rf "$CPA_DIR/usage-statistics"; cp -a "$D/usage-statistics" "$CPA_DIR/"; }
[ -f "$D/usage-core/usage-statistics.db" ] && { mkdir -p "$CPA_DIR/usage-core"; cp -a "$D/usage-core/usage-statistics.db" "$CPA_DIR/usage-core/"; }
[ -f "$D/usage-core/machine-traffic.db" ] && { mkdir -p "$CPA_DIR/usage-core"; cp -a "$D/usage-core/machine-traffic.db" "$CPA_DIR/usage-core/"; }
[ -d "$D/cloudflared" ] && { rm -rf "$CPA_DIR/cloudflared"; cp -a "$D/cloudflared" "$CPA_DIR/"; }
for f in "$D"/claude-cache-keepalive.*.json; do [ -f "$f" ] && cp -a "$f" "$CPA_DIR/"; done
[ -d "$D/home-dot-cli-proxy-api" ] && { mkdir -p "$HOME/.cli-proxy-api"; cp -a "$D/home-dot-cli-proxy-api/." "$HOME/.cli-proxy-api/"; }
chmod -R go-rwx "$CPA_DIR/secrets" "$CPA_DIR/auths" "$CPA_DIR/cloudflared" 2>/dev/null || true
# config.yaml paths are $HOME-based; warn if this box's CPA_DIR differs from the one in the backup
grep -qF "$CPA_DIR/auths" "$CPA_DIR/config.yaml" || echo "WARNING: auth-dir in config.yaml is not $CPA_DIR/auths - fix it before starting"
grep -q "$CPA_DIR/cloudflared" "$CPA_DIR/cloudflared/config.yml" 2>/dev/null || [ ! -f "$CPA_DIR/cloudflared/config.yml" ] \
  || echo "WARNING: cloudflared/config.yml points outside $CPA_DIR/cloudflared - fix credentials-file before the tunnel starts"
echo "data restored"

# 5. start
if [ $TUNNEL = 0 ]; then touch "$CPA_DIR/.tunnel-disabled"; echo "tunnel kept off (.tunnel-disabled)"
else rm -f "$CPA_DIR/.tunnel-disabled"; fi
[ $START = 1 ] || { echo "not started (--no-start). Start: rm $CPA_DIR/.maintenance && $CPA_DIR/start-watchdog.sh"; exit 0; }
rm -f "$CPA_DIR/.maintenance"
"$CPA_DIR/start-watchdog.sh" >/dev/null 2>&1 || true
for _ in $(seq 1 60); do curl -s -m2 -o /dev/null "http://127.0.0.1:${CPA_PORT:-8317}/" && break; sleep 2; done
echo "CPA http: $(curl -s -m3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:${CPA_PORT:-8317}/")"
[ -x "$PERSIST_ROOT/cpa-box-bin/selfcheck.sh" ] && { f=(--no-backup); [ $TUNNEL = 0 ] && f+=(--no-tunnel); "$PERSIST_ROOT/cpa-box-bin/selfcheck.sh" "${f[@]}" || true; }
