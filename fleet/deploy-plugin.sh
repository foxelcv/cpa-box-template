#!/usr/bin/env bash
# Usage: deploy-plugin.sh <new .so path on this box> <final filename> <old-name-glob> [<plugin id> <new version>]
# Backs up matching old .so files to plugin-backups/, installs the new file, restarts CPA via cpa.pid and reports downtime.
# With a plugin id and version, also backs up config.yaml and rewrites that plugin's store.version: CPA silently skips a
# plugin whose .so version differs from a configured store.version (no "failed to load" line).
set -euo pipefail
NEW="$1"; NAME="$2"; GLOB="$3"
D=~/cli-proxy-api; P=$D/plugins/linux/amd64; B=$D/plugin-backups; ts=$(date +%Y%m%d-%H%M%S)
mkdir -p "$B"
install -m 755 "$NEW" "$P/.$NAME.tmp"
for f in $P/$GLOB; do [ -e "$f" ] && [ "$(basename "$f")" != "$NAME" ] && mv "$f" "$B/$(basename "$f").$ts" && echo "backup: $B/$(basename "$f").$ts"; done
mv -f "$P/.$NAME.tmp" "$P/$NAME"
if [ -n "${4:-}" ] && grep -q "id: $4\$" $D/config.yaml; then
  cp -a $D/config.yaml "$D/config.yaml.bak-$ts-$4"; echo "config backup: config.yaml.bak-$ts-$4"
  PID_="$4" VER_="$5" python3 - <<'PY'
import os, re
p = os.path.expanduser("~/cli-proxy-api/config.yaml"); s = open(p).read()
i = s.index("id: " + os.environ["PID_"] + "\n")
m = re.compile(r"^(\s+version: ).*$", re.M).search(s, i)
s = s[:m.start()] + m.group(1) + os.environ["VER_"] + s[m.end():]
open(p, "w").write(s); print("store.version ->", os.environ["VER_"])
PY
fi
old=$(cat $D/cpa.pid); start=$(date +%s%3N); kill -TERM "$old"
for i in $(seq 1 600); do
  sleep 0.1
  new=$(cat $D/cpa.pid 2>/dev/null || true)
  code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 1 http://127.0.0.1:8317/v1/models || true)
  if [ "$new" != "$old" ] && { [ "$code" = 401 ] || [ "$code" = 200 ]; }; then echo "up: pid=$new http=$code downtime_ms=$(( $(date +%s%3N)-start ))"; exit 0; fi
done
echo "FAILED to come back"; exit 1
