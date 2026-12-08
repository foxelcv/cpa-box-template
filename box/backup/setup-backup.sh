#!/usr/bin/env bash
# Optional: daily encrypted CPA backup to Cloudflare R2.
#   R2_ACCESS_KEY_ID=... R2_SECRET_ACCESS_KEY=... R2_ENDPOINT=https://<account>.r2.cloudflarestorage.com \
#   [R2_BUCKET=cpa-backups] ./box/backup/setup-backup.sh <public-key.asc> [--now]
# - the public key is the owner's gpg key (windows/new-backup-key.ps1 makes one); the private key never comes here
# - writes $CPA_DIR/secrets/r2-backup.env (600) and imports the key into $CPA_DIR/secrets/gnupg
# - installs rclone into $CPA_DIR/bin, backup.sh + backup-scheduler.sh into $CPA_DIR, starts the scheduler
#   (boot-services.sh relaunches it on every boot). --now also runs one backup and shows the result.
# Re-run any time to rotate the R2 token or the key (existing values are kept for unset variables).
set -euo pipefail
R="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BOX_ENV="${CPA_BOX_ENV:-$HOME/.config/cpa-box/box.env}"; [ -f "$BOX_ENV" ] && . "$BOX_ENV"
CPA_DIR=${CPA_DIR:-$HOME/cli-proxy-api}; S=$CPA_DIR/secrets; ENVF=$S/r2-backup.env
PUB=""; NOW=0; for a in "$@"; do case "$a" in --now) NOW=1;; -h|--help) sed -n '2,10p' "$0"; exit 0;; *) PUB=$a;; esac; done
[ -d "$CPA_DIR" ] || { echo "no $CPA_DIR: run install.sh first" >&2; exit 1; }
mkdir -p "$S" "$CPA_DIR/bin" "$CPA_DIR/logs"; chmod 700 "$S"
# 1. R2 credentials (env vars override what is already stored)
if [ -s "$ENVF" ]; then set -a; . "$ENVF"; set +a; fi
for v in R2_ACCESS_KEY_ID R2_SECRET_ACCESS_KEY R2_ENDPOINT; do [ -n "${!v:-}" ] || { echo "missing $v (env var)" >&2; exit 1; }; done
R2_BUCKET=${R2_BUCKET:-cpa-backups}
clean() { printf '%s' "$1" | tr -d '\r\n\357\273\277 '; }
( umask 077; printf 'R2_ACCESS_KEY_ID=%s\nR2_SECRET_ACCESS_KEY=%s\nR2_ENDPOINT=%s\nR2_BUCKET=%s\n' \
  "$(clean "$R2_ACCESS_KEY_ID")" "$(clean "$R2_SECRET_ACCESS_KEY")" "$(clean "$R2_ENDPOINT")" "$(clean "$R2_BUCKET")" > "$ENVF" )
echo "R2 credentials -> $ENVF (bucket $R2_BUCKET)"
# 2. gpg + public key
command -v gpg >/dev/null || sudo -n DEBIAN_FRONTEND=noninteractive apt-get install -y -qq gnupg >/dev/null
G=$S/gnupg; mkdir -p "$G"; chmod 700 "$G"
if [ -n "$PUB" ]; then
  [ -s "$PUB" ] || { echo "public key file $PUB not found" >&2; exit 1; }
  sed '1s/^\xEF\xBB\xBF//' "$PUB" | tr -d '\r' > "$S/backup-public.asc"
  grep -q 'PRIVATE KEY' "$S/backup-public.asc" && { rm -f "$S/backup-public.asc"; echo "that is a PRIVATE key: only the public key belongs on the box" >&2; exit 1; }
  gpg --homedir "$G" --batch --quiet --import "$S/backup-public.asc"
  gpg --homedir "$G" --batch --with-colons --show-keys "$S/backup-public.asc" | awk -F: '/^fpr:/{print $10; exit}' > "$S/backup-key.fpr"
fi
[ -s "$S/backup-key.fpr" ] || { echo "no public key yet: pass <public-key.asc>" >&2; exit 1; }
echo "encrypting to key $(cat "$S/backup-key.fpr")"
# 3. rclone (static binary, kept in $CPA_DIR/bin so it survives a box reset)
if [ ! -x "$CPA_DIR/bin/rclone" ]; then
  case "$(uname -m)" in x86_64) A=amd64;; aarch64|arm64) A=arm64;; *) echo "unsupported arch" >&2; exit 1;; esac
  T=$(mktemp -d); curl -fsSL -o "$T/r.zip" "https://downloads.rclone.org/rclone-current-linux-$A.zip"
  python3 - "$T/r.zip" "$CPA_DIR/bin/rclone" <<'PY'
import sys, zipfile
z = zipfile.ZipFile(sys.argv[1]); n = next(i for i in z.namelist() if i.endswith('/rclone'))
open(sys.argv[2], 'wb').write(z.read(n))
PY
  chmod 755 "$CPA_DIR/bin/rclone"; rm -rf "$T"
fi
echo "$("$CPA_DIR/bin/rclone" version | head -1)"
# 4. check the bucket is reachable with these credentials
set -a; . "$ENVF"; set +a
RCLONE_CONFIG=/dev/null RCLONE_CONFIG_R2_TYPE=s3 RCLONE_CONFIG_R2_PROVIDER=Cloudflare RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" \
  RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" RCLONE_CONFIG_R2_ENDPOINT="$R2_ENDPOINT" RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true \
  "$CPA_DIR/bin/rclone" lsf "r2:$R2_BUCKET" -q >/dev/null || { echo "cannot list r2:$R2_BUCKET (token scope / endpoint / bucket name?)" >&2; exit 1; }
echo "bucket r2:$R2_BUCKET reachable"
# 4b. per-site folder: empty R2_PREFIX = <CF_HOSTNAME slug>/ (written to box.env); refuse a folder another box already fills
if [ -z "${R2_PREFIX:-}" ]; then
  [ -n "${CF_HOSTNAME:-}" ] || { echo "set R2_PREFIX (e.g. \"cc-example/\") or CF_HOSTNAME in $BOX_ENV: backups never go to the bucket root" >&2; exit 1; }
  R2_PREFIX="$(printf '%s' "$CF_HOSTNAME" | tr 'A-Z.' 'a-z-' | tr -cd 'a-z0-9-')/"
  if grep -qE '^R2_PREFIX=("")?([[:space:]]|$)' "$BOX_ENV" 2>/dev/null; then sed -i -E "s|^R2_PREFIX=(\"\")?([[:space:]]\|$)|R2_PREFIX=\"$R2_PREFIX\"\2|" "$BOX_ENV"
  else printf 'R2_PREFIX="%s"\n' "$R2_PREFIX" >> "$BOX_ENV"; fi
  grep -q "^R2_PREFIX=\"$R2_PREFIX\"" "$BOX_ENV" || { echo "could not write R2_PREFIX to $BOX_ENV" >&2; exit 1; }
fi
case "$R2_PREFIX" in */) ;; *) R2_PREFIX="$R2_PREFIX/";; esac
if [ ! -s "$CPA_DIR/logs/backup-state.json" ] && [ "${R2_PREFIX_REUSE:-0}" != 1 ] && \
   RCLONE_CONFIG=/dev/null RCLONE_CONFIG_R2_TYPE=s3 RCLONE_CONFIG_R2_PROVIDER=Cloudflare RCLONE_CONFIG_R2_ACCESS_KEY_ID="$R2_ACCESS_KEY_ID" \
   RCLONE_CONFIG_R2_SECRET_ACCESS_KEY="$R2_SECRET_ACCESS_KEY" RCLONE_CONFIG_R2_ENDPOINT="$R2_ENDPOINT" RCLONE_CONFIG_R2_NO_CHECK_BUCKET=true \
   "$CPA_DIR/bin/rclone" lsf "r2:$R2_BUCKET/$R2_PREFIX" -q 2>/dev/null | grep -q .; then
  echo "REFUSED: r2:$R2_BUCKET/$R2_PREFIX already holds backups and this box has never backed up: it looks like another site's folder." >&2
  echo "  Set a unique R2_PREFIX in $BOX_ENV. Only when this box takes over that site (restore/migration): R2_PREFIX_REUSE=1 $0 ..." >&2
  exit 1
fi
echo "backup folder r2:$R2_BUCKET/$R2_PREFIX"
# 5. scripts + scheduler
install -m 755 "$R/backup.sh" "$R/backup-scheduler.sh" "$CPA_DIR/"
rm -f "$CPA_DIR/.backup-scheduler-stopped"
env -i HOME="$HOME" USER="$(id -un)" LANG=C.UTF-8 PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  setsid -f /bin/bash "$CPA_DIR/backup-scheduler.sh" </dev/null >/dev/null 2>&1
echo "scheduler running: daily after ${BACKUP_HOUR:-4}:00 ${LOG_TZ:-Asia/Shanghai} (catch-up if the box was off)"
if [ $NOW = 1 ]; then
  if bash "$CPA_DIR/backup.sh"; then tail -1 "$CPA_DIR/logs/backup.log"; else echo "backup FAILED:"; tail -5 "$CPA_DIR/logs/backup.log"; exit 1; fi
fi
