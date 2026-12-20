# TierFlow 1.11+ daemon sections. Runs standalone (bash tests/v11x-daemon.sh) or sourced by a v11x runner.
# Each tf-watch daemon tick (lease, outcomes, wallet, fleet, research, inventory, improve) runs against stub tools,
# a broken tool shows "failed" while the others still run, cadence files are respected, a laptop skips the fleet,
# research and inventory ticks unless it opted in, and the macOS fail-safe path (KERN_PROCARGS2) stays intact.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  DX_STANDALONE=1
fi
DX="$(mktemp -d)"
DX_OLD_STATE="${TF_STATE-}"; DX_OLD_TEST="${TF_TEST-}"
export TF_TEST=1
export TF_STATE="$DX/state"; mkdir -p "$TF_STATE" "$DX/home" "$DX/bin" "$DX/hroot" "$DX/sess"
DXB="$D/plugins/tierflow/bin"
for f in tf-watch-advise tf-watch-triage; do ln -s "$DXB/$f" "$DX/bin/$f"; done

cat > "$DX/drive.py" <<'PYEOF'
import contextlib, importlib.machinery, importlib.util, io, json, os, sys

TW, DXD = sys.argv[1], os.environ["DX"]
BIN = os.path.join(DXD, "bin")
CALLS = os.path.join(DXD, "calls.log")
INV_RC = os.path.join(DXD, "inv.rc")
os.environ.update({"CALLS": CALLS, "INV_RC": INV_RC, "TF_WATCH_BIN_DIR": BIN, "HOME": os.path.join(DXD, "home"),
                   "CLAUDE_CONFIG_DIR": os.path.join(DXD, "home", ".claude"), "TF_WATCH_HARNESS_ROOT": os.path.join(DXD, "hroot"),
                   "TF_WATCH_SESSIONS_DIR": os.path.join(DXD, "sess")})
for k in ("TF_WATCH_PROC", "TF_WATCH_MONO", "TF_WATCH_LOOP_SEC"):
    os.environ.pop(k, None)
ld = importlib.machinery.SourceFileLoader("tfw11x", TW)
sp = importlib.util.spec_from_loader("tfw11x", ld)
w = importlib.util.module_from_spec(sp)
ld.exec_module(w)

N = [0]
BAD = []
def chk(name, got, want):
    N[0] += 1
    if got != want:
        BAD.append("FAIL: %s: got [%r] want [%r]" % (name, got, want))

HDR = ("import os\n"
       "def log(*a):\n"
       "    open(os.environ['CALLS'], 'a').write(' '.join(str(x) for x in a) + '\\n')\n")
GOOD = {
    "tf-lease": HDR + "def tick(now_ts=None):\n    log('lease', int(now_ts))\n    return []\n",
    "tf-outcomes": HDR + "def tick(now=None, repo=None):\n    log('outcomes', int(now), repo)\n    return []\n",
    "tf-wallet": HDR + "def tick(now=None, repos=None):\n    log('wallet', int(now), repos)\n    return []\n",
    "tf-fleet": HDR + "def tick(now_ts=None):\n    log('fleet', int(now_ts))\n    return []\n"
                      "def main(argv):\n    log('research', *argv)\n    print('noise')\n    return 0\n",
    "tf-inventory": HDR + "CHANGED_RC = 10\n"
                          "def check(project=None):\n    log('inv-check', project)\n    return int(open(os.environ['INV_RC']).read())\n"
                          "def run_scan(now=None, use_cli=False, project=None, quiet=True):\n    log('inv-scan', int(now), use_cli, quiet)\n",
    "tf-classify": HDR + "def run(as_json):\n    log('classify', as_json)\n    print('noise')\n    return 0\n",
    "tf-improve": HDR + "def tick(core, now):\n    log('improve', hasattr(core, 'append_finding'), int(now))\n    return {}\n",
}
ALL = ["lease", "outcomes", "wallet", "fleet", "research", "inventory", "improve"]
T0 = 1000000

def reset(**over):
    """Fresh scenario: stubs written (over[name]=source replaces one, None removes it), no cadence files, no calls."""
    for f in list(GOOD):
        p = os.path.join(BIN, f)
        if os.path.lexists(p):
            os.unlink(p)
        src = over.get(f, GOOD[f])
        if src is not None:
            open(p, "w").write(src)
    for p in (CALLS,):
        if os.path.exists(p):
            os.unlink(p)
    for f in ("machine.json", "fleet.json"):
        p = os.path.join(w.STATE, f)
        if os.path.exists(p):
            os.unlink(p)
    td = os.path.join(w.WATCH, "ticks")
    if os.path.isdir(td):
        for f in os.listdir(td):
            os.unlink(os.path.join(td, f))
    open(INV_RC, "w").write("10")
    w._MODS.clear()

def calls():
    try:
        out = [l.strip() for l in open(CALLS) if l.strip()]
    except OSError:
        out = []
    open(CALLS, "w").close()
    return out

def once(d, t):
    os.environ["TF_WATCH_NOW"] = str(t)
    err = io.StringIO()
    with contextlib.redirect_stderr(err):
        d.once()
    hb = json.load(open(os.path.join(w.WATCH, "heartbeat")))
    return calls(), hb, err.getvalue()

def put(name, obj):
    with open(os.path.join(w.STATE, name), "w") as f:
        json.dump(obj, f)

def last(name):
    try:
        return json.load(open(os.path.join(w.WATCH, "ticks", name)))["last"]
    except (OSError, ValueError, KeyError):
        return None

# ---- 1. every tick runs once with stubs, in order, through the adapters; heartbeat lists the modules
reset()
d = w.Daemon()
c, hb, err = once(d, T0)
chk("1 first loop: each tick once, scan+classify only after check rc 10",
    c, ["lease %d" % T0, "outcomes %d None" % T0, "wallet %d None" % T0, "research research-tick", "inv-check None",
        "inv-scan %d False True" % T0, "classify False", "improve True %d" % T0])
chk("1 no fleet.json: no fleet tick", [x for x in c if x.startswith("fleet")], [])
chk("1 stub output is not printed by the daemon", "noise" in err, False)
chk("1 modules", {k: hb["modules"].get(k) for k in ALL}, {k: "ok" for k in ALL})
chk("1 no module failed fails", hb["fails"], 0)
chk("1 each ran tick has a cadence file", sorted(os.listdir(os.path.join(w.WATCH, "ticks"))),
    sorted(["lease", "outcomes", "wallet", "research", "inventory", "improve"]))

# ---- 2. cadence: every-loop ticks run each loop, the others wait for their interval
c, hb, err = once(d, T0 + 10)
chk("2 +10 s: only the every-loop ticks", c, ["lease %d" % (T0 + 10), "improve True %d" % (T0 + 10)])
c, hb, err = once(d, T0 + 301)
chk("2 +301 s: wallet is due (5 min)", [x.split()[0] for x in c], ["lease", "wallet", "improve"])
open(INV_RC, "w").write("0")
c, hb, err = once(d, T0 + 650)
chk("2 +650 s: research and inventory due (10 min); check rc 0 means no scan or classify",
    [x.split()[0] for x in c], ["lease", "wallet", "research", "inv-check", "improve"])
c, hb, err = once(d, T0 + 3700)
chk("2 +3700 s: outcomes due (hourly)", [x.split()[0] for x in c], ["lease", "outcomes", "wallet", "research", "inv-check", "improve"])
chk("2 cadence file holds the last run", (last("outcomes"), last("wallet"), last("lease")), (T0 + 3700, T0 + 3700, T0 + 3700))
chk("2 clock set back: a future stamp is due again", [x.split()[0] for x in once(d, T0)[0]][:3], ["lease", "outcomes", "wallet"])

# ---- 3. fleet tick: only with fleet.json, every loop
reset()
put("fleet.json", {"self": "a", "machines": []})
d = w.Daemon()
c, hb, err = once(d, T0)
chk("3 fleet.json: fleet tick runs after wallet", [x.split()[0] for x in c],
    ["lease", "outcomes", "wallet", "fleet", "research", "inv-check", "inv-scan", "classify", "improve"])
c, hb, err = once(d, T0 + 5)
chk("3 fleet runs every loop", [x.split()[0] for x in c], ["lease", "fleet", "improve"])

# ---- 4. broken, raising and missing modules: others still run, loop and heartbeat go on
reset(**{"tf-wallet": "def tick(:\n"})
d = w.Daemon()
c, hb, err = once(d, T0)
chk("4 syntax-broken wallet: failed in the heartbeat", hb["modules"].get("wallet"), "failed")
chk("4 the other modules ok", {k: hb["modules"].get(k) for k in ALL if k != "wallet"}, {k: "ok" for k in ALL if k != "wallet"})
chk("4 the other ticks still ran", [x.split()[0] for x in c],
    ["lease", "outcomes", "research", "inv-check", "inv-scan", "classify", "improve"])
chk("4 load failure logged", "tf-wallet failed to load" in err, True)
reset(**{"tf-lease": HDR + "def tick(now_ts=None):\n    raise RuntimeError('stub boom')\n"})
d = w.Daemon()
c, hb, err = once(d, T0)
chk("4 raising lease tick: logged", "lease_tick failed: RuntimeError: stub boom" in err, True)
chk("4 raising lease tick: the rest ran", [x.split()[0] for x in c],
    ["outcomes", "wallet", "research", "inv-check", "inv-scan", "classify", "improve"])
chk("4 raising tick: heartbeat written, loop not counted failed", (hb["fails"], hb["modules"].get("lease")), (0, "ok"))
c, hb, err = once(d, T0 + 1)
chk("4 raising tick again: still going", "improve" in [x.split()[0] for x in c], True)
reset(**{"tf-fleet": HDR + "def tick(now_ts=None):\n    raise SystemExit(3)\ndef main(argv):\n    raise SystemExit(4)\n"})
put("fleet.json", {"self": "a", "machines": []})
d = w.Daemon()
c, hb, err = once(d, T0)
chk("4 SystemExit in a tool does not stop the loop", [x.split()[0] for x in c],
    ["lease", "outcomes", "wallet", "inv-check", "inv-scan", "classify", "improve"])
reset(**{"tf-outcomes": None, "tf-improve": None})
d = w.Daemon()
c, hb, err = once(d, T0)
chk("4 missing files: keys left out", sorted(k for k in hb["modules"] if k in ALL),
    sorted(["lease", "wallet", "fleet", "research", "inventory"]))
chk("4 missing files: no calls for them", [x for x in c if x.split()[0] in ("outcomes", "improve")], [])
# module_states itself breaking: the fallback lists what exists, as failed
reset(**{"tf-outcomes": None})
d = w.Daemon()
orig = w.module_states
def boom():
    raise RuntimeError("states boom")
w.module_states = boom
c, hb, err = once(d, T0)
w.module_states = orig
want = {k: "failed" for k in ("advise", "triage", "guard", "flake", "lease", "wallet", "fleet", "research", "inventory", "improve")}
chk("4 fallback dict: required four plus the optional ones that exist", hb["modules"], want)
chk("4 module_states failure counts as a failed section", hb["fails"], 1)

# ---- 5. laptop: fleet, research, inventory skipped unless the services opt-in is set
reset()
put("machine.json", {"role": "laptop", "may_sleep": True})
put("fleet.json", {"self": "a", "machines": []})
d = w.Daemon()
c, hb, err = once(d, T0)
chk("5 laptop: only lease, outcomes, wallet, improve", [x.split()[0] for x in c], ["lease", "outcomes", "wallet", "improve"])
chk("5 laptop: skipped ticks leave no cadence file", [last(n) for n in ("fleet", "research", "inventory")], [None, None, None])
chk("5 laptop: modules still reported", hb["modules"].get("inventory"), "ok")
reset()
put("machine.json", {"role": "laptop", "may_sleep": True, "services": True})
put("fleet.json", {"self": "a", "machines": []})
d = w.Daemon()
c, hb, err = once(d, T0)
chk("5 laptop with services opt-in: all run", [x.split()[0] for x in c],
    ["lease", "outcomes", "wallet", "fleet", "research", "inv-check", "inv-scan", "classify", "improve"])
reset()
put("machine.json", {"role": "worker", "may_sleep": False})
put("fleet.json", {"self": "a", "machines": []})
d = w.Daemon()
c, hb, err = once(d, T0)
chk("5 worker: all run", "fleet" in [x.split()[0] for x in c] and "inv-scan %d False True" % T0 in c, True)
reset()
open(os.path.join(w.STATE, "machine.json"), "w").write("not json")
d = w.Daemon()
c, hb, err = once(d, T0)
chk("5 broken machine.json: treated as not a laptop", "inv-scan %d False True" % T0 in c, True)

# ---- 6. macOS fail-safe path (KERN_PROCARGS2) stays intact
src = open(TW).read()
chk("6 sysctl KERN_PROCARGS2 mib kept", "(1, 49, int(pid))" in src and "KERN_PROCARGS2" in src, True)
chk("6 unreadable env on a platform that cannot read it: None, never raises",
    w._darwin_env(2 ** 30) is None, True)
real_linux, real_env = w._LINUX, w._darwin_env
os.environ.pop("TF_WATCH_PROC", None)
try:
    w._LINUX = False
    w._darwin_env = lambda pid: None
    chk("6 env not readable: proc_env None (callers treat the process as unknown)", w.proc_env(4242), None)
    w._darwin_env = lambda pid: [b"HOME=/x", b"CLAUDECODE=1", b"CLAUDE_CODE_SESSION_ID=abc"]
    chk("6 env readable: parsed", w.proc_env(4242), {"claudecode": True, "sid": "abc"})
    w._darwin_env = lambda pid: [b"HOME=/x"]
    chk("6 env without the marker: not a claude process", w.proc_env(4242), {"claudecode": False, "sid": None})
finally:
    w._LINUX, w._darwin_env = real_linux, real_env

print("\n".join(BAD))
print("PASS %d" % N[0] if not BAD else "FAILED %d" % len(BAD))
sys.exit(1 if BAD else 0)
PYEOF
rc=0
out="$(DX="$DX" PYTHONDONTWRITEBYTECODE=1 python3 -I "$DX/drive.py" "$DXB/tf-watch" 2>&1)" || rc=$?
case "$out" in *FAIL*|*Traceback*) echo "$out"; exit 1;; esac
eq "$rc" "0" "daemon tick driver rc"
has "$out" "PASS" "daemon tick driver passed"
ok

# the daemon test files themselves hold no home paths, tailnet hosts, routine ids or IPs
SC_H="/Us""ers/|/ho""me/[A-Za-z]"; SC_T="\\.ts""\\.net"
r="$(/usr/bin/grep -nE "$SC_H|$SC_T" "$D/tests/v11x-daemon.sh" | head -n 3 || true)"
eq "$r" "" "scrub: no home paths or tailnet hosts in the daemon test"

rm -rf "$DX"
if [ -n "$DX_OLD_STATE" ]; then export TF_STATE="$DX_OLD_STATE"; fi
if [ -n "$DX_OLD_TEST" ]; then export TF_TEST="$DX_OLD_TEST"; else unset TF_TEST; fi
if [ -n "${DX_STANDALONE-}" ]; then echo "v11x-daemon: $n checks passed"; fi
