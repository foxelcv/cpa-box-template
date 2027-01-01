#!/usr/bin/env python3
"""cpa-acct: config-driven onboarding of CPA accounts -> dedicated API key.

One spec entry = one API key bound to one or more auth files (accounts):
  CPA:          access.api-keys + api-key-credential-groups (key -> credential group)
  auth files:   credential_group, note, subscription, panel group (ui.group)
  key-billing:  label, concurrency, plan, credential whitelist (route_bindings.credential_ids)
  key file:     ~/cli-proxy-api/secrets/keys/<key_file>.key (0600); re-running reuses it (idempotent)

Default is a dry run (prints the plan). Add --apply to execute. Full keys are never printed.

  cpa-acct onboard SPEC.yaml [--apply] [--test]
  cpa-acct onboard --account a@x.com [--account b@x.com] [--group 客] [--concurrency 10] [--plan NAME]
                   [--sub-start YYYY-MM-DD] [--team] [--trial-days N --trial-until YYYY-MM-DD] [--credential-group G]
                   [--label L] [--auth-mode setup-token自动授权] [--per-account] [--apply] [--test]
  cpa-acct list
  cpa-acct verify
Spec format: box/cpa/cpa-acct.example.yaml (installed next to the script).
"""
import argparse, datetime as dt, hashlib, json, os, re, secrets, shutil, string, sys, time, urllib.error, urllib.request

HOME = os.path.expanduser("~")
CPA_DIR = os.environ.get("CPA_DIR", os.path.join(HOME, "cli-proxy-api"))
BASE = os.environ.get("CPA_BASE", "http://127.0.0.1:8317")
MGMT_KEY_FILE = os.path.join(CPA_DIR, "secrets", "management-secret")
KEYS_DIR = os.path.join(CPA_DIR, "secrets", "keys")
BACKUP_ROOT = os.path.join(HOME, "backup", "auth-edits")
PLUGIN = "/v0/management/plugins/cpa-key-billing"   # plugin routes stay under /v0
CONFIG = "/v8/management/config"
CN = dt.timezone(dt.timedelta(hours=8))
DATE_RX = re.compile(r"^\d{4}-\d{2}-\d{2}$")

def today(): return dt.datetime.now(CN).strftime("%Y-%m-%d")
def die(msg): print("ERROR:", msg, file=sys.stderr); sys.exit(2)
def preview(k): return k[:6] + "…" + k[-4:]
def caller_scope(k): return hashlib.sha256(b"cli-proxy-api:caller-scope:v1\x00" + k.strip().encode()).hexdigest()
def cred_ref(name): return "sha256:" + hashlib.sha256(b"cpa-key-billing:credential:v1\x00" + name.encode()).hexdigest()

class API:
    def __init__(self):
        try: self.key = open(MGMT_KEY_FILE).read().strip()
        except OSError: die(f"management secret not found: {MGMT_KEY_FILE}")
        self.etag = None                          # ETag of the last response
    def call(self, method, path, body=None, auth=None, ok=(200, 201), if_match=None):
        data = json.dumps(body, ensure_ascii=False).encode() if body is not None else None
        r = urllib.request.Request(BASE + path, data=data, method=method, headers={
            "Authorization": "Bearer " + (auth or self.key), "Content-Type": "application/json",
            **({"If-Match": if_match} if if_match else {})})
        try:
            with urllib.request.urlopen(r, timeout=60) as resp:
                raw = resp.read(); code = resp.status; self.etag = resp.headers.get("ETag")
        except urllib.error.HTTPError as e:
            raw = e.read(); code = e.code; self.etag = None
        except urllib.error.URLError as e:
            die(f"{method} {path}: {e.reason}")
        try: out = json.loads(raw or b"{}")
        except ValueError: out = raw.decode(errors="replace")[:300]
        if ok and code not in ok: die(f"{method} {path} -> HTTP {code}: {out}")
        return code, out
    def access(self):
        """The config access section and the ETag of the configuration it was read from."""
        cfg = self.call("GET", CONFIG)[1]
        return cfg.get("access") or {}, self.etag
    def bind_key(self, key, group):
        """Add the key and its credential group in one write, so a new key is never configured without its group.
        Returns (key list, key added, group changed)."""
        for _ in range(3):
            acc, etag = self.access()
            if not etag: die("CPA sent no ETag for its configuration")
            keys = acc.get("api-keys") or []
            body = {}
            if key not in keys: body["api-keys"] = keys + [key]
            if (acc.get("api-key-credential-groups") or {}).get(key) != [group]:
                body["api-key-credential-groups"] = {key: [group]}      # PATCH merges: other keys keep their groups
            if body:
                code, out = self.call("PATCH", CONFIG + "/access", body, ok=(200, 412), if_match=etag)
                if code == 412: continue          # the configuration changed meanwhile: read it again
            return body.get("api-keys", keys), "api-keys" in body, "api-key-credential-groups" in body
        die("CPA configuration keeps changing; run the command again")

# ---------- spec ----------

def load_spec(path):
    text = open(path, encoding="utf-8").read()
    if path.endswith((".yaml", ".yml")):
        try: import yaml
        except ImportError: die("PyYAML missing; use a .json spec or pip install pyyaml")
        spec = yaml.safe_load(text)
    else:
        spec = json.loads(text)
    if not isinstance(spec, dict) or not isinstance(spec.get("keys"), list) or not spec["keys"]:
        die("spec needs a non-empty 'keys' list")
    return spec

def spec_from_args(a):
    if not a.account: die("give a SPEC file or at least one --account")
    d = {}
    for k in ("group", "concurrency", "plan", "auth_mode", "label", "credential_group", "key_file"):
        v = getattr(a, k, None)
        if v is not None: d[k] = v
    if a.sub_start: d["subscription"] = {"start": a.sub_start}
    if a.sub_end: d.setdefault("subscription", {})["end"] = a.sub_end
    tags = []
    if a.team: tags.append("team")
    if a.pro: tags.append("pro")
    if tags: d["tags"] = tags
    if a.trial_days or a.trial_until:
        d["trial"] = {"days": a.trial_days, "until": a.trial_until}
    if a.per_account:
        return {"keys": [dict(d, accounts=[x]) for x in a.account]}
    return {"keys": [dict(d, accounts=list(a.account))]}

def merged(defaults, entry):
    out = dict(defaults or {}); out.update(entry)
    if isinstance(defaults.get("subscription"), dict) and isinstance(entry.get("subscription"), dict):
        out["subscription"] = dict(defaults["subscription"], **entry["subscription"])
    return out

def build_note(email, e):
    sub = e.get("subscription") or {}
    note = f"{email}--{e.get('auth_mode') or 'setup-token自动授权'}"
    if sub.get("start"): note += f"--订阅{sub['start']}"
    tags = [t for t in (e.get("tags") or []) if t != "pro"]
    trial = e.get("trial") or {}
    for t in tags: note += f"--{t}"
    if trial or "pro" in (e.get("tags") or []): note += "--pro"
    if trial:
        days, until = trial.get("days"), trial.get("until")
        note += "--试用" + (f"{int(days)}天" if days else "") + (f"至{until}" if until else "")
    return note

def build_subscription(e):
    sub = e.get("subscription")
    if not sub or not sub.get("start"): return None
    out = {"auto_renew": bool(sub.get("auto_renew", False)), "cycle": sub.get("cycle", "monthly"), "start": sub["start"]}
    end = sub.get("end") or (e.get("trial") or {}).get("until")
    if end: out["end"] = end
    for k in ("start", "end"):
        if k in out and not DATE_RX.match(str(out[k])): die(f"subscription.{k} must be YYYY-MM-DD: {out[k]}")
    return out

# ---------- state ----------

class State:
    def __init__(self, api):
        self.api = api
        self.files = api.call("GET", "/v8/management/credentials")[1].get("files", [])
        access, _ = api.access()
        self.keys = access.get("api-keys") or []
        self.cgroups = access.get("api-key-credential-groups") or {}
        self.ui_groups = api.call("GET", "/v8/management/account-groups")[1].get("groups", [])
        self.kb_keys = {k["scope"]: k for k in api.call("GET", PLUGIN + "/keys")[1].get("keys", [])}
        self.plans = api.call("GET", PLUGIN + "/plans")[1].get("plans", [])

    def resolve_account(self, ident):
        exact = [f for f in self.files if f.get("name") == ident]
        if exact: return exact[0]
        hits = [f for f in self.files if (f.get("email") or "").lower() == ident.lower() and not f.get("disabled")]
        if not hits: die(f"no enabled auth file for {ident!r} (pass the file name to pick a disabled one)")
        if len(hits) > 1: die(f"{ident!r} matches several enabled auth files: {[h['name'] for h in hits]}; pass a file name")
        return hits[0]

    def ui_group_id(self, g):
        if not g: return None
        for x in self.ui_groups:
            if g in (x.get("id"), x.get("name")): return x["id"]
        die(f"panel group {g!r} not found; existing: {[x['name'] for x in self.ui_groups]}")

    def plan_id(self, p):
        for x in self.plans:
            if p in (x.get("id"), x.get("name")): return x["id"]
        die(f"plan {p!r} not found; existing: {[x['name'] for x in self.plans]}")

# ---------- onboarding ----------

def gen_key():
    alphabet = string.ascii_letters + string.digits
    return "sk-cpa-" + "".join(secrets.choice(alphabet) for _ in range(48))

def plan_entry(st, e):
    accts = [st.resolve_account(x) for x in e["accounts"]]
    local = lambda f: (f.get("email") or f["name"]).split("@")[0]
    cg = e.get("credential_group") or "+".join(local(f) for f in accts)
    label = (e.get("label") or "{cg}专用--{date}").format(cg=cg, date=today())
    key_file = e.get("key_file") or cg
    if not re.match(r"^[\w.+@-]+$", key_file): die(f"bad key_file name {key_file!r}")
    path = os.path.join(KEYS_DIR, key_file + ".key")
    existing = open(path).read().strip() if os.path.exists(path) else None
    return {"accounts": accts, "cg": cg, "label": label, "key_path": path, "key": existing,
            "ui_group": st.ui_group_id(e.get("group")), "concurrency": e.get("concurrency"),
            "plan": (None if e.get("plan") in (None, "") else st.plan_id(e["plan"])),
            "unbind_plan": e.get("plan") == "", "sub": build_subscription(e), "e": e}

def describe(st, p):
    k = p["key"]
    print(f"\n== key {'(reuse ' + preview(k) + ')' if k else '(new)'} label={p['label']} credential_group={p['cg']}")
    print(f"   key file: {p['key_path']}")
    for f in p["accounts"]:
        new = build_note(f.get('email') or f['name'], p['e'])
        cur = f.get("note") or ""
        print(f"   account: {f['name']}  note={new!r}" + ("" if cur == new else f"  (was {cur!r})"))
        cur_sub = {k: v for k, v in (f.get("subscription") or {}).items() if k in ("auto_renew", "cycle", "start", "end") and v is not None}
        if p["sub"] and cur_sub != p["sub"]: print(f"      subscription was {cur_sub}")
    print(f"   subscription={p['sub']} panel_group={p['ui_group']} concurrency={p['concurrency']} plan={p['plan'] or ('UNBIND' if p['unbind_plan'] else 'unchanged')}")

def backup(files):
    d = os.path.join(BACKUP_ROOT, "cpa-acct-" + dt.datetime.now(CN).strftime("%Y%m%d-%H%M%S"))
    os.makedirs(d, exist_ok=True)
    shutil.copy2(os.path.join(CPA_DIR, "config.yaml"), d)
    for f in files:
        src = os.path.join(CPA_DIR, "auths", f["name"])
        if os.path.exists(src): shutil.copy2(src, d)
    db = os.path.join(CPA_DIR, "plugins", "cpa-key-billing-state-v1.db")
    if os.path.exists(db):
        import sqlite3
        s = sqlite3.connect(db); t = sqlite3.connect(os.path.join(d, os.path.basename(db)))
        s.backup(t); t.close(); s.close()
    os.chmod(d, 0o700)
    return d

def apply_entry(api, st, p, do_test):
    key = p["key"]
    if not key:
        key = gen_key(); os.makedirs(KEYS_DIR, exist_ok=True)
        fd = os.open(p["key_path"], os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        with os.fdopen(fd, "w") as fh: fh.write(key + "\n")
        print(f"   created key {preview(key)} -> {p['key_path']}")
    # CPA: key list + credential group
    st.keys, added, regrouped = api.bind_key(key, p["cg"])
    if added: print("   CPA: key added to access.api-keys")
    if regrouped: print(f"   CPA: key -> credential group {p['cg']}")
    # auth files
    for f in p["accounts"]:
        body = {"name": f["name"], "credential_group": p["cg"],
                "note": build_note(f.get("email") or f["name"], p["e"])}
        if p["sub"]: body["subscription"] = p["sub"]
        api.call("PATCH", "/v8/management/credentials/fields", body)
    print(f"   auth files: credential_group/note{'/subscription' if p['sub'] else ''} set on {len(p['accounts'])}")
    if p["ui_group"]:
        api.call("POST", "/v8/management/account-groups/assign", {"group_id": p["ui_group"], "names": [f["name"] for f in p["accounts"]]})
        print(f"   panel group -> {p['ui_group']}")
    # key-billing
    api.call("POST", PLUGIN + "/keys/sync", {"keys": st.keys})
    scope = caller_scope(key)
    kb = {k["scope"]: k for k in api.call("GET", PLUGIN + "/keys")[1].get("keys", [])}
    if scope not in kb: die("key-billing did not pick up the key after sync")
    cur = kb[scope]
    if cur.get("label") != p["label"]:
        api.call("POST", PLUGIN + "/keys/label", {"scope": scope, "label": p["label"]})
    if p["concurrency"] is not None and cur.get("concurrency_limit") != int(p["concurrency"]):
        api.call("POST", PLUGIN + "/keys/concurrency", {"scope": scope, "concurrency_limit": int(p["concurrency"])})
    bindings = dict(kb[scope].get("route_bindings") or {})
    bindings["credential_ids"] = [cred_ref(f["name"]) for f in p["accounts"]]
    if sorted(bindings["credential_ids"]) != sorted((cur.get("route_bindings") or {}).get("credential_ids") or []):
        api.call("PUT", PLUGIN + "/keys/routes", {"scope": scope, "bindings": bindings})
    if p["plan"] and cur.get("plan_id") == p["plan"]: pass
    elif p["plan"]: api.call("POST", PLUGIN + "/keys/bind", {"scope": scope, "plan_id": p["plan"]})
    elif p["unbind_plan"]: api.call("POST", PLUGIN + "/keys/unbind", {"scope": scope})
    print("   key-billing: label, concurrency, account whitelist" + (", plan" if p["plan"] else "") + " set")
    # does CPA accept the key without a restart?
    code, _ = api.call("GET", "/v1/models", auth=key, ok=None)
    if code == 401:
        print("   WARNING: CPA answers 401 for the new key: this CPA did not hot-reload; restart CPA, then re-run with --test")
        return
    print(f"   auth check: /v1/models -> {code}")
    if do_test: test_key(api, key, scope, p["accounts"])

def test_key(api, key, scope, accounts):
    model = os.environ.get("CPA_ACCT_TEST_MODEL", "claude-sonnet-4-6")
    code, out = api.call("POST", "/v1/messages", {"model": model, "max_tokens": 8,
                         "messages": [{"role": "user", "content": "reply ok"}]}, auth=key, ok=None)
    print(f"   test request ({model}) -> HTTP {code}" + ("" if code == 200 else f": {str(out)[:200]}"))
    time.sleep(1.5)
    c, ev = api.call("GET", PLUGIN + "/events?api_key=" + scope + "&limit=1", ok=None)
    rows = ev.get("entries") or [] if isinstance(ev, dict) else []
    ref = ((rows[0].get("execution") or {}).get("credential_ref") if rows else None)
    names = {cred_ref(f["name"]): f["name"] for f in accounts}
    if not ref: print("   WARNING: no billing event found for the test request")
    elif ref in names: print(f"   served by {names[ref]} (inside the whitelist)")
    else: print(f"   WARNING: served by a credential OUTSIDE this key's accounts: {ref[:19]}")

def cmd_onboard(a):
    api = API()
    spec = load_spec(a.spec) if a.spec else spec_from_args(a)
    st = State(api)
    defaults = spec.get("defaults") or {}
    entries = []
    for raw in spec["keys"]:
        e = merged(defaults, raw)
        if isinstance(e.get("accounts"), str): e["accounts"] = [e["accounts"]]
        if not e.get("accounts"): die("every keys[] entry needs accounts")
        if e.get("per_account"):
            entries += [dict(e, accounts=[x], per_account=False) for x in e["accounts"]]
        else:
            entries.append(e)
    plans = [plan_entry(st, e) for e in entries]
    paths = [p["key_path"] for p in plans]
    if len(set(paths)) != len(paths): die("two entries resolve to the same key_file; set key_file/credential_group explicitly")
    for p in plans: describe(st, p)
    if not a.apply:
        print("\nDRY RUN. Re-run with --apply to execute."); return
    d = backup([f for p in plans for f in p["accounts"]])
    print(f"\nbackup: {d}")
    for p in plans:
        print(f"\n>> {p['label']}")
        apply_entry(api, st, p, a.test)
    print("\nDONE. Check with: cpa-acct verify")

# ---------- list / verify ----------

def key_owner_rows(api):
    st = State(api)
    by_cg = {}
    for f in st.files:
        try:
            meta = json.load(open(os.path.join(CPA_DIR, "auths", f["name"])))
        except (OSError, ValueError):
            meta = {}
        f["_cg"] = meta.get("credential_group")
        by_cg.setdefault(f["_cg"], []).append(f)
    return st, by_cg

def cmd_list(_a):
    api = API(); st, by_cg = key_owner_rows(api)
    for k in st.keys:
        kb = st.kb_keys.get(caller_scope(k), {})
        cg = st.cgroups.get(k)
        accts = sorted({f.get("email") or f["name"] for g in (cg or []) for f in by_cg.get(g, []) if not f.get("disabled")})
        wl = list((kb.get("credential_labels") or {}).values())
        print(f"{preview(k)}  label={kb.get('label') or '-'}  cg={','.join(cg) if cg else 'ALL'}  conc={kb.get('concurrency_limit', '-')}"
              f"  plan={kb.get('plan_name') or '-'}\n    cpa accounts: {accts or ('ALL' if not cg else 'NONE')}\n    billing whitelist: {wl or 'ALL'}")

NOTE_RX = re.compile(r"^[^-\s]+@[^-\s]+--setup-token(自动授权|手动导入)--订阅\d{4}-\d{2}-\d{2}(--[^\s]+)?$")

def cmd_verify(_a):
    api = API(); st, by_cg = key_owner_rows(api); problems = 0
    for k in st.keys:
        cg = st.cgroups.get(k)
        if not cg: continue                       # unrestricted keys (owner's main keys) are fine
        kb = st.kb_keys.get(caller_scope(k))
        tag = f"{preview(k)} ({(kb or {}).get('label') or '-'})"
        if not kb: print("MISSING in key-billing:", tag); problems += 1; continue
        enabled = [f for g in cg for f in by_cg.get(g, []) if not f.get("disabled")]
        want = {cred_ref(f["name"]) for f in enabled}
        have = set((kb.get("route_bindings") or {}).get("credential_ids") or [])
        if not enabled: print("NO enabled account in credential group", cg, "for", tag); problems += 1
        if not have: print("billing whitelist EMPTY (share page lists all accounts):", tag); problems += 1
        elif want - have: print("billing whitelist misses", sorted(f["name"] for f in enabled if cred_ref(f["name"]) in want - have), "for", tag); problems += 1
        if not kb.get("concurrency_limit"): print("no concurrency limit:", tag)
    for f in st.files:
        if (f.get("provider") or f.get("type")) != "claude" or f.get("disabled"): continue
        note = f.get("note") or ""
        if not NOTE_RX.match(note): print("note format?", f["name"], repr(note)); problems += 1
        if not (f.get("subscription") or {}).get("start"): print("no subscription.start:", f["name"]); problems += 1
    print("VERIFY:", "PASS" if not problems else f"{problems} problem(s)")
    sys.exit(0 if not problems else 1)

def main():
    ap = argparse.ArgumentParser(prog="cpa-acct", description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    o = sub.add_parser("onboard", help="create/reuse a dedicated key and bind accounts (dry run unless --apply)")
    o.add_argument("spec", nargs="?", help="YAML/JSON spec file (see cpa-acct.example.yaml)")
    o.add_argument("--account", action="append", help="email or auth file name; repeat for several (one shared key)")
    o.add_argument("--per-account", action="store_true", help="one key per --account instead of one shared key")
    o.add_argument("--credential-group", dest="credential_group"); o.add_argument("--label"); o.add_argument("--key-file", dest="key_file")
    o.add_argument("--group", help="panel account group name or id, e.g. 客 (customers)")
    o.add_argument("--concurrency", type=int); o.add_argument("--plan", help="key-billing plan name or id; '' = unbind")
    o.add_argument("--auth-mode", dest="auth_mode", help="note middle part, default setup-token自动授权")
    o.add_argument("--sub-start"); o.add_argument("--sub-end")
    o.add_argument("--team", action="store_true"); o.add_argument("--pro", action="store_true")
    o.add_argument("--trial-days", type=int); o.add_argument("--trial-until")
    o.add_argument("--apply", action="store_true"); o.add_argument("--test", action="store_true", help="send one small request with the key")
    sub.add_parser("list", help="every key with its accounts, label, concurrency, plan, billing whitelist")
    sub.add_parser("verify", help="find missing billing whitelists, bad notes, missing subscription dates")
    a = ap.parse_args()
    {"onboard": cmd_onboard, "list": cmd_list, "verify": cmd_verify}[a.cmd](a)

if __name__ == "__main__":
    main()
