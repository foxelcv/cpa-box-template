#!/bin/bash
# 部署前快照 / 一键回滚（在目标盒子上以 box 运行）。由 fleet.sh rollout 调用，也可手动：
#   snap-site.sh save <快照id> [插件id]   保存 bin、VERSION、全部插件 .so；给插件 id 时另记它在 config.yaml 里的 store.version
#   snap-site.sh restore <快照id>         恢复上述内容（不整份覆盖 config.yaml，只改回那个插件的 version），TERM 重启并等恢复
#   snap-site.sh list
# 只保留最近 3 个快照。不打印任何密钥。
set -euo pipefail
D=/home/box/cli-proxy-api; S=$D/rollout-snap; P=$D/plugins/linux/amd64; ts=$(date +%Y%m%d-%H%M%S)
cmd=${1:-list}; id=${2:-}
setver(){ PID_="$1" VER_="$2" python3 - <<'PY'
import os, re
p = "/home/box/cli-proxy-api/config.yaml"; s = open(p).read()
i = s.index("id: " + os.environ["PID_"] + "\n")
m = re.compile(r"^(\s+version: ).*$", re.M).search(s, i)
s = s[:m.start()] + m.group(1) + os.environ["VER_"] + s[m.end():]
open(p, "w").write(s); print("store.version ->", os.environ["VER_"])
PY
}
restart(){
  old=$(cat $D/cpa.pid 2>/dev/null || pgrep -u box -f "$D/bin/cli-proxy-api" | head -1); start=$(date +%s%3N); kill -TERM "$old"
  for i in $(seq 1 600); do sleep 0.1
    new=$(cat $D/cpa.pid 2>/dev/null || true); code=$(curl -s -o /dev/null -w '%{http_code}' --max-time 1 http://127.0.0.1:8317/v1/models || true)
    if [ "$new" != "$old" ] && { [ "$code" = 401 ] || [ "$code" = 200 ]; }; then echo "up: pid=$new http=$code downtime_ms=$(( $(date +%s%3N)-start ))"; return 0; fi
  done; echo "FAILED to come back"; return 1
}
case $cmd in
  save)
    [ -n "$id" ] || { echo "need id"; exit 2; }
    free=$(df -Pm $D | awk 'NR==2{print $4}'); [ "$free" -gt 1024 ] || { echo "磁盘剩余 ${free}MB 不足 1GB，不做快照"; exit 3; }
    mkdir -p $S/$id/plugins; cp -a $D/bin/cli-proxy-api $D/VERSION $S/$id/; cp -a $P/*.so $S/$id/plugins/ 2>/dev/null || true
    if [ -n "${3:-}" ] && grep -q "id: $3\$" $D/config.yaml; then
      v=$(awk -v id="id: $3" '$0 ~ id"$"{f=1} f && /^ +version: /{sub(/^ +version: /,""); print; exit}' $D/config.yaml)
      printf '%s\t%s\n' "$3" "$v" > $S/$id/plugin-version
    fi
    ls -1dt $S/*/ | tail -n +4 | xargs -r rm -rf
    echo "snap saved: $S/$id version=$(cat $D/VERSION) so=$(ls $S/$id/plugins | wc -l)";;
  restore)
    [ -d $S/$id ] || { echo "no snap $id"; exit 2; }
    install -m 755 $S/$id/cli-proxy-api $D/bin/cli-proxy-api.new && mv -f $D/bin/cli-proxy-api.new $D/bin/cli-proxy-api; cp -a $S/$id/VERSION $D/VERSION
    mkdir -p $D/plugin-backups
    for f in $P/*.so; do [ -e "$f" ] || continue; b=$(basename "$f"); if ! cmp -s "$f" "$S/$id/plugins/$b"; then mv "$f" "$D/plugin-backups/$b.rolledback.$ts"; fi; done
    for f in $S/$id/plugins/*.so; do [ -e "$f" ] || continue; b=$(basename "$f"); [ -e "$P/$b" ] || install -m 755 "$f" "$P/$b"; done
    if [ -f $S/$id/plugin-version ]; then cp -a $D/config.yaml "$D/config.yaml.bak-$ts-pre-rollback"; IFS=$'\t' read -r pid ver < $S/$id/plugin-version; setver "$pid" "$ver"; fi
    echo "restored to $(cat $D/VERSION)"; restart;;
  list) ls -1dt $S/*/ 2>/dev/null | while read d; do echo "$(basename $d) $(cat $d/VERSION) so=$(ls $d/plugins | wc -l)"; done;;
esac
