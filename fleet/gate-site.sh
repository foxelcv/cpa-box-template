#!/bin/bash
# 放行指标采集（只读，在目标盒子上以 box 运行）。用法: SINCE=<部署时刻 epoch 秒> [BASE_MIN=60] bash gate-site.sh
# 输出一行 JSON：部署以来窗口(cur) 与部署前 BASE_MIN 分钟(base) 的请求数/失败/5xx/429/p95 延迟，部署后 panic 数，是否有非预期重启，verify 结果。
D=/home/box/cli-proxy-api; cd $D || exit 2
SINCE=${SINCE:?}; BASE_MIN=${BASE_MIN:-60}
pid=$(pgrep -u box -f "$D/bin/cli-proxy-api" | head -1)
pstart=$( [ -n "$pid" ] && date -d "$(ps -o lstart= -p $pid)" +%s || echo 0)
sl=$(date -d @$SINCE '+%Y-%m-%d %H:%M:%S')
panics=$(grep -h -E 'panic|fatal error|SIGSEGV' logs/cpa.out logs/main.log 2>/dev/null | awk -v s="[$sl]" '($1" "$2) >= s' | wc -l)
vr=$(bash ${VERIFY:-/tmp/verify-site.sh} 2>/dev/null | grep -o 'RESULT=[A-Z]*' | cut -d= -f2)
SINCE=$SINCE BASE_MIN=$BASE_MIN PSTART=$pstart PANICS=$panics VR=${vr:-UNKNOWN} VER="$(cat VERSION)" python3 - <<'PY'
import os, json, sqlite3, time
e = os.environ; since = int(e["SINCE"]); now = int(time.time()); base0 = since - int(e["BASE_MIN"]) * 60
def win(c, a, b):
    ns = 10**9
    r = c.execute("select count(*), sum(failed) from request_events where at>=? and at<?", (a*ns, b*ns)).fetchone()
    codes = dict(c.execute("select case when x.status_code>=500 then '5xx' when x.status_code=429 then '429' else 'other' end, count(*) "
                           "from request_errors x join request_events r on r.id=x.request_event_id where r.at>=? and r.at<? group by 1", (a*ns, b*ns)).fetchall())
    lat = [x[0] for x in c.execute("select latency_ms from request_events where failed=0 and at>=? and at<? order by latency_ms", (a*ns, b*ns))]
    return {"req": r[0], "failed": r[1] or 0, "e5xx": codes.get("5xx", 0), "e429": codes.get("429", 0),
            "p95_ms": lat[int(len(lat)*0.95)] if lat else 0, "minutes": round((b-a)/60, 1)}
try:
    c = sqlite3.connect("file:/home/box/cli-proxy-api/plugins/cpa-key-billing-state-v1.db?mode=ro", uri=True, timeout=10)
    cur, base = win(c, since, now), win(c, base0, since)
except Exception as x:
    cur = base = {"error": str(x)[:120]}
print(json.dumps({"version": e["VER"], "verify": e["VR"], "panics": int(e["PANICS"]),
                  "restarted_after_deploy": int(e["PSTART"]) > since + 120, "cur": cur, "base": base}))
PY
