#!/usr/bin/env bash
# Encrypted CPA data backup to Cloudflare R2.
# Data only: config.yaml (keys, credential groups), secrets/ (minus backup creds), auths/,
# key-billing DB (online snapshot), usage-statistics/, usage-core/usage-statistics.db and usage-core/machine-traffic.db (not usage-records.db), plugin state JSON, keepalive settings,
# cloudflared/ (tunnel credentials), ~/.cli-proxy-api, box.env (no secrets) and VERSIONS
# (the commits/builds that were running). Not included: logs, request-audit, bin, plugin .so,
# panel, scripts - those are rebuilt from git by install.sh (pin with VERSIONS, see restore.sh).
# Encrypted with a public key; the private key and its passphrase exist only on the owner's
# own PC (see windows/).
set -Eeuo pipefail
CPA_DIR=$(cd "$(dirname "$0")" && pwd)
BOX_ENV="${CPA_BOX_ENV:-$HOME/.config/cpa-box/box.env}"
[ -f "$BOX_ENV" ] || BOX_ENV="$HOME/.config/grokbot-cpa/box.env"   # older installs
[ -f "$BOX_ENV" ] && . "$BOX_ENV"
export TZ=${LOG_TZ:-Asia/Shanghai}
LOG=$CPA_DIR/logs/backup.log
STATE=$CPA_DIR/logs/backup-state.json
log() { echo "$(date '+%F %T %Z') $*" >> "$LOG"; }
trap 'log "FAILED at line $LINENO"; echo "{\"ok\":false,\"at\":\"$(date -Iseconds)\"}" > "$STATE"' ERR
exec 9>"$CPA_DIR/logs/.backup.lock"; flock -n 9 || { log "skip: another backup is running"; exit 0; }

set -a; . "$CPA_DIR/secrets/r2-backup.env"; set +a
R2_PREFIX=${R2_PREFIX:-}   # per-site folder in the bucket, e.g. "cc-example/" (box.env, set by setup-backup.sh)
# the bucket is shared by every site and the retention step prunes daily/ weekly/ under the prefix:
# an empty prefix would mix with (and prune) root-level backups of other sites
if [ -z "$R2_PREFIX" ] && [ "${R2_ALLOW_BUCKET_ROOT:-0}" != 1 ]; then
  log "refusing: R2_PREFIX is empty (set it in box.env)"; echo "{\"ok\":false,\"at\":\"$(date -Iseconds)\",\"error\":\"R2_PREFIX empty\"}" > "$STATE"; exit 1
fi
case "$R2_PREFIX" in ''|*/) ;; *) R2_PREFIX="$R2_PREFIX/";; esac
export RCLONE_CONFIG_R2_TYPE=s3 RCLONE_CONFIG_R2_PROVIDER=Cloudflare \
  RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" \
  RCLONE_CONFIG_R2_ENDPOINT="$R2_ENDPOINT" RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true RCLONE_CONFIG_R2_ACL=private
RCLONE=$CPA_DIR/bin/rclone; export RCLONE_CONFIG=/dev/null
GPGHOME=$CPA_DIR/secrets/gnupg
FPR=$(cat "$CPA_DIR/secrets/backup-key.fpr")

ts=$(date +%Y%m%d-%H%M)
work=$(mktemp -d /tmp/cpa-backup.XXXXXX); trap 'rm -rf "$work"' EXIT
stage=$work/cpa-data; mkdir -p "$stage"
start=$(date +%s)

# SQLite databases: consistent online snapshot (WAL included)
snap() { python3 - "$1" "$2" <<'PY'
import sqlite3, sys
src = sqlite3.connect(f"file:{sys.argv[1]}?mode=ro", uri=True, timeout=30)
dst = sqlite3.connect(sys.argv[2])
src.backup(dst); dst.close(); src.close()
PY
}
mkdir -p "$stage/plugins" "$stage/auths"
KB=plugins/cpa-key-billing-state-v1.db
[ -f "$CPA_DIR/$KB" ] && snap "$CPA_DIR/$KB" "$stage/$KB"
tar -C "$CPA_DIR" --exclude "auths/usage-records.db" --exclude "auths/guard-audit.db" --exclude "auths/*.pre-import-*.db" -cf - auths | tar -C "$stage" -xf -
cp -a "$CPA_DIR"/plugins/*.json "$stage/plugins/" 2>/dev/null || true   # plugin state files, e.g. claude-keep-rolling-state.json
[ -d "$CPA_DIR/usage-statistics" ] && tar -C "$CPA_DIR" --exclude '.writer.lock' -cf - usage-statistics | tar -C "$stage" -xf -
# core usage statistics (CPA >= ADR-001); usage-core/usage-records.db (per-request records) is left out on purpose: large and rebuildable
[ -f "$CPA_DIR/usage-core/usage-statistics.db" ] && { mkdir -p "$stage/usage-core"; cp -a "$CPA_DIR/usage-core/usage-statistics.db" "$stage/usage-core/"; }
# machine network traffic history (CPA >= ADR-004), stored beside the statistics DB
[ -f "$CPA_DIR/usage-core/machine-traffic.db" ] && { mkdir -p "$stage/usage-core"; cp -a "$CPA_DIR/usage-core/machine-traffic.db" "$stage/usage-core/"; }
tar -C "$CPA_DIR" --exclude 'secrets/r2-backup.env' --exclude 'secrets/gnupg' --exclude 'secrets/backup-key.fpr' -cf - secrets | tar -C "$stage" -xf -
cp -a "$CPA_DIR/cloudflared" "$stage/" 2>/dev/null || true
cp -a "$CPA_DIR/config.yaml" "$CPA_DIR"/claude-cache-keepalive.*.json "$stage/" 2>/dev/null || true
if [ -d "$HOME/.cli-proxy-api" ]; then mkdir -p "$stage/home-dot-cli-proxy-api"; cp -a "$HOME/.cli-proxy-api/." "$stage/home-dot-cli-proxy-api/"; fi
[ ! -f "$stage/$KB" ] || python3 - "$stage/$KB" <<'PY'
import sqlite3, sys
r = sqlite3.connect(sys.argv[1]).execute("pragma integrity_check").fetchone()[0]
sys.exit(0 if r == "ok" else f"key-billing snapshot integrity: {r}")
PY
# per-site settings (no secrets by design; lines that look like secrets are dropped anyway)
[ -f "$BOX_ENV" ] && grep -viE '^[A-Z_]*(KEY|SECRET|TOKEN|PASS)[A-Z_]*=' "$BOX_ENV" > "$stage/box.env" || true
# what was running, so a restore can rebuild the same code (restore.sh prints it)
{ rev() { git -C "$1" rev-parse --short=12 HEAD 2>/dev/null || echo "?"; }
  echo "cpa_version=$(cat "$CPA_DIR/VERSION" 2>/dev/null || echo "?")"
  echo "cpa_src=${CPA_SOURCE_REPO:-?}@$(rev "${CPA_SRC_DIR:-$HOME/build/cpa}")"
  echo "cpa_bin_sha256=$(sha256sum "$CPA_DIR/bin/cli-proxy-api" 2>/dev/null | cut -c1-16)"
  echo "panel_src=${PANEL_REPO:-?}@$(rev "${PANEL_SRC_DIR:-$HOME/build/panel}")"
  for d in "${PLUGIN_SRC_DIR:-$HOME/build/plugins}"/*/; do [ -d "$d/.git" ] && echo "plugin_src_$(basename "$d")=$(git -C "$d" remote get-url origin 2>/dev/null)@$(rev "$d")"; done
  for f in "$CPA_DIR"/plugins/linux/*/*.so; do [ -f "$f" ] && echo "plugin_so=$(basename "$f") $(sha256sum "$f" | cut -c1-16)"; done
  echo "store_plugins=${CPA_STORE_PLUGINS:-}"
} > "$stage/VERSIONS" 2>/dev/null || true
(cd "$stage" && find . -type f ! -name MANIFEST.sha256 -print0 | sort -z | xargs -0 sha256sum > MANIFEST.sha256)
echo "created=$ts host=$(hostname) cpa=$(curl -s -m3 -o /dev/null -w '%header{x-cpa-version}' http://127.0.0.1:${CPA_PORT:-8317}/ || true)" > "$stage/BACKUP-INFO"

name=cpa-$ts.tar.gz.gpg
tar -C "$work" -cf - cpa-data | gzip -6 | gpg --homedir "$GPGHOME" --batch --quiet --trust-model always \
  --compress-algo none -r "$FPR" -e -o "$work/$name"
size=$(stat -c %s "$work/$name")

"$RCLONE" copyto "$work/$name" "r2:$R2_BUCKET/${R2_PREFIX}daily/$name" --s3-upload-concurrency 4 --retries 5 --low-level-retries 10 -q
if [ "$(date +%u)" = 7 ] || ! "$RCLONE" lsf "r2:$R2_BUCKET/${R2_PREFIX}weekly/" -q 2>/dev/null | grep -q .; then
  "$RCLONE" copyto "r2:$R2_BUCKET/${R2_PREFIX}daily/$name" "r2:$R2_BUCKET/${R2_PREFIX}weekly/$name" -q
fi
# retention (BACKUP_KEEP_DAILY / BACKUP_KEEP_WEEKLY days)
"$RCLONE" delete "r2:$R2_BUCKET/${R2_PREFIX}daily/" --min-age "${BACKUP_KEEP_DAILY:-7}d6h" -q || true
"$RCLONE" delete "r2:$R2_BUCKET/${R2_PREFIX}weekly/" --min-age "$(( ${BACKUP_KEEP_WEEKLY:-28} + 1 ))d" -q || true
"$RCLONE" copyto "$work/$name" "r2:$R2_BUCKET/${R2_PREFIX}latest.tar.gz.gpg" -q 2>/dev/null || true

secs=$(( $(date +%s) - start ))
date +%F > "$CPA_DIR/logs/.last-backup-date"
printf '{"ok":true,"name":"%s","bytes":%s,"seconds":%s,"at":"%s"}\n' "$name" "$size" "$secs" "$(date -Iseconds)" > "$STATE"
log "ok $name $(( size / 1048576 ))MB in ${secs}s"
