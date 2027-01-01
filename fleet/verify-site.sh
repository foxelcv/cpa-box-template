#!/bin/bash
# 只读自检：在目标盒子上以 box 用户运行。不打印任何密钥。
D=/home/box/cli-proxy-api; cd $D || exit 2
ok=0; warn(){ echo "WARN $*"; ok=1; }
ver=$(cat VERSION 2>/dev/null); pid=$(pgrep -u box -f "$D/bin/cli-proxy-api" | head -1)
code=$(curl -s -o /dev/null -w '%{http_code}' http://127.0.0.1:8317/v1/models)
echo "version=$ver pid=${pid:-none} http=$code"
[ -n "$pid" ] || warn "CPA 进程不在"; [ "$code" = 401 ] || [ "$code" = 200 ] || warn "/v1/models 返回 $code"
cgo=$(go version -m bin/cli-proxy-api 2>/dev/null | grep -o 'CGO_ENABLED=[01]'); echo "build=${cgo:-unknown(no go)}"
[ "$cgo" = CGO_ENABLED=0 ] && warn "二进制是 CGO_ENABLED=0，插件无法加载"
n=$(ls plugins/linux/amd64/*.so 2>/dev/null | wc -l)
# 只看当前进程启动以来的注册/失败（热重载只会注册单个插件，不能按"最近一秒"统计）
since=$( [ -n "$pid" ] && date -d "$(ps -o lstart= -p $pid) 5 minutes ago" '+%Y-%m-%d %H:%M:%S' || echo 0000)  # 进程启动时间可能晚于其插件日志，留 5 分钟余量
plog(){ grep -h -E "$1" logs/cpa.out logs/main.log 2>/dev/null | awk -v s="[$since]" '($1" "$2) >= s'; }
last=$(plog "pluginhost: (plugin registered|failed to load plugin)" | sort | tail -1 | cut -c2-17)
reg=$(plog "pluginhost: plugin registered" | grep -o 'plugin_id=[^ ]*' | sort -u | wc -l)
fail=$(plog "failed to load plugin" | grep -o 'plugin [^ ]* from' | sort -u | wc -l)
echo "plugins: so=$n registered=$reg failed=$fail (最近一次加载 $last 盒子本地时间)"
[ "$fail" = 0 ] || warn "有插件加载失败"; [ "$reg" -ge "$n" ] || warn "注册数少于 .so 数"
pgrep -u box -f watchdog.sh >/dev/null || warn "看门狗不在"; pgrep -u box -f "cloudflared.*tunnel" >/dev/null || warn "cloudflared 不在"
[ -f .watchdog-stopped ] && warn "存在 .watchdog-stopped"
grep -n "disable-auto-update-panel" config.yaml | grep -q true || warn "面板自动更新未关闭"
# 前端绑定(cpa-key-billing credential_ids) 与后端凭证分组(credential_group) 是否一致；只读，不打印密钥
if [ -f secrets/management-secret ] && [ "$code" = 401 -o "$code" = 200 ]; then
  kg=$(python3 - --summary 2>/dev/null <<'PYEOF'
#!/usr/bin/env python3
"""Compare each API key's cpa-key-billing credential allowlist with CPA host credential groups.
Prints keys masked to their last 4 chars and accounts by email. Never prints secrets.
missing = bound in plugin but auth file lacks the key's host group (not routable)
extra   = auth file carries the key's group but plugin does not bind it (routable by host, filtered by plugin)"""
import hashlib, json, os, glob, sys, urllib.error, urllib.request
D = os.path.expanduser("~/cli-proxy-api")
SEC = open(f"{D}/secrets/management-secret").read().strip()
BASE = "http://127.0.0.1:8317"
def call(method, path, body=None):
    req = urllib.request.Request(BASE + path, method=method, data=None if body is None else json.dumps(body).encode(),
                                 headers={"Authorization": "Bearer " + SEC, "Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=20) as r: return json.load(r)
def access(field, unset):
    """config access.<field>. CPA answers 404 not_found for a field that is not set; any other error is fatal."""
    try: return call("GET", "/v8/management/config/access/" + field) or unset
    except urllib.error.HTTPError as e:
        if e.code == 404 and b'"not_found"' in e.read(): return unset
        raise
def scope(k): return hashlib.sha256(("cli-proxy-api:caller-scope:v1\x00" + k.strip()).encode()).hexdigest()
def fp(name): return "sha256:" + hashlib.sha256(("cpa-key-billing:credential:v1\x00" + name).encode()).hexdigest()
def mask(k): return "***" + k.strip()[-4:]
def groups_of(meta):
    out = []
    for f in ("credential_group", "credential-group", "credential_groups", "credential-groups"):
        v = meta.get(f)
        for g in ([v] if isinstance(v, str) else v if isinstance(v, list) else []):
            if isinstance(g, str) and g.strip() and g.strip() not in out: out.append(g.strip())
    return out
files = {}
for p in glob.glob(f"{D}/auths/*.json"):
    try: meta = json.load(open(p))
    except Exception: continue
    name = os.path.basename(p)
    files[fp(name)] = {"name": name, "email": meta.get("email") or name, "groups": groups_of(meta), "disabled": bool(meta.get("disabled"))}
keys = access("api-keys", [])
kg = access("api-key-credential-groups", {})
views = {v["scope"]: v for v in (call("GET", "/v0/management/plugins/cpa-key-billing/keys").get("keys") or []) if v.get("scope")}
bad = 0; notes = 0
quiet = "--summary" in sys.argv
_print = print
def print(*a):
    if not quiet: _print(*a)
for k in keys:
    v = views.get(scope(k), {})
    ids = (v.get("route_bindings") or {}).get("credential_ids") or []
    hg = kg.get(k) or []
    label = (v.get("label") or "").split("--")[0]
    head = f"{mask(k)} [{label}] host={hg or '-'} bound={len(ids)}"
    if not ids:
        print(head, "plugin: no credential allowlist" + ("" if hg else "  (no host group: all accounts)")); continue
    if not hg: print(head, "NOTE no host group -> host lets every account through, only the plugin narrows"); notes += 1; continue
    if len(hg) > 1: print(head, "NOTE several host groups, not checked"); notes += 1; continue
    g = hg[0]
    stale = [i for i in ids if i not in files]
    if stale: print(head, f"NOTE {len(stale)} bound ids have no auth file (deleted accounts)"); notes += 1
    missing = [files[i]["email"] for i in ids if i in files and g not in files[i]["groups"]]
    extra = [f["email"] for i, f in files.items() if g in f["groups"] and i not in ids]
    status = "OK" if not missing and not extra else "MISMATCH"
    if status != "OK": bad += 1
    print(head, status)
    for e in missing: print("    missing:", e)
    for e in extra: print("    extra:  ", e)
_print(f"key-groups: keys={len(keys)} mismatch={bad} notes={notes}")
sys.exit(1 if bad else 0)

PYEOF
) ; kgrc=$?; echo "${kg:-key-groups: 检查失败}"; [ $kgrc = 0 ] || warn "key 绑定账号与后端分组不一致（python3 /tmp/audit-key-groups.py 看明细，或面板 key 列表点「同步」）"
fi
[ -f logs/backup-state.json ] && echo "backup: $(tr -d '\n' < logs/backup-state.json | cut -c1-160)" || echo "backup: 未配置"
echo "disk: $(df -h $D | awk 'NR==2{print $4" free, "$5" used"}')  tz: $(date +%Z)"
[ $ok = 0 ] && echo RESULT=OK || echo RESULT=WARN; exit $ok
