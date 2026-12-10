#!/usr/bin/env python3
"""fleet.sh gate 的判定。规则见 fleet/release-rules.md。阈值可用环境变量覆盖。
FAIL（立刻回滚）: verify 不是 OK / 部署后有 panic / 部署后非预期重启 /
                 失败率明显高于参照（> max(2×参照, 参照+5个百分点)，且当前窗口 ≥30 个请求）/ 5xx 同理
WAIT（继续观察）: 部署后不足 GATE_MIN_MIN 分钟，或请求数不足 GATE_MIN_REQ
PASS: 以上都不是。p95 延迟超过参照 2 倍且多 2 秒只提示，不拦。
参照 = 对照站同一时段（还在跑旧版）合并，与金丝雀自己部署前 BASE_MIN 分钟，取两者较高者（宁可少误判回滚）。"""
import json, os, sys, time
MIN_REQ = int(os.environ.get("GATE_MIN_REQ", 200)); MIN_MIN = float(os.environ.get("GATE_MIN_MIN", 20))
d = json.load(open(sys.argv[1])); c = d["canary"]; S = d["sites"]; k = S.get(c, {})
def rate(w, f): return (w.get(f, 0) / w["req"]) if w.get("req") else None
def pool(ws):
    t = {"req": 0, "failed": 0, "e5xx": 0}
    for w in ws:
        for f in t: t[f] += w.get(f, 0) or 0
    return t
peers = pool([v["cur"] for s, v in S.items() if s != c and isinstance(v.get("cur"), dict) and "error" not in v["cur"]])
cur, base = k.get("cur", {}), k.get("base", {})
why, verdict = [], "PASS"
def fail(m):
    global verdict; verdict = "FAIL"; why.append("FAIL " + m)
if "error" in k or "error" in cur: fail("金丝雀指标取不到: " + str(k.get("error") or cur.get("error")))
else:
    if k.get("verify") != "OK": fail(f"verify={k.get('verify')}")
    if k.get("panics"): fail(f"部署后 panic/fatal {k['panics']} 行")
    if k.get("restarted_after_deploy"): fail("部署后进程又重启过")
    for f, name in (("failed", "失败率"), ("e5xx", "5xx 比例")):
        refs = [r for r in (rate(peers, f) if peers["req"] >= 50 else None, rate(base, f) if base.get("req", 0) >= 50 else None) if r is not None]
        ref = max(refs) if refs else 0.0
        now = rate(cur, f)
        lim = max(2 * ref, ref + 0.05) if refs else 0.10
        if now is not None and cur["req"] >= 30 and now > lim: fail(f"{name} {now:.1%} > 上限 {lim:.1%}（参照 {ref:.1%}）")
        else: why.append(f"ok {name} {0 if now is None else now:.1%}（上限 {lim:.1%}）")
    if base.get("p95_ms") and cur.get("p95_ms", 0) > max(2 * base["p95_ms"], base["p95_ms"] + 2000): why.append(f"注意 p95 {cur['p95_ms']}ms，部署前 {base['p95_ms']}ms")
    mins = (time.time() - d["since"]) / 60
    if verdict == "PASS" and (mins < MIN_MIN or cur.get("req", 0) < MIN_REQ):
        verdict = "WAIT"; why.append(f"WAIT 已 {mins:.0f}/{MIN_MIN:.0f} 分钟，请求 {cur.get('req', 0)}/{MIN_REQ}")
print(f"canary={c} version={k.get('version')} cur={cur} base={base} peers={peers}")
for w in why: print("  " + w)
print("GATE=" + verdict); sys.exit({"PASS": 0, "WAIT": 2, "FAIL": 1}[verdict])
