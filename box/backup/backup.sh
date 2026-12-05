#!/usr/bin/env bash
# Encrypted CPA data backup to Cloudflare R2.
# Contents: config.yaml, secrets/ (minus backup creds), auths/, key-billing DB (online
# snapshot), usage-statistics/, plugin .so files, keepalive settings, cloudflared/.
# Not included: logs, deploy-backups, src, bin. Encrypted with a public key; the
# private key and its passphrase exist only on the owner's own PC (see windows/).
set -Eeuo pipefail
CPA_DIR=$(cd "$(dirname "$0")" && pwd)
BOX_ENV="${CPA_BOX_ENV:-$HOME/.config/cpa-box/box.env}"; [ -f "$BOX_ENV" ] && . "$BOX_ENV"
export TZ=${LOG_TZ:-Asia/Shanghai}
LOG=$CPA_DIR/logs/backup.log
STATE=$CPA_DIR/logs/backup-state.json
log() { echo "$(date '+%F %T %Z') $*" >> "$LOG"; }
trap 'log "FAILED at line $LINENO"; echo "{\"ok\":false,\"at\":\"$(date -Iseconds)\"}" > "$STATE"' ERR
exec 9>"$CPA_DIR/logs/.backup.lock"; flock -n 9 || { log "skip: another backup is running"; exit 0; }

set -a; . "$CPA_DIR/secrets/r2-backup.env"; set +a
R2_PREFIX=${R2_PREFIX:-}   # per-site folder in the bucket, e.g. "cc-example/" (box.env); empty = bucket root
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
tar -C "$CPA_DIR" -cf - auths | tar -C "$stage" -xf -
cp -a "$CPA_DIR/plugins/linux" "$stage/plugins/" 2>/dev/null || true
cp -a "$CPA_DIR"/plugins/*.json "$stage/plugins/" 2>/dev/null || true   # plugin state files, e.g. claude-keep-rolling-state.json
[ -d "$CPA_DIR/usage-statistics" ] && tar -C "$CPA_DIR" --exclude '.writer.lock' -cf - usage-statistics | tar -C "$stage" -xf -
tar -C "$CPA_DIR" --exclude 'secrets/r2-backup.env' --exclude 'secrets/gnupg' --exclude 'secrets/backup-key.fpr' -cf - secrets | tar -C "$stage" -xf -
cp -a "$CPA_DIR/cloudflared" "$stage/" 2>/dev/null || true
cp -a "$CPA_DIR/config.yaml" "$CPA_DIR"/claude-cache-keepalive.*.json "$stage/" 2>/dev/null || true
if [ -d "$HOME/.cli-proxy-api" ]; then mkdir -p "$stage/home-dot-cli-proxy-api"; cp -a "$HOME/.cli-proxy-api/." "$stage/home-dot-cli-proxy-api/"; fi
[ ! -f "$stage/$KB" ] || python3 - "$stage/$KB" <<'PY'
import sqlite3, sys
r = sqlite3.connect(sys.argv[1]).execute("pragma integrity_check").fetchone()[0]
sys.exit(0 if r == "ok" else f"key-billing snapshot integrity: {r}")
PY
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
