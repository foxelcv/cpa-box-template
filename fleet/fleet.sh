#!/bin/bash
# 统一操作全部站点（任何已加入 tailnet、装了 ~/tailscale 的盒子都能跑；不限定哪个 bot / 哪个账号）。用法:
#   fleet.sh sites                                      站点表（来源：114 推送的 ~/.config/cpa-box/fleet-sites.json，缺失时用内置表）
#   fleet.sh verify [站点...]                          只读自检
#   fleet.sh disk [站点...]                            只读：home/workspace 体积 + 文件数，janitor 预演（会删什么、留什么）
#   fleet.sh clean <站点...|all>                       按规则真删（box-janitor.py clean），之后 verify；记录留在各站 logs/janitor.jsonl，114 每分钟汇总
#   fleet.sh history [站点...]                         各站最近一次清理摘要、心跳、最近换机/暂停记录
#   fleet.sh push <本地文件> <远端路径> <站点>          传文件
#   fleet.sh run <站点> '<命令>'                        在站点上以 box 执行
#   fleet.sh rollout bin <二进制> <站,站,...>           一波并行上线：快照→传文件校验md5→部署→verify，失败的站自动回滚
#   fleet.sh rollout plugin <.so> <站,站,...> <最终文件名> <旧名glob> [插件id 新版本]
#   fleet.sh gate <金丝雀站> [对照站...]                只读：按 release-rules.md 判 PASS / WAIT / FAIL（退出码 0 / 2 / 1）
#   fleet.sh rollback <站> [快照id]                     恢复到快照（默认最近一次 rollout 的快照）
#   fleet.sh versions                                   各站版本、二进制 md5、插件数，输出 markdown 表
H=$(cd "$(dirname "$0")" && pwd)
TS="/home/box/tailscale/tailscale --socket=/home/box/tailscale/tailscaled.sock"
J=""; for c in "$H/../box-janitor.py" "$H/../box/maint/box-janitor.py"; do [ -f "$c" ] && { J=$(cd "$(dirname "$c")" && pwd)/box-janitor.py; break; }; done
declare -A IP
SITES_JSON=${FLEET_SITES:-$HOME/.config/cpa-box/fleet-sites.json}
if [ -s "$SITES_JSON" ] && command -v jq >/dev/null && jq -e '.sites | length > 0' "$SITES_JSON" >/dev/null 2>&1; then
  while read -r n ip; do IP[$n]=$ip; done < <(jq -r '.sites[] | "\(.name) \(.ip)"' "$SITES_JSON")
  ORDER=$(jq -r '[.sites[].name] | join(" ")' "$SITES_JSON"); SRC="114 ($SITES_JSON)"
else  # fallback (2026-12-11); 114 pushes the current list every few minutes
  IP=([api.movo]=100.110.141.35 [cc.movo]=100.96.224.13 [canary.webgo]=100.79.244.30 [ccapi.webgo]=100.72.23.27 [cc.fzgo]=100.124.38.125 [ccapi.fzgo]=100.121.55.9 [cc.webgo]=100.93.213.76)
  ORDER="api.movo cc.movo canary.webgo ccapi.webgo cc.fzgo ccapi.fzgo cc.webgo"; SRC="built-in"
fi
ME=$($TS ip -4 2>/dev/null | head -1)
ST=${FLEET_STATE:-$HOME/fleet-state}; mkdir -p "$ST"
x(){ local s=$1; shift; [ -n "${IP[$s]}" ] || { echo "未知站点 $s（fleet.sh sites 看列表）" >&2; return 2; }
  if [ "${IP[$s]}" = "$ME" ]; then bash -c "$*"; else timeout ${XT:-180} sudo -n $TS ssh box@${IP[$s]} "$*"; fi; }
put(){ x $3 "cat > $2" < "$1"; }
need_j(){ [ -n "$J" ] || { echo "box-janitor.py 不在 $H/.. （装 cpa-box-template 后在 ~/cpa-box-bin）" >&2; exit 2; }; }
sites_arg(){ if [ "$1" = all ] || [ -z "$1" ]; then echo $ORDER; else echo "$@"; fi; }

rollout_one(){ # <站> <kind> <file> <rid> <md5> [plugin args...]
  local s=$1 kind=$2 f=$3 rid=$4 m=$5; shift 5; local rf=/tmp/rollout-$m
  put $H/snap-site.sh /tmp/snap-site.sh $s && put $H/verify-site.sh /tmp/verify-site.sh $s || { echo "STEP=push-scripts"; return 1; }
  x $s "bash /tmp/snap-site.sh save $rid ${3:-}" || { echo "STEP=snapshot"; return 1; }
  [ "$(x $s "md5sum $rf 2>/dev/null | cut -c1-32")" = "$m" ] || put "$f" $rf $s
  [ "$(x $s "md5sum $rf | cut -c1-32")" = "$m" ] || { echo "STEP=md5 不一致"; return 1; }
  if [ $kind = bin ]; then put $H/deploy-bin.sh /tmp/deploy-bin.sh $s && x $s "bash /tmp/deploy-bin.sh $rf" || { echo "STEP=deploy"; return 1; }
  else put $H/deploy-plugin.sh /tmp/deploy-plugin.sh $s && x $s "bash /tmp/deploy-plugin.sh $rf $*" || { echo "STEP=deploy"; return 1; }; fi
  sleep 3; x $s 'bash /tmp/verify-site.sh' || { echo "STEP=verify"; return 1; }
}

case $1 in
  sites) echo "来源: $SRC"; for s in $ORDER; do echo "$s ${IP[$s]}"; done;;
  verify) shift; for s in ${@:-$ORDER}; do echo "== $s"; x $s 'bash -s' < $H/verify-site.sh; done;;
  disk) shift; need_j; mkdir -p "$ST/janitor"; t=$(date +%Y%m%d-%H%M%S)
    for s in $(sites_arg "$@"); do o="$ST/janitor/$t-$s-dry.txt"
      XT=${XT:-900} x $s 'python3 - clean --dry-run' < "$J" > "$o" 2>&1 || echo "!! $s 失败（见 $o）"; cat "$o"; done
    echo "预演结果已存 $ST/janitor/$t-*-dry.txt；各站决定也写在其 ~/cli-proxy-api/logs/janitor.jsonl";;
  clean) shift; need_j; [ -n "$1" ] || { echo "要给站点名或 all"; exit 2; }; mkdir -p "$ST/janitor"; t=$(date +%Y%m%d-%H%M%S)
    for s in $(sites_arg "$@"); do o="$ST/janitor/$t-$s-clean.txt"; echo "== $s"
      XT=${XT:-1800} x $s 'python3 - clean' < "$J" > "$o" 2>&1; rc=$?; cat "$o"
      x $s 'TZ=Asia/Shanghai date +%F > ~/cli-proxy-api/logs/.last-janitor-date' 2>/dev/null
      echo "-- verify $s"; x $s 'bash -s' < $H/verify-site.sh | tail -3; [ $rc = 0 ] || echo "!! $s janitor rc=$rc"; done;;
  history) shift; need_j; for s in ${@:-$ORDER}; do echo "== $s"; XT=60 x $s 'python3 - report' < "$J" | python3 -c '
import json, sys, time
d = json.load(sys.stdin); hb = d.get("heartbeat")
print("  heartbeat: %s" % (("%ds ago" % (time.time() - hb)) if hb else "none"))
j = d.get("janitor_last") or {}
if j:
    fr = sum(v["bytes"] for k, v in j.get("by_rule", {}).items() if k.endswith("/deleted") or k.endswith("/would_delete"))
    print("  last janitor: %s %s, %s freed/would free %.0fM" % (j.get("ts"), j.get("mode"), j.get("run"), fr / 2**20))
for r in d.get("swap_tail", [])[-6:]:
    if r.get("event") == "pause": print("  pause  %s gap %ss" % (r.get("ts"), r.get("gap_s")))
    else:
        c = r.get("copy_in") or {}
        print("  boot   %s host=%s downtime=%ss copy-in %s/%s files %ss seed=%s" % (r.get("btime_local"), r.get("host"), r.get("downtime_s"), c.get("outcome"), c.get("total"), c.get("secs"), c.get("seedSource")))
' 2>/dev/null || echo "  (no data)"; done;;
  push) put "$2" "$3" $4 && x $4 "md5sum $3";;
  run) s=$2; shift 2; x $s "$*";;
  rollout)
    kind=$2 f=$3 sites=${4//,/ }; shift 4
    [ "$kind" = bin ] || [ "$kind" = plugin ] || { echo "kind 只能是 bin 或 plugin"; exit 2; }
    [ -f "$f" ] || { echo "文件不存在: $f"; exit 2; }
    m=$(md5sum "$f" | cut -c1-32); rid=$(date +%Y%m%d-%H%M%S)-${m:0:8}; L=$ST/rollout-$rid; mkdir -p $L
    echo "rollout $rid kind=$kind md5=$m sites: $sites  日志: $L"
    for s in $sites; do ( rollout_one $s $kind "$f" $rid $m "$@" > $L/$s.log 2>&1; echo $? > $L/$s.rc ) & done; wait
    bad=""; for s in $sites; do r=$(cat $L/$s.rc); line=$(grep -E '^(old=|up:)' $L/$s.log | tail -1); res=$(grep -o 'RESULT=[A-Z]*' $L/$s.log | tail -1)
      echo "$s rc=$r ${res:-RESULT=?} $line $(grep '^STEP=' $L/$s.log)"; [ "$r" = 0 ] && [ "$res" = RESULT=OK ] || bad="$bad $s"; done
    printf 'RID=%s\nKIND=%s\nMD5=%s\nSITES="%s"\nDEPLOYED_AT=%s\n' $rid $kind $m "$sites" $(date +%s) > $L/state.env; cp $L/state.env $ST/last-rollout.env
    if [ -n "$bad" ]; then echo "!! 失败站点:$bad  → 自动回滚这些站"; for s in $bad; do echo "== rollback $s"; x $s "bash /tmp/snap-site.sh restore $rid" && x $s 'bash /tmp/verify-site.sh' | tail -1; done; exit 1; fi
    echo "本波全部 OK。快照 id=$rid（fleet.sh rollback <站> 可回退）";;
  gate)
    c=$2; shift 2; . $ST/last-rollout.env 2>/dev/null; since=${SINCE:-$DEPLOYED_AT}; [ -n "$since" ] || { echo "没有 SINCE / last-rollout.env"; exit 2; }
    export XT=${XT:-45}; q(){ put $H/verify-site.sh /tmp/verify-site.sh $1 >/dev/null; x $1 "SINCE=$since BASE_MIN=${BASE_MIN:-60} bash -s" < $H/gate-site.sh; }
    { echo "{\"canary\": \"$c\", \"since\": $since, \"sites\": {"; first=1
      for s in $c "$@"; do j=$(q $s | tail -1); [ -n "$j" ] || j='{"error":"no output"}'; [ $first = 1 ] || echo ,; first=0; echo "\"$s\": $j"; done; echo "}}"; } > $ST/gate-last.json
    python3 $H/gate-judge.py $ST/gate-last.json;;
  rollback) s=$2; . $ST/last-rollout.env 2>/dev/null; id=${3:-$RID}; put $H/snap-site.sh /tmp/snap-site.sh $s; x $s "bash /tmp/snap-site.sh restore $id"; put $H/verify-site.sh /tmp/verify-site.sh $s; x $s 'bash /tmp/verify-site.sh' | tail -1;;
  versions) echo "| 站点 | 版本 | 二进制 md5 | 插件 .so | 查询时间 |"; echo "|---|---|---|---|---|"
    for s in $ORDER; do r=$(XT=30 x $s 'cd ~/cli-proxy-api && echo "$(cat VERSION) | $(md5sum bin/cli-proxy-api | cut -c1-12) | $(ls plugins/linux/amd64/*.so | wc -l)"' 2>/dev/null || echo "连不上 | - | -"); echo "| $s | $r | $(TZ=Asia/Shanghai date '+%m-%d %H:%M') 北京 |"; done;;
  *) sed -n 2,15p "$0";;
esac
