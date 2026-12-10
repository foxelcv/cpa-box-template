#!/usr/bin/env python3
"""box-janitor: keep the persisted user-data drive (/home/box + /workspace) small, and record VM swaps.

On a Grok Bot box /home/box and /workspace live on the user-data drive that the platform copies back file by file
after a VM swap (copy-back time follows the file count). The root fs (/var/tmp) is NOT copied back, so rebuildable
caches belong there. Subcommands (all idempotent, stdlib only, run as the box user):

  redirect [--dry-run]      point go/npm/pnpm/bun/pip caches at /var/tmp/box-cache via the tools' own config files in
                            $HOME (~/.config/go/env, ~/.npmrc, ~/.config/pnpm/rc, ~/.bunfig.toml, ~/.config/pip/pip.conf)
  clean [--dry-run] [--json] [--quiet]
                            delete what the rules below allow; every decision goes to <CPA logs>/janitor.jsonl and
                            janitor.log, the run summary to janitor-last.json. --dry-run deletes nothing.
  swaplog                   append one boot record to ~/.box-swap-log.jsonl (once per boot id)
  pause <from> <to>         append a VM-pause record (called by box-maint.sh when the wall clock jumps)
  report                    print a compact JSON status (heartbeat, last swap records, last janitor summary)

Rules (approved 2026-12-11):
  cache     tool caches (go build/mod, npm, pnpm, bun, pip, yarn) inside home/workspace: deleted once redirected,
            skipped while a go/npm/pnpm/bun/pip process runs.
  logs      CPA request logs in logs/ (v1-*.log, error-*.log, main-<date>.log, request-log-parts-*) and request-audit
            record files: deleted after LOG_KEEP_DAYS (7) days; never a file a process has open.
  backup    *-backups/ backups/ backup/ rollout-snap/ entries, *.bak* / *.prev / *.orig files: deleted when the whole
            tree has no change for KEEP_DAYS (3) days (age = newest mtime or the timestamp in the name, whichever is
            newer). The newest rollout-snap entry (fleet rollback) is always kept.
  installer *-installer dirs, *.deb/*.rpm/*.AppImage/*.run and downloaded archives: deleted after KEEP_DAYS.
  build     node_modules/.next/__pycache__/... (and git-ignored dist/build/target/out) untouched KEEP_DAYS: deleted.
  git       repos untouched KEEP_DAYS: deleted only if `git fetch` works, nothing is uncommitted or untracked (ignored
            files do not count), no stash, and every local branch / detached HEAD is contained in a remote-tracking
            branch of a network remote. Service source trees (~/build, *_SRC_DIR in box.env) and ~/cpa-box-template
            are never touched.
  browser   only pure cache subdirs (Cache, Code Cache, GPUCache, ShaderCache, cache2, ...) of browser profiles, and
            only while that browser is not running. Profiles, logins, cookies, browser and AdsPower installs are kept.
  other big dirs are only reported (rule "unknown").
Hard protections: never follows symlinks, never crosses a mount (-xdev), never touches a path a process has open or
uses as cwd, and never touches .ssh, tailscale, sand-data/agent-data, reference, .cursor, cli-config, CPA config /
auths / secrets / plugins / state, cloudflared, box.env, ~/go/bin, ~/.local (except the pnpm store), .config app state.
"""
import json, os, re, shutil, socket, stat, subprocess, sys, time

HOME = os.path.realpath(os.path.expanduser("~"))
WS = "/workspace"
ROOTS = [r for r in (HOME, WS) if os.path.isdir(r)]
CPA = os.path.realpath(os.environ.get("CPA_DIR") or os.path.join(HOME, "cli-proxy-api"))
LOGDIR = os.path.join(CPA, "logs") if os.path.isdir(CPA) else os.path.join(HOME, ".box-janitor")
CACHE = os.environ.get("BOX_CACHE_ROOT", "/var/tmp/box-cache")
KEEP_DAYS = float(os.environ.get("JANITOR_KEEP_DAYS", "3"))
LOG_KEEP_DAYS = float(os.environ.get("JANITOR_LOG_KEEP_DAYS", "7"))
UNKNOWN_MB = int(os.environ.get("JANITOR_UNKNOWN_MB", "100"))
SWAPLOG = os.path.join(HOME, ".box-swap-log.jsonl")
HEARTBEAT = os.path.join(HOME, ".box-heartbeat")
JSONL = os.path.join(LOGDIR, "janitor.jsonl")
TEXTLOG = os.path.join(LOGDIR, "janitor.log")
LAST = os.path.join(LOGDIR, "janitor-last.json")
NOW = time.time()
DAY = 86400.0
HOST = socket.gethostname()
TZ = os.environ.get("LOG_TZ", "Asia/Shanghai")


def ts(t=None):
    os.environ["TZ"] = TZ
    time.tzset()
    return time.strftime("%Y-%m-%dT%H:%M:%S%z", time.localtime(t if t is not None else time.time()))


def p(*a):
    return os.path.join(*a)


# ---------------------------------------------------------------- protection
def box_env_dirs():
    """Directories named in box.env (*_DIR / *_ROOT / *_SRC*): service sources and state; never deleted."""
    out = set()
    for f in (p(HOME, ".config/cpa-box/box.env"), p(HOME, ".config/grokbot-cpa/box.env")):
        try:
            txt = open(f, encoding="utf-8", errors="replace").read()
        except OSError:
            continue
        env = {"HOME": HOME, "PERSIST_ROOT": HOME}
        for line in txt.splitlines():
            m = re.match(r'^\s*([A-Z_][A-Z0-9_]*)=("([^"]*)"|\'([^\']*)\'|(\S*))', line)
            if not m:
                continue
            k, v = m.group(1), m.group(3) if m.group(3) is not None else (m.group(4) if m.group(4) is not None else m.group(5) or "")
            v = re.sub(r"\$\{?(\w+)\}?", lambda mm: env.get(mm.group(1), ""), v)
            env[k] = v
            if v.startswith("/") and re.search(r"(DIR|ROOT|SRC)", k) and k not in ("PERSIST_ROOT",):
                out.add(os.path.realpath(v))
    return out


PROTECT = {os.path.realpath(x) for x in [
    p(HOME, ".ssh"), p(HOME, ".gnupg"), p(HOME, "tailscale"), p(HOME, "sand-data"), p(HOME, "agent-data"),
    p(HOME, "reference"), p(HOME, ".cursor"), p(HOME, "cli-config"), p(HOME, ".cloudflared"),
    p(HOME, "cpa-box-template"), p(HOME, "cpa-box-bin"), p(HOME, "build"), p(HOME, "go/bin"), p(HOME, ".bun/bin"),
    p(HOME, "bin"), p(HOME, ".local"), p(HOME, ".config"), p(HOME, "chrome-profile"), p(HOME, "fleet-state"),
    p(HOME, "keepalive-events"), p(HOME, ".mozilla"), p(HOME, "apps"), p(HOME, "adspower"), p(HOME, ".box-janitor"),
    CPA, SWAPLOG, HEARTBEAT,
]} | box_env_dirs()
PROTECT.discard(HOME)
PROTECT.discard(WS)
# inside CPA only these may be cleaned (plus *.bak* / *.prev files, see below)
CPA_ALLOW = [p(CPA, d) for d in ("bin-backups", "plugin-backups", "deploy-backups", "rollout-snap", "backup", "backups")]
# browser / browser-like app trees: only the browser rule (pure caches) may touch them
BROWSER_NAME = re.compile(r"(firefox|mozilla|chrom|adspower|sunbrowser|brave|opera|vivaldi|[-_.]profile|^profile|cookies|login)", re.I)
INSTALLER_NAME = re.compile(r"installer", re.I)


def under(path, root):
    return path == root or path.startswith(root.rstrip("/") + "/")


SENSITIVE_NAME = re.compile(r"tailscale|\.ssh|secret|cloudflared|gnupg|\.gpg|private[-_]?key|\.pem$", re.I)
SECRET_PARTS = {"secrets", "auths", ".ssh", ".gnupg", "credentials", ".claude", ".codex", "tailscale", ".cloudflared"}


def protected(path, allow=()):
    """True if path is (inside) a protected tree, or contains one. `allow` = roots this rule may enter."""
    if SECRET_PARTS.intersection(path.split("/")) or SENSITIVE_NAME.search(path):
        return True
    for a in allow:
        if under(path, a):
            return False
    for pr in PROTECT:
        if under(path, pr) or under(pr, path):
            return True
    return False


# ---------------------------------------------------------------- processes / open files
def proc_scan():
    """Paths in use (open fds, cwd, exe, mapped files) and process comm/cmdline list. Same-uid processes only."""
    used, procs = set(), []
    me = os.getpid()
    for pid in os.listdir("/proc"):
        if not pid.isdigit() or int(pid) == me:
            continue
        base = "/proc/" + pid
        try:
            cmd = open(base + "/cmdline", "rb").read().replace(b"\0", b" ").decode("utf-8", "replace").strip()
            comm = open(base + "/comm").read().strip()
            procs.append((int(pid), comm, cmd))
        except OSError:
            continue
        for link in ("cwd", "exe"):
            try:
                used.add(os.readlink(base + "/" + link))
            except OSError:
                pass
        try:
            for fd in os.listdir(base + "/fd"):
                try:
                    t = os.readlink(base + "/fd/" + fd)
                    if t.startswith("/"):
                        used.add(t)
                except OSError:
                    pass
        except OSError:
            pass
        try:
            for line in open(base + "/maps"):
                parts = line.split(None, 5)
                if len(parts) == 6 and parts[5].startswith("/"):
                    used.add(parts[5].strip())
        except OSError:
            pass
    used = {u.replace(" (deleted)", "") for u in used}
    return used, procs


USED, PROCS = set(), []


def in_use(path):
    pre = path.rstrip("/") + "/"
    return any(u == path or u.startswith(pre) for u in USED)


def running(comm_rx, cmd_rx=None):
    """pids whose comm matches comm_rx, or whose argv[0..1] matches cmd_rx (both case-insensitive)."""
    c1 = re.compile(comm_rx, re.I)
    c2 = re.compile(cmd_rx, re.I) if cmd_rx else None
    out = []
    for pid, comm, cmd in PROCS:
        head = " ".join(cmd.split()[:2])
        if c1.search(comm) or (c2 and c2.search(head)):
            out.append(pid)
    return out


# ---------------------------------------------------------------- tree scan
NAME_TS = re.compile(r"(20\d\d)-?(\d\d)-?(\d\d)(?:[-_T]?(\d\d)(\d\d)(\d\d)?)?")


def _box_zone():
    try:
        z = open("/etc/timezone").read().strip()
        if z:
            return z
    except OSError:
        pass
    lt = os.path.realpath("/etc/localtime")
    return lt.split("zoneinfo/", 1)[1] if "zoneinfo/" in lt else "UTC"


_NAME_ZONES = []
try:
    from zoneinfo import ZoneInfo
    for _z in dict.fromkeys([_box_zone(), "UTC", os.environ.get("LOG_TZ") or "Asia/Shanghai", "America/Los_Angeles"]):
        try:
            _NAME_ZONES.append(ZoneInfo(_z))
        except Exception:
            pass
except ImportError:
    pass


def _name_epochs(y, mo, d, hh, mm, ss):
    if not _NAME_ZONES:  # very old python: local time, minus a day of slack
        return [time.mktime((y, mo, d, hh, mm, ss, 0, 0, -1)) + DAY]
    import datetime
    return [datetime.datetime(y, mo, d, hh, mm, ss, tzinfo=z).timestamp() for z in _NAME_ZONES]


def name_time(name):
    best = 0
    for m in NAME_TS.finditer(name):
        try:
            y, mo, d = int(m.group(1)), int(m.group(2)), int(m.group(3))
            hh, mm, ss = int(m.group(4) or 0), int(m.group(5) or 0), int(m.group(6) or 0)
            if not (1 <= mo <= 12 and 1 <= d <= 31 and hh < 24 and mm < 60 and ss < 60):
                continue
            # the zone a name was written in is unknown (box clocks differ: UTC, PST, SGT; scripts may force LOG_TZ),
            # so take the youngest reading over box-local, UTC and LOG_TZ - never older than it really is
            for t in _name_epochs(y, mo, d, hh, mm, ss):
                if t <= NOW + DAY:
                    best = max(best, t)
        except (ValueError, OverflowError):
            pass
    return best


def scan(path, skip_git_internals=False):
    """files, bytes (allocated), newest mtime, crosses_mount. Never follows symlinks."""
    try:
        st0 = os.lstat(path)
    except OSError:
        return 0, 0, 0, False
    dev = st0.st_dev
    files, size, newest, xdev = 0, st0.st_blocks * 512, st0.st_mtime, False
    if not stat.S_ISDIR(st0.st_mode):
        return 1, size, newest, False
    stack = [path]
    while stack:
        d = stack.pop()
        try:
            it = os.scandir(d)
        except OSError:
            continue
        with it:
            for e in it:
                try:
                    st = e.stat(follow_symlinks=False)
                except OSError:
                    continue
                if skip_git_internals and e.name == ".git" and d == path:
                    # only commit/checkout activity counts: logs/HEAD and branch refs (fetch and `git status` don't)
                    for sub in ("logs/HEAD", "HEAD"):
                        try:
                            newest = max(newest, os.lstat(p(e.path, sub)).st_mtime)
                        except OSError:
                            pass
                    f2, s2, _, x2 = scan(e.path)
                    files += f2
                    size += s2
                    xdev = xdev or x2
                    continue
                files += 1
                size += st.st_blocks * 512
                if st.st_dev != dev:
                    xdev = True
                    continue
                if not (skip_git_internals and e.name == ".git"):
                    newest = max(newest, st.st_mtime)
                if stat.S_ISDIR(st.st_mode):
                    stack.append(e.path)
    return files, size, newest, xdev


# After a VM swap the platform re-creates the home files; a copy-in seeded from scratch ("blank") gives every file the
# copy-in time as mtime, so an mtime inside a copy-in window says nothing about the real age. For such trees the age
# is counted from the window start (the tree existed unchanged since then) or from when the janitor first saw the same
# tree (files + bytes) in janitor-ledger.json, whichever is older; the ledger carries ages across later swaps.
def copyin_windows():
    wins = []
    def add(c):
        try:
            a, b = int(c.get("startedAtMs") or 0) / 1000.0, int(c.get("writtenAtMs") or 0) / 1000.0
            if a and b and (c.get("restored") or c.get("total")):
                wins.append((a - 120, b + 120))
        except (TypeError, ValueError):
            pass
    try:
        add(json.load(open("/tmp/sand-copy-in-status.json")))
    except (OSError, ValueError):
        pass
    for l in tail_lines(SWAPLOG, 2000):
        try:
            add(json.loads(l).get("copy_in") or {})
        except (ValueError, AttributeError):
            pass
    return wins


WINDOWS = []
LEDGER_PATH = os.path.join(LOGDIR, "janitor-ledger.json")
LEDGER, LEDGER_NEW = {}, {}


def last_change(path, files, size, newest, hint=None):
    """Estimate of when the tree last changed. hint = other evidence of the last change (the timestamp a backup
    script put in the name; for a repo the newest commit / reflog time). If the mtime is real, the newer of the
    two counts; if the mtime was reset by a copy-in, the hint counts (else the copy-in start / ledger time)."""
    nt = name_time(os.path.basename(path)) if hint is None else hint
    win = next((w for w in WINDOWS if w[0] <= newest <= w[1]), None)
    est = (nt or win[0]) if win else newest
    old = LEDGER.get(path)
    # a timestamp in the name / git history beats the ledger (older ledger entries may hold a wrong-zone reading)
    if old and old.get("sig") == [files, size] and (win or newest <= old.get("mt", 0) + 1) and not (win and nt):
        est = min(est, old.get("since", est))
    LEDGER_NEW[path] = {"sig": [files, size], "mt": newest, "since": est}
    return est if win else max(est, nt or 0)


def age_days(path, newest, files=None, size=None):
    if files is None:
        return (NOW - max(newest, name_time(os.path.basename(path)))) / DAY
    return (NOW - last_change(path, files, size, newest)) / DAY


# ---------------------------------------------------------------- logging / deletion
class Run:
    def __init__(self, dry):
        self.dry = dry
        self.id = time.strftime("%Y%m%d-%H%M%S") + "-" + str(os.getpid())
        self.items = []
        self.seen = set()
        os.makedirs(LOGDIR, exist_ok=True)
        self.jf = open(JSONL, "a", encoding="utf-8")
        self.tf = open(TEXTLOG, "a", encoding="utf-8")

    def log(self, rec):
        rec = {"ts": ts(), "run": self.id, "host": HOST, "mode": "dry-run" if self.dry else "real", **rec}
        self.jf.write(json.dumps(rec, ensure_ascii=False) + "\n")
        self.jf.flush()
        return rec

    def text(self, line):
        self.tf.write("%s %s\n" % (ts(), line))
        self.tf.flush()

    def item(self, rule, path, delete, reason, files=None, size=None, age=None):
        if path in self.seen:
            return
        self.seen.add(path)
        if files is None:
            files, size, newest, _ = scan(path)
            age = age_days(path, newest)
        action = ("would_delete" if self.dry else "deleted") if delete else "kept"
        if delete and not self.dry:
            err = remove(path)
            if err:
                action, reason = "error", "%s; %s" % (reason, err)
        rec = self.log({"rule": rule, "action": action, "path": path, "files": files, "bytes": size,
                        "age_days": round(age, 1) if age is not None else None, "reason": reason})
        self.items.append(rec)
        if action != "kept" or size >= UNKNOWN_MB * 2 ** 20:
            self.text("%-12s %-8s %7.1fM %6d files  %s  (%s)" % (action, rule, size / 2 ** 20, files, path, reason))

    def summary(self, extra):
        by = {}
        for it in self.items:
            k = "%s/%s" % (it["rule"], it["action"])
            b = by.setdefault(k, {"n": 0, "files": 0, "bytes": 0})
            b["n"] += 1
            b["files"] += it["files"] or 0
            b["bytes"] += it["bytes"] or 0
        rec = self.log({"event": "run_summary", "by_rule": by, **extra})
        try:
            tmp = LAST + ".tmp"
            with open(tmp, "w", encoding="utf-8") as f:
                json.dump(rec, f, ensure_ascii=False)
            os.replace(tmp, LAST)
        except OSError:
            pass
        bound_file(JSONL, 5000)
        return rec


def remove(path):
    def onerr(func, pth, exc):
        try:  # go's module cache is read-only: make the parent writable and retry
            os.chmod(os.path.dirname(pth), 0o700)
            if os.path.isdir(pth) and not os.path.islink(pth):
                os.chmod(pth, 0o700)
            func(pth)
        except OSError:
            pass
    try:
        st = os.lstat(path)
        if stat.S_ISDIR(st.st_mode):
            shutil.rmtree(path, onerror=onerr)
        else:
            os.unlink(path)
        return None if not os.path.lexists(path) else "partially removed"
    except OSError as e:
        return "remove failed: %s" % e.strerror


def bound_file(path, keep):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            lines = f.readlines()
        if len(lines) > keep * 1.1:
            tmp = path + ".tmp"
            with open(tmp, "w", encoding="utf-8") as f:
                f.writelines(lines[-keep:])
            os.replace(tmp, path)
    except OSError:
        pass


# ---------------------------------------------------------------- redirect
TOOLS_COMM = r"^(go|compile|link|asm|cgo|vet|bun|npm|npx|pnpm|yarn|pip|pip3|uv)$"
TOOLS_CMD = r"(^|/)(npm|npx|pnpm|yarn|pip3?)(-cli)?(\.c?js)?( |$)"


def set_kv(path, kvs, sep="=", section=None, quote=False, dry=False):
    """Set key=value lines in a simple ini/env/toml file (inside [section] if given). Returns True if changed."""
    try:
        lines = open(path, encoding="utf-8").read().splitlines()
    except OSError:
        lines = []
    orig = list(lines)
    for k, v in kvs.items():
        val = '"%s"' % v if quote else v
        new = "%s%s%s" % (k, " = " if sep == " = " else sep, val)
        rx = re.compile(r"^\s*%s\s*[=:]" % re.escape(k))
        if section is None:
            idx = [i for i, l in enumerate(lines) if rx.match(l)]
            if idx:
                lines[idx[0]] = new
                for i in reversed(idx[1:]):
                    del lines[i]
            else:
                lines.append(new)
        else:
            hdr = [i for i, l in enumerate(lines) if l.strip() == "[%s]" % section]
            if not hdr:
                if lines and lines[-1].strip():
                    lines.append("")
                lines += ["[%s]" % section, new]
                continue
            s = hdr[0] + 1
            e = next((i for i in range(s, len(lines)) if lines[i].lstrip().startswith("[")), len(lines))
            idx = [i for i in range(s, e) if rx.match(lines[i])]
            if idx:
                lines[idx[0]] = new
            else:
                lines.insert(s, new)
    if lines == orig:
        return False
    if not dry:
        os.makedirs(os.path.dirname(path), exist_ok=True)
        tmp = path + ".tmp-janitor"
        with open(tmp, "w", encoding="utf-8") as f:
            f.write("\n".join(lines) + "\n")
        if os.path.exists(path):
            shutil.copymode(path, tmp)
        os.replace(tmp, path)
    return True


def redirect(dry=False, quiet=False):
    xdg = os.environ.get("XDG_CONFIG_HOME") or p(HOME, ".config")
    want = {
        "go": (p(xdg, "go/env"), {"GOCACHE": p(CACHE, "go-build"), "GOMODCACHE": p(CACHE, "go-mod")}, "=", None, False),
        "npm": (p(HOME, ".npmrc"), {"cache": p(CACHE, "npm")}, "=", None, False),
        "pnpm": (p(xdg, "pnpm/rc"), {"store-dir": p(CACHE, "pnpm-store")}, "=", None, False),
        "bun": (p(HOME, ".bunfig.toml"), {"dir": p(CACHE, "bun")}, " = ", "install.cache", True),
        "pip": (p(xdg, "pip/pip.conf"), {"cache-dir": p(CACHE, "pip")}, " = ", "global", False),
    }
    changed = []
    if not dry:
        for d in ("go-build", "go-mod", "npm", "pnpm-store", "bun", "pip"):
            os.makedirs(p(CACHE, d), mode=0o700, exist_ok=True)
        os.chmod(CACHE, 0o700)
    for tool, (path, kvs, sep, sec, q) in want.items():
        if set_kv(path, kvs, sep=sep, section=sec, quote=q, dry=dry):
            changed.append("%s:%s" % (tool, path))
    if not quiet:
        print("redirect: %s -> %s" % ("would change" if dry else "changed", ", ".join(changed)) if changed else
              "redirect: all tool caches already point at %s" % CACHE)
    return changed


# ---------------------------------------------------------------- clean
CACHE_DIRS = [".cache/go-build", "go/pkg/mod", "go/pkg/sumdb", ".bun/install/cache", ".npm/_cacache", ".npm/_npx",
              ".cache/pip", ".cache/pnpm", ".local/share/pnpm/store", ".cache/yarn", ".yarn/berry/cache",
              ".cache/node-gyp", ".cache/typescript", ".cache/go-mod"]
CHROMIUM_CACHE = {"Cache", "Code Cache", "GPUCache", "ShaderCache", "GrShaderCache", "GraphiteDawnCache",
                  "DawnGraphiteCache", "DawnWebGPUCache", "GPUPersistentCache", "component_crx_cache", "Crashpad",
                  "Service Worker/CacheStorage"}
FIREFOX_CACHE = {"cache2", "startupCache", "shader-cache", "jumpListCache", "thumbnails", "minidumps"}
BUILD_ALWAYS = {"node_modules", ".next", "__pycache__", ".turbo", ".parcel-cache", ".pytest_cache", ".mypy_cache",
                ".ruff_cache", ".nuxt", ".svelte-kit", ".angular"}
BUILD_IF_IGNORED = {"dist", "build", "target", "out", "coverage", ".output"}
BACKUP_CONTAINER = re.compile(r"^(backups?|bak|rollout-snap|.*[-_.]backups|deploy-snaps?)$", re.I)
BACKUP_ITEM_DIR = re.compile(r"(^|[-_.])(backup|bak)([-_.]|\d|$)|\.prev$|\.old$", re.I)
BACKUP_FILE = re.compile(r"\.(bak|orig|old|prev)$|\.bak[-_.0-9]|[-_.]backup[-_.]\d|\.prev[-_.]", re.I)
# packages always; archives only when they look like a download (platform / version / installer in the name)
INSTALL_FILE = re.compile(r"\.(deb|rpm|appimage|run|msi|dmg|snap|flatpak)$|"
                          r"(linux|amd64|x86_64|x64|arm64|aarch64|installer|setup|release|[-_.]v?\d+\.\d+).*\.(tar\.gz|tgz|tar\.xz|txz|tar\.bz2|tar\.zst|zip|7z)$", re.I)
SKIP_DESCEND = {".git", "node_modules", ".pnpm-store", "go", ".cache", ".npm", ".bun", ".yarn", "__pycache__"}


def git(repo, *args, timeout=60):
    env = dict(os.environ, GIT_TERMINAL_PROMPT="0", GIT_ASKPASS="/bin/true", SSH_ASKPASS="/bin/true",
               GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=10")
    r = subprocess.run(["git", "--no-optional-locks", "-C", repo] + list(args), capture_output=True, text=True,
                       timeout=timeout, env=env)
    return r.returncode, r.stdout, r.stderr


def repo_safe(repo):
    """(ok, reason): True only if everything in the repo is on a network remote."""
    try:
        rc, out, _ = git(repo, "remote", "-v")
        remotes = {l.split()[0]: l.split()[1] for l in out.splitlines() if len(l.split()) >= 2}
        if rc != 0 or not remotes:
            return False, "no remote"
        net = {n for n, u in remotes.items() if re.match(r"^(https?|ssh|git)://|^[\w.-]+@[\w.-]+:", u)}
        if not net:
            return False, "remote is a local path"
        rc, out, _ = git(repo, "status", "--porcelain", "--untracked-files=all", "--ignore-submodules=none")
        if rc != 0:
            return False, "git status failed"
        if out.strip():
            return False, "uncommitted/untracked changes (%d)" % len(out.splitlines())
        rc, out, _ = git(repo, "stash", "list")
        if out.strip():
            return False, "has stash"
        for n in sorted(net):
            rc, _, err = git(repo, "fetch", "--prune", "--quiet", n, timeout=120)
            if rc != 0:
                return False, "fetch %s failed: %s" % (n, (err.strip().splitlines() or ["?"])[-1][:120])
        rc, out, _ = git(repo, "for-each-ref", "--format=%(refname:short) %(objectname)", "refs/heads")
        tips = [l.split() for l in out.splitlines() if l.strip()]
        rc, head, _ = git(repo, "rev-parse", "--verify", "-q", "HEAD")
        if head.strip():
            tips.append(["HEAD", head.strip()])
        for name, sha in tips:
            ok = False
            for n in net:
                rc, o, _ = git(repo, "branch", "-r", "--contains", sha, "--list", n + "/*")
                if rc == 0 and o.strip():
                    ok = True
                    break
            if not ok:
                return False, "%s not on any remote branch" % name
        rc, out, _ = git(repo, "worktree", "list", "--porcelain")
        wts = [l[9:] for l in out.splitlines() if l.startswith("worktree ")]
        others = [w for w in wts if os.path.realpath(w) != os.path.realpath(repo) and os.path.isdir(w)]
        if others and os.path.isdir(p(repo, ".git")):
            return False, "has other worktrees (%d)" % len(others)
        return True, "clean, all branches on %s" % ",".join(sorted(net))
    except subprocess.TimeoutExpired:
        return False, "git timeout"
    except OSError as e:
        return False, "git error: %s" % e


def walk(run, depth_home=5, depth_ws=7):
    """Generic rules over home + workspace. Judges backup / installer items at once; returns (repos, build dirs)."""
    repos, builds = [], []
    def visit(d, depth, repo):
        try:
            entries = sorted(os.scandir(d), key=lambda e: e.name)
        except OSError:
            return
        here_repo = repo
        if any(e.name == ".git" for e in entries):
            here_repo = d
            repos.append((d, repo))  # (repo, enclosing repo)
        for e in entries:
            path, name = e.path, e.name
            try:
                st = e.stat(follow_symlinks=False)
            except OSError:
                continue
            if stat.S_ISLNK(st.st_mode) or name == ".git" or protected(path):
                continue
            isdir = stat.S_ISDIR(st.st_mode)
            if not here_repo:
                if (isdir and INSTALLER_NAME.search(name)) or (not isdir and INSTALL_FILE.search(name)):
                    judge_age(run, "installer", path, KEEP_DAYS)
                    continue
                if isdir and BROWSER_NAME.search(name):
                    continue  # browser installs / profiles / copies: kept (caches handled by the browser rule)
                if isdir and BACKUP_CONTAINER.match(name):
                    backup_container(run, path)
                    continue
                if (isdir and BACKUP_ITEM_DIR.search(name)) or (not isdir and BACKUP_FILE.search(name)):
                    judge_age(run, "backup", path, KEEP_DAYS)
                    continue
            if not isdir:
                continue
            if name in BUILD_ALWAYS or (name in BUILD_IF_IGNORED and here_repo and ignored(here_repo, path)):
                builds.append(path)
                continue
            if name in SKIP_DESCEND or depth <= 0 or (here_repo is None and BROWSER_NAME.search(name)):
                continue
            visit(path, depth - 1, here_repo)
    for r in ROOTS:
        visit(r, depth_home if r == HOME else depth_ws, None)
    return repos, builds


def clean_cpa(run):
    """Backups kept by CPA ops scripts: bin-/plugin-/deploy-backups, rollout-snap, *.bak* and *.prev copies."""
    for c in CPA_ALLOW:
        if os.path.isdir(c) and not os.path.islink(c):
            backup_container(run, c)
    for d in (CPA, p(CPA, "bin"), p(CPA, "static"), p(HOME, "cpa-box-bin")):
        try:
            ents = list(os.scandir(d))
        except OSError:
            continue
        for e in ents:
            if e.is_file(follow_symlinks=False) and BACKUP_FILE.search(e.name):
                judge_age(run, "backup", e.path, KEEP_DAYS)
    # package files inside ~/apps (the installed apps themselves are kept)
    stack = [(p(HOME, "apps"), 0)]
    while stack:
        d, lvl = stack.pop()
        try:
            ents = list(os.scandir(d))
        except OSError:
            continue
        for e in ents:
            if e.is_file(follow_symlinks=False) and re.search(r"\.(deb|rpm|appimage|run|msi|dmg|tar\.gz|tgz|tar\.xz|zip)$", e.name, re.I):
                judge_age(run, "installer", e.path, KEEP_DAYS)
            elif e.is_dir(follow_symlinks=False) and lvl < 2:
                stack.append((e.path, lvl + 1))


def ignored(repo, path):
    rc, _, _ = git(repo, "check-ignore", "-q", path)
    return rc == 0


def git_dirs(path, limit=200):
    """Work trees (dirs holding .git) inside path, without following symlinks."""
    out, stack = [], [path]
    while stack and len(out) < limit:
        d = stack.pop()
        try:
            ents = list(os.scandir(d))
        except OSError:
            continue
        for e in ents:
            if e.name == ".git":
                out.append(d)
            elif e.is_dir(follow_symlinks=False) and e.name != "node_modules":
                stack.append(e.path)
    return out


def judge_age(run, rule, path, keep, extra_reason=""):
    files, size, newest, xdev = scan(path)
    age = age_days(path, newest, files, size)
    if xdev:
        return run.item(rule, path, False, "crosses a mount", files, size, age)
    if in_use(path):
        return run.item(rule, path, False, "in use by a process", files, size, age)
    if age < keep:
        return run.item(rule, path, False, "changed %.1fd ago (< %gd)%s" % (age, keep, extra_reason), files, size, age)
    if os.path.isdir(path):
        for g in git_dirs(path):  # a repo inside a backup / build dir must pass the git rule too
            ok, why = repo_safe(g)
            if not ok:
                return run.item(rule, path, False, "contains git repo %s: %s" % (os.path.relpath(g, path), why), files, size, age)
    run.item(rule, path, True, "untouched %.1fd (>= %gd)%s" % (age, keep, extra_reason), files, size, age)


def backup_container(run, path):
    try:
        kids = sorted(os.scandir(path), key=lambda e: e.name)
    except OSError:
        return
    newest_snap = None
    if os.path.basename(path) == "rollout-snap":
        dirs = [k for k in kids if k.is_dir(follow_symlinks=False)]
        if dirs:
            newest_snap = max(dirs, key=lambda k: (name_time(k.name), k.stat(follow_symlinks=False).st_mtime)).path
    for k in kids:
        if k.is_symlink():
            continue
        if protected(k.path, allow=[path]):
            run.item("backup", k.path, False, "protected (secret / tailscale / ssh name)")
            continue
        if k.path == newest_snap:
            run.item("backup", k.path, False, "newest rollout snapshot (fleet rollback)")
            continue
        if k.is_dir(follow_symlinks=False) and BROWSER_NAME.search(k.name):
            run.item("backup", k.path, False, "browser profile/app copy (kept)")
            continue
        judge_age(run, "backup", k.path, KEEP_DAYS)


def clean_caches(run):
    busy = running(TOOLS_COMM, TOOLS_CMD)
    redirected = run.dry or not redirect(dry=True, quiet=True)
    for rel in CACHE_DIRS:
        path = p(HOME, rel)
        if not os.path.isdir(path) or os.path.islink(path):
            continue
        if not redirected:
            run.item("cache", path, False, "redirect not applied yet")
        elif busy:
            run.item("cache", path, False, "a build tool is running (pid %s)" % busy[0])
        elif in_use(path):
            run.item("cache", path, False, "in use by a process")
        else:
            run.item("cache", path, True, "rebuildable tool cache (now under %s)" % CACHE)
    if os.path.isdir(p(WS, ".pnpm-store")):
        path = p(WS, ".pnpm-store")
        run.item("cache", path, bool(redirected and not busy and not in_use(path)), "pnpm store (now under %s)" % CACHE)


def clean_logs(run):
    ld = p(CPA, "logs")
    pat = re.compile(r"^(v1-|error-|request-log-parts-|main-\d{4}-\d\d-\d\d).*")
    try:
        for e in os.scandir(ld):
            if e.is_file(follow_symlinks=False) and pat.match(e.name):
                st = e.stat(follow_symlinks=False)
                age = age_days(e.path, st.st_mtime, 1, st.st_blocks * 512)
                if age >= LOG_KEEP_DAYS and not in_use(e.path):
                    run.item("logs", e.path, True, "request log older than %gd" % LOG_KEEP_DAYS, 1, st.st_blocks * 512, age)
    except OSError:
        pass
    rec = p(CPA, "request-audit", "records")
    try:
        rules = list(os.scandir(rec))
    except OSError:
        rules = []
    for r in rules:
        if not r.is_dir(follow_symlinks=False):
            continue
        for day in os.scandir(r.path):
            if not day.is_dir(follow_symlinks=False):
                continue  # index.jsonl is being appended to: never touched
            files, size, newest, xdev = scan(day.path)
            age = age_days(day.path, newest, files, size)
            if xdev or in_use(day.path):
                continue
            if age >= LOG_KEEP_DAYS:
                run.item("logs", day.path, True, "request-audit day older than %gd" % LOG_KEEP_DAYS, files, size, age)


def clean_browser_caches(run):
    chrome_busy = running(r"^(chrome|chromium|google-chrome|chrome_crashpad)", r"/(chrome|chromium)( |$)")
    ff_busy = running(r"^(firefox|firefox-bin|GeckoMain|Web Content|Isolated Web)", r"/firefox(-bin)?( |$)")
    ads_busy = running(r"adspower|sunbrowser|flowerbrowser", r"adspower|sunbrowser")
    def chromium_profile_caches(base, busy, label):
        if not os.path.isdir(base) or os.path.islink(base):
            return
        stack = [(base, 0)]
        while stack:
            d, lvl = stack.pop()
            try:
                ents = list(os.scandir(d))
            except OSError:
                continue
            for e in ents:
                if not e.is_dir(follow_symlinks=False):
                    continue
                if e.name in CHROMIUM_CACHE:
                    if busy:
                        run.item("browser", e.path, False, "%s is running (pid %s)" % (label, busy[0]))
                    elif in_use(e.path):
                        run.item("browser", e.path, False, "in use by a process")
                    else:
                        run.item("browser", e.path, True, "%s cache subdir (profile data kept)" % label)
                elif lvl < 3 and e.name not in ("Extensions", "IndexedDB", "Local Storage", "Session Storage"):
                    stack.append((e.path, lvl + 1))
    chromium_profile_caches(p(HOME, "chrome-profile"), chrome_busy, "Chrome")
    chromium_profile_caches(p(HOME, ".config/adspower_global"), ads_busy, "AdsPower")
    # firefox profiles: any dir holding prefs.js / times.json at depth <= 4
    ff_roots = []
    for r in ROOTS:
        stack = [(r, 0)]
        while stack:
            d, lvl = stack.pop()
            try:
                ents = list(os.scandir(d))
            except OSError:
                continue
            names = {e.name for e in ents}
            if "prefs.js" in names or "times.json" in names:
                ff_roots.append(d)
                continue
            for e in ents:
                if e.is_dir(follow_symlinks=False) and lvl < 4 and e.name not in SKIP_DESCEND and not (
                        e.path in (p(HOME, "sand-data"), p(HOME, "tailscale"), p(HOME, ".ssh"), p(HOME, "chrome-profile"))):
                    stack.append((e.path, lvl + 1))
    for prof in ff_roots:
        for c in FIREFOX_CACHE:
            path = p(prof, c)
            if os.path.isdir(path) and not os.path.islink(path):
                if ff_busy:
                    run.item("browser", path, False, "firefox is running (pid %s)" % ff_busy[0])
                else:
                    run.item("browser", path, not in_use(path), "firefox profile cache (profile kept)")
    mc = p(HOME, ".cache/mozilla")
    if os.path.isdir(mc):
        run.item("browser", mc, not ff_busy and not in_use(mc), "firefox disk cache" + (" (firefox running)" if ff_busy else ""))


def clean_builds(run, builds):
    gone = [i["path"] for i in run.items if i["rule"] == "git" and i["action"] in ("deleted", "would_delete")]
    for b in builds:
        if not any(under(b, g) for g in gone):
            judge_age(run, "build", b, KEEP_DAYS)


def clean_repos(run, repos):
    repo_set = {r for r, _ in repos}
    for repo, outer in repos:
        if outer:  # nested repo: judged with its enclosing repo
            continue
        if protected(repo):
            continue
        nested = [r for r in repo_set if r != repo and under(r, repo)]
        files, size, newest, xdev = scan(repo, skip_git_internals=True)
        for n in nested:
            newest = max(newest, scan(n, skip_git_internals=True)[2])
        hint = 0
        for r in [repo] + nested:  # newest commit / checkout / pull in the repo (reflog survives a copy-in)
            for args in (("log", "-1", "--format=%ct", "HEAD"), ("log", "-g", "-1", "--format=%ct", "HEAD")):
                try:
                    rc, o, _ = git(r, *args, timeout=20)
                    hint = max(hint, int(o.strip() or 0)) if rc == 0 else hint
                except (subprocess.TimeoutExpired, ValueError, OSError):
                    pass
        age = (NOW - last_change(repo, files, size, newest, hint=hint or None)) / DAY
        if xdev:
            run.item("git", repo, False, "crosses a mount", files, size, age)
            continue
        if in_use(repo):
            run.item("git", repo, False, "in use by a process", files, size, age)
            continue
        if age < KEEP_DAYS:
            run.item("git", repo, False, "changed %.1fd ago (< %gd)" % (age, KEEP_DAYS), files, size, age)
            continue
        ok, why = True, ""
        for r in [repo] + nested:
            ok, why = repo_safe(r)
            if not ok:
                why = ("%s: %s" % (os.path.relpath(r, repo), why)) if r != repo else why
                break
        if ok:
            # untracked files outside nested repos are covered by the outer status; nested ones by their own
            run.item("git", repo, True, "untouched %.1fd, %s" % (age, why), files, size, age)
        else:
            run.item("git", repo, False, "untouched %.1fd but %s" % (age, why), files, size, age)


def report_unknown(run):
    """Big top-level dirs no rule covered: only reported."""
    for r in ROOTS:
        try:
            ents = list(os.scandir(r))
        except OSError:
            continue
        for e in ents:
            if not e.is_dir(follow_symlinks=False) or e.path in run.seen:
                continue
            files, size, newest, _ = scan(e.path)
            if size >= UNKNOWN_MB * 2 ** 20:
                rec = run.log({"rule": "unknown", "action": "kept", "path": e.path, "files": files, "bytes": size,
                               "age_days": round(age_days(e.path, newest), 1), "reason": "size report (after cleaning)"})
                run.items.append(rec)


def tree_totals():
    out = {}
    for r in ROOTS:
        f, s, _, _ = scan(r)
        out[os.path.basename(r) or r] = {"files": f, "bytes": s}
    return out


def clean(dry, as_json=False, quiet=False):
    global USED, PROCS
    try:
        os.nice(10)
    except OSError:
        pass
    lock = open(p(LOGDIR, ".janitor.lock") if os.path.isdir(LOGDIR) else "/tmp/.box-janitor.lock", "w")
    import fcntl
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except OSError:
        print("janitor already running")
        return 1
    if os.path.exists(p(CPA, ".maintenance")) and not dry:
        print("CPA .maintenance set: not cleaning")
        return 0
    run = Run(dry)
    t0 = time.time()
    before = tree_totals()
    if not dry:
        redirect(quiet=True)
    USED, PROCS = proc_scan()
    global WINDOWS, LEDGER
    WINDOWS = copyin_windows()
    try:
        LEDGER = json.load(open(LEDGER_PATH))
    except (OSError, ValueError):
        LEDGER = {}
    clean_caches(run)
    clean_logs(run)
    clean_browser_caches(run)
    clean_cpa(run)
    repos, builds = walk(run)
    clean_repos(run, repos)
    clean_builds(run, builds)
    after = tree_totals() if not dry else None
    try:  # keep ledger entries for paths that still exist
        keep = {k: v for k, v in LEDGER.items() if os.path.lexists(k) and k not in LEDGER_NEW}
        keep.update({k: v for k, v in LEDGER_NEW.items() if os.path.lexists(k)})
        with open(LEDGER_PATH + ".tmp", "w") as f:
            json.dump(keep, f)
        os.replace(LEDGER_PATH + ".tmp", LEDGER_PATH)
    except OSError:
        pass
    report_unknown(run)
    s = run.summary({"before": before, "after": after, "secs": round(time.time() - t0, 1), "keep_days": KEEP_DAYS,
                     "log_keep_days": LOG_KEEP_DAYS})
    if dry:
        s["would_free"] = sum(i["bytes"] or 0 for i in run.items if i["action"] == "would_delete")
    if as_json:
        print(json.dumps({"summary": s, "items": [i for i in run.items if i["action"] != "kept" or (i["bytes"] or 0) >= 20 * 2 ** 20]}, ensure_ascii=False))
    elif not quiet:
        print_human(run, s)
    return 0


def mb(b):
    return "%.0fM" % (b / 2 ** 20) if b < 2 ** 30 else "%.1fG" % (b / 2 ** 30)


def print_human(run, s):
    print("== %s janitor %s run %s (%.0fs)" % (HOST, s["mode"], s["run"], s["secs"]))
    for k, v in s["before"].items():
        a = (s.get("after") or {}).get(k)
        print("  %-10s before %s / %d files%s" % (k, mb(v["bytes"]), v["files"],
              ("   after %s / %d files" % (mb(a["bytes"]), a["files"])) if a else ""))
    acts = [i for i in run.items if i["action"] != "kept"]
    for rule in ("cache", "logs", "browser", "backup", "installer", "build", "git"):
        its = [i for i in acts if i["rule"] == rule]
        if its:
            print("  -- %s: %d items, %s, %d files" % (rule, len(its), mb(sum(i["bytes"] for i in its)), sum(i["files"] for i in its)))
            for i in sorted(its, key=lambda x: -x["bytes"])[:25]:
                print("     %-12s %7s %7d  %s" % (i["action"], mb(i["bytes"]), i["files"], i["path"]))
            if len(its) > 25:
                print("     ... %d more (see %s)" % (len(its) - 25, JSONL))
    kept = [i for i in run.items if i["action"] == "kept" and (i["bytes"] or 0) >= 20 * 2 ** 20]
    if kept:
        print("  -- kept (>=20M):")
        for i in sorted(kept, key=lambda x: -x["bytes"])[:40]:
            print("     %-9s %7s %7d  %s  [%s]" % (i["rule"], mb(i["bytes"]), i["files"], i["path"], i["reason"]))
    if s["mode"] == "dry-run":
        print("  would free %s" % mb(s.get("would_free", 0)))


# ---------------------------------------------------------------- swap log
def rd(path, limit=400000):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read(limit)
    except OSError:
        return None


def tail_lines(path, n):
    try:
        with open(path, "rb") as f:
            f.seek(0, 2)
            size = f.tell()
            f.seek(max(0, size - 256 * 1024))
            return [l for l in f.read().decode("utf-8", "replace").splitlines()[-n:] if l.strip()]
    except OSError:
        return []


def ts_info():
    out = {}
    tsbin = p(HOME, "tailscale/tailscale")
    sock = p(HOME, "tailscale/tailscaled.sock")
    try:
        r = subprocess.run([tsbin, "--socket=" + sock, "status", "--self", "--json"], capture_output=True, text=True, timeout=10)
        j = json.loads(r.stdout)
        me = j.get("Self") or {}
        out = {"ts_name": (me.get("DNSName") or "").split(".")[0] or me.get("HostName"), "ts_ip": (me.get("TailscaleIPs") or [None])[0]}
    except Exception:
        pass
    return out


def swaplog():
    boot_id = (rd("/proc/sys/kernel/random/boot_id") or "").strip()
    last = tail_lines(SWAPLOG, 50)
    prev = None
    for l in reversed(last):
        try:
            j = json.loads(l)
        except ValueError:
            continue
        if j.get("event", "boot") == "boot":
            prev = j
            break
    if prev and prev.get("boot_id") == boot_id:
        print("swaplog: boot %s already recorded" % boot_id)
        return 0
    hb = rd(HEARTBEAT, 100)
    try:
        hb = int(float(hb.strip())) if hb else None
    except ValueError:
        hb = None
    btime = None
    for line in (rd("/proc/stat") or "").splitlines():
        if line.startswith("btime "):
            btime = int(line.split()[1])
    rec = {"event": "boot", "ts": ts(), "host": HOST, "boot_id": boot_id, "btime": btime,
           "btime_local": ts(btime) if btime else None, "uptime_s": int(float((rd("/proc/uptime") or "0").split()[0]))}
    rec.update(ts_info())
    cs = rd("/tmp/sand-copy-in-status.json")
    if cs:
        try:
            c = json.loads(cs)
            rec["copy_in"] = {k: c.get(k) for k in ("phase", "outcome", "reason", "seedSource", "restored", "total", "bytes",
                                                     "downloadedBytes", "localMatchedFiles", "startedAtMs", "writtenAtMs",
                                                     "storeSizeBucket", "deletedFiles") if k in c}
            if c.get("startedAtMs") and c.get("writtenAtMs"):
                rec["copy_in"]["secs"] = round((c["writtenAtMs"] - c["startedAtMs"]) / 1000.0, 1)
        except ValueError:
            rec["copy_in_raw"] = cs[:500]
    stages, other = {}, {}
    for line in (rd("/tmp/sand-box-telemetry.log", 600000) or "").splitlines():
        if '"boot_stage"' in line or '"host_boot_fetch"' in line or '"egress_tunnel"' in line:
            try:
                j = json.loads(line)
            except ValueError:
                continue
            if j.get("kind") == "boot_stage":
                stages[j.get("stage")] = j.get("durationMs")
            elif j.get("kind") == "host_boot_fetch":
                other["host_boot_fetch_ms"] = j.get("durationMs")
                other["host_version"] = j.get("toVersion")
    rec["boot_stages_ms"] = stages
    rec.update(other)
    rec["prev_heartbeat"] = hb
    rec["downtime_s"] = (btime - hb) if (btime and hb) else None
    if prev:
        rec["prev_host"] = prev.get("host")
        rec["vm_changed"] = prev.get("host") != HOST
    t0 = time.time()
    try:
        os.nice(10)
    except OSError:
        pass
    rec["sizes"] = tree_totals()
    rec["sizes_secs"] = round(time.time() - t0, 1)
    append_swap(rec)
    print("swaplog: recorded boot %s (downtime %ss, copy-in %s)" % (boot_id, rec["downtime_s"], (rec.get("copy_in") or {}).get("secs")))
    return 0


def append_swap(rec):
    with open(SWAPLOG, "a", encoding="utf-8") as f:
        f.write(json.dumps(rec, ensure_ascii=False) + "\n")
    bound_file(SWAPLOG, 2000)


def pause(frm, to):
    frm, to = int(frm), int(to)
    append_swap({"event": "pause", "ts": ts(), "host": HOST, "from": frm, "to": to, "gap_s": to - frm,
                 "boot_id": (rd("/proc/sys/kernel/random/boot_id") or "").strip()})
    return 0


def report():
    out = {"host": HOST, "heartbeat": None, "swap_tail": [], "janitor_last": None}
    hb = rd(HEARTBEAT, 100)
    try:
        out["heartbeat"] = int(float(hb.strip())) if hb else None
    except ValueError:
        pass
    for l in tail_lines(SWAPLOG, 20):
        try:
            out["swap_tail"].append(json.loads(l))
        except ValueError:
            pass
    try:
        out["janitor_last"] = json.loads(rd(LAST) or "null")
    except ValueError:
        pass
    print(json.dumps(out, ensure_ascii=False))
    return 0


def main(argv):
    if not argv or argv[0] in ("-h", "--help", "help"):
        print(__doc__)
        return 0
    cmd, rest = argv[0], argv[1:]
    dry = "--dry-run" in rest or "-n" in rest
    if cmd == "redirect":
        redirect(dry=dry)
        return 0
    if cmd == "clean":
        return clean(dry, as_json="--json" in rest, quiet="--quiet" in rest)
    if cmd == "swaplog":
        return swaplog()
    if cmd == "pause":
        return pause(rest[0], rest[1])
    if cmd == "report":
        return report()
    print("unknown command %s" % cmd, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
