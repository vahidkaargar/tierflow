# TierFlow 1.9 A2 checks: tf-watch-advise (log reader, 12-pattern engine, dedupe, caps, masking, CLI).
# Runs standalone (bash tests/v19-watch-advise.sh) or sourced by tests/run.sh. No network; fake clock, fake process seams.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  A2_STANDALONE=1
fi
A2="$(mktemp -d "${TMPDIR:-/tmp}/tfa.XXXXXX")"; [ "${#A2}" -lt 40 ] || { rm -rf "$A2"; A2="$(mktemp -d /tmp/tfa.XXXXXX)"; TFT_EXTRA="${TFT_EXTRA-}${TFT_EXTRA:+ }$A2"; }  # short path: tf-watch-advise masks 40+ char path runs, macOS TMPDIR is /var/folders/...
ADV="$D/plugins/tierflow/bin/tf-watch-advise"
FX="$D/tests/fixtures/watch"

cat > "$A2/body.py" <<'PYEOF'
import importlib.machinery, importlib.util, json, os, shutil, subprocess, sys, tempfile, time

ADV, FX, ROOT = sys.argv[1], sys.argv[2], sys.argv[3]
os.environ["TF_TEST"] = "1"
NOW = 1800000000.0
os.environ["TF_WATCH_HARNESS_ROOT"] = os.path.join(ROOT, "noharness")
_l = importlib.machinery.SourceFileLoader("adv", ADV)
_s = importlib.util.spec_from_loader("adv", _l)
adv = importlib.util.module_from_spec(_s)
_l.exec_module(adv)

_n = [0]
def chk(name, got, want):
    _n[0] += 1
    if got != want:
        print("FAIL: %s: got [%r] want [%r]" % (name, got, want))
        sys.exit(1)
def has(name, hay, needle):
    _n[0] += 1
    if needle not in hay:
        print("FAIL: %s: [%s] lacks [%s]" % (name, hay, needle))
        sys.exit(1)
def lacks(name, hay, needle):
    _n[0] += 1
    if needle in hay:
        print("FAIL: %s: [%s] has [%s]" % (name, hay, needle))
        sys.exit(1)

_cnt = [0]
MONO = [1000.0]
def fresh(clear_env=True):
    _cnt[0] += 1
    st = os.path.join(ROOT, "st%d" % _cnt[0])
    os.makedirs(os.path.join(st, "watch", "logs"))
    os.environ["TF_STATE"] = st
    for k in ("TF_WATCH_SESSIONS_DIR", "TF_WATCH_PROJECTS_DIR", "TF_WATCH_OPENFILES", "TF_WATCH_PGROUPS",
              "TF_WATCH_PROC"):
        os.environ.pop(k, None)
    MONO[0] += 100000.0
    os.environ["TF_WATCH_MONO"] = str(MONO[0])
    return st
def tick(sec=20.0):
    MONO[0] += sec
    os.environ["TF_WATCH_MONO"] = str(MONO[0])
def sc(tasks, persist=True, n=2, now=NOW):
    """n scans 20 s apart in monotonic time; returns all findings."""
    out = []
    for i in range(n):
        out += adv.scan(now, tasks, persist=persist)
        tick()
    return out
def by(fs, pat):
    return [f for f in fs if f["pattern"] == pat]
def task(tid, sid="S1", **kw):
    t = {"id": tid, "source": "run", "sid": sid, "cmd0": "bash", "state": "running", "startedAt": NOW - 1000,
         "lastOutput": NOW - 5, "log": None, "exit": None, "pid": None, "pgid": None}
    t.update(kw)
    return t
def lg(name):
    return os.path.join(FX, "logs", name)
def wr(path, text, mode="w"):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, mode) as f:
        f.write(text)
    return path
def inbox(st, sid, recs):
    for i, r in enumerate(recs):
        r = dict(r)
        wr(os.path.join(st, "watch", "inbox", "%s-%d.json" % (sid, int(NOW) - 600 + i)), json.dumps(r))

# ---- real_log
for cmd, want in [("bash job.sh > /x/a.log 2>&1", "/x/a.log"), ("bash job.sh >> /x/b.log", "/x/b.log"),
                  ("bash job.sh 2>&1 > /x/c.log", "/x/c.log"), ("bash job.sh | tee /x/d.log", "/x/d.log"),
                  ("bash job.sh 2>&1 | tee -a /x/e.log", "/x/e.log"), ("bash job.sh &> /x/f.log", "/x/f.log"),
                  ("bash job.sh >/x/g.log", "/x/g.log"), ("bash job.sh 2>&1", None), ("bash job.sh > /dev/null", None),
                  ("bash job.sh 2> /x/err.log", None), ("bash job.sh > $LOG", None), ("echo hi >&2", None), ("", None),
                  ("bash job.sh > 'my.log'", "my.log")]:
    chk("real_log %r" % cmd, adv.real_log(cmd), want)
chk("real_log cwd", adv.real_log("x > out.log", "/w"), "/w/out.log")

# ---- patterns: each fires with the expected advice
st = fresh()
fs = sc([task("j1", log=lg("job-rcmask.log"), exit={"code": 0, "at": NOW - 10}, state="done")])
rc = by(fs, "rc-mask")
chk("rc-mask fires once", len(rc), 1)
has("rc-mask line", rc[0]["line"], "j1 exited 0 but step npm-test failed (RC=1)")
has("rc-mask cmd", rc[0]["line"], "grep -n 'STEP=npm-test RC=1'")
chk("rc-mask severity", rc[0]["severity"], 3)
chk("rc-mask action", rc[0]["action"], None)
chk("rc-mask suppresses test-fail dup", len(by(fs, "test-fail")), 0)
chk("finding fields", sorted(k for k in rc[0] if k in ("id", "sid", "pattern", "severity", "line", "evidence", "action")),
    ["action", "evidence", "id", "line", "pattern", "severity", "sid"])
has("rc-mask evidence", rc[0]["evidence"], "STEP=npm-test RC=1")
chk("rc-mask line short", len(rc[0]["line"]) <= 220, True)

st = fresh()
fs = sc([task("j2", log=lg("job-rcmask.log"), exit={"code": 1, "at": NOW - 10}, state="failed")])
chk("exit 1: no rc-mask", len(by(fs, "rc-mask")), 0)
tfl = by(fs, "test-fail")
chk("node test-fail once", len(tfl), 1)
has("node name", tfl[0]["line"], "handles retry on 503")
has("node loc", tfl[0]["line"], "retry.test.js:88")
has("node duration", tfl[0]["line"], "92.7s")

for name, want_name, want_loc in [("pytest-failed.log", "test_y", "tests/x.py:42"),
                                  ("pytest-internal.log", "INTERNALERROR", None),
                                  ("vitest.log", "math > adds numbers", "src/a.test.ts:12"),
                                  ("jest.log", "cart", "src/b.test.js:14")]:
    st = fresh()
    fs = sc([task("t-" + name[:6], log=lg(name), exit={"code": 1, "at": NOW - 10}, state="failed")])
    f = by(fs, "test-fail")
    chk("test-fail %s count" % name, len(f), 1)
    has("test-fail %s name" % name, f[0]["line"], want_name)
    if want_loc:
        has("test-fail %s loc" % name, f[0]["line"], want_loc)
    chk("test-fail %s severity" % name, f[0]["severity"], 2)
    has("test-fail %s evidence" % name, f[0]["evidence"], want_name.split(" > ")[0] if name != "jest.log" else "cart")

# clean fixture: zero findings, also for running and done
st = fresh()
chk("clean log", sc([task("c1", log=lg("clean.log"), exit={"code": 0, "at": NOW - 10}, state="done")], n=3), [])
chk("clean log, empty task list", sc([], n=2), [])

# \r progress lines
st = fresh()
cr = os.path.join(ROOT, "stryker.log")
wr(cr, "".join("Mutation testing %d%% (elapsed: <1m)\r" % i for i in range(1, 60)) +
   "Mutation testing 100% (elapsed: 2m)\nSTEP=stryker RC=1\n")
fs = sc([task("cr1", log=cr, exit={"code": 0, "at": NOW - 10}, state="done")])
chk("cr rc-mask", len(by(fs, "rc-mask")), 1)
lacks("cr evidence has no CR", fs[0]["evidence"], "\r")
has("cr evidence keeps progress text", fs[0]["evidence"], "Mutation testing")
chk("cr progress alone is clean", sc([task("cr2", log=wr(os.path.join(ROOT, "p.log"), "Mutation testing 5%\rMutation testing 6%\r"),
                                          exit=None)], n=3), [])

# lost-supervisor (registry), 2 scans needed
st = fresh()
shutil.copy(os.path.join(FX, "registry.json"), os.path.join(st, "watch", "registry.json"))
first = adv.scan(NOW, [])
chk("lost-supervisor not on first scan", first, [])
tick()
second = adv.scan(NOW, [])
ls = by(second, "lost-supervisor")
chk("lost-supervisor fires on second", [f["id"] for f in ls], ["sup-dead"])
has("lost-supervisor line", ls[0]["line"], "supervisor of sup-dead died (1m40s ago)")
chk("lost-supervisor sid", ls[0]["sid"], "sess-reg")
tick()
chk("lost-supervisor deduped", adv.scan(NOW, []), [])

# dead-session
st = fresh()
sd = os.path.join(ROOT, "sess%d" % _cnt[0])
wr(os.path.join(sd, "%d.json" % os.getpid()), json.dumps({"pid": os.getpid(), "sessionId": "live-sid"}))
os.environ["TF_WATCH_SESSIONS_DIR"] = sd
os.environ["TF_WATCH_PROJECTS_DIR"] = os.path.join(ROOT, "noprojects")
fs = sc([task("d1", sid="dead-sid"), task("d2", sid="live-sid")])
ds = by(fs, "dead-session")
chk("dead-session only dead sid", [f["id"] for f in ds], ["d1"])
chk("dead-session action", ds[0]["action"], "handoff")
has("dead-session line", ds[0]["line"], "session dead-sid is gone but d1 still runs")
st = fresh()
sd2 = os.path.join(ROOT, "sess-b")
os.makedirs(sd2, exist_ok=True)
os.environ["TF_WATCH_SESSIONS_DIR"] = sd2
pj = os.path.join(ROOT, "proj"); wr(os.path.join(pj, "slug", "gone2.jsonl"), "{}\n")
os.utime(os.path.join(pj, "slug", "gone2.jsonl"), (NOW - 30, NOW - 30))
os.environ["TF_WATCH_PROJECTS_DIR"] = pj
st = fresh()
os.environ["TF_WATCH_SESSIONS_DIR"] = sd2
os.environ["TF_WATCH_PROJECTS_DIR"] = pj
chk("dead-session transcript fresh: quiet", by(sc([task("d4", sid="gone2")]), "dead-session"), [])

# wrong-file + sleep-poll
st = fresh()
real = os.path.join(st, "watch", "logs", "w1.log")
wr(real, "STEP=build RC=0\n")
os.utime(real, (NOW - 20, NOW - 20))
scratch = wr(os.path.join(ROOT, "scratch-%d" % _cnt[0], "out.txt"), "")
inbox(st, "S1", [{"tool": "Bash", "cmd": "sleep 180; grep STEP= %s" % scratch, "run_in_background": False}])
fs = sc([task("w1", log=real)])
wf = by(fs, "wrong-file")
chk("wrong-file fires", len(wf), 1)
has("wrong-file line", wf[0]["line"], "you are polling %s (empty); the real log is %s" % (scratch, real))
chk("wrong-file suppresses sleep-poll for same cmd", by(fs, "sleep-poll"), [])
st = fresh()
inbox(st, "S1", [{"tool": "Bash", "cmd": "sleep 200; ls", "run_in_background": False},
                 {"tool": "Bash", "cmd": "sleep 30; ls", "run_in_background": False}])
fs = sc([])
sp = by(fs, "sleep-poll")
chk("sleep-poll only >=150", len(sp), 1)
has("sleep-poll line", sp[0]["line"], "tf-watch wait <id> --max 300")
chk("sleep-poll severity", sp[0]["severity"], 1)
st = fresh()
inbox(st, "S1", [{"tool": "Bash", "cmd": "ls /x", "run_in_background": False}] * 3)
chk("sleep-poll on 3 duplicate calls", len(by(sc([]), "sleep-poll")), 1)
st = fresh()
inbox(st, "S1", [{"tool": "Bash", "cmd": "ls /x", "run_in_background": False}] * 2)
chk("two identical calls are fine", sc([]), [])

# monitor-churn
st = fresh()
logf = os.path.join(ROOT, "svc-%d.log" % _cnt[0])
inbox(st, "S1", [{"tool": "Monitor", "cmd": "tail -n 0 -F %s | grep --line-buffered STEP=" % logf,
                  "run_in_background": True}] * 10)
fs = sc([])
mc = by(fs, "monitor-churn")
chk("monitor-churn once", len(mc), 1)
chk("monitor-churn action", mc[0]["action"], "stop_tail")
chk("monitor-churn target", mc[0]["target"], logf)
has("monitor-churn line", mc[0]["line"], "re-armed 10 times")
st = fresh()
inbox(st, "S1", [{"tool": "Monitor", "cmd": "tail -n 0 -F %s | grep x" % logf, "run_in_background": True}] * 2)
chk("two arms are fine", sc([]), [])

# escaped-fixture
st = fresh()
fs = sc([task("e1", state="done", exit={"code": 0, "at": NOW - 5},
              leaked=[{"pid": 7001, "cmd": "node fixture-server.js"}, {"pid": 7002, "cmd": "node fixture-server.js"}])])
ef = by(fs, "escaped-fixture")
chk("escaped-fixture", len(ef), 1)
chk("escaped-fixture action", ef[0]["action"], "reap")
has("escaped-fixture line", ef[0]["line"], "job e1 leaked 2 process(es)")

# leader-only-stop
st = fresh()
pt = os.path.join(ROOT, "proc%d.json" % _cnt[0]); pg = os.path.join(ROOT, "pg%d.json" % _cnt[0])
wr(pt, json.dumps({"5001": {"alive": False}, "5002": {"alive": True}}))
wr(pg, json.dumps({"5000": [5002]}))
os.environ["TF_WATCH_PROC"] = pt; os.environ["TF_WATCH_PGROUPS"] = pg
fs = sc([task("l1", pid=5001, pgid=5000)])
lo = by(fs, "leader-only-stop")
chk("leader-only-stop", len(lo), 1)
has("leader-only-stop line", lo[0]["line"], "kill by group: `tf-watch stop l1`")
st = fresh()
os.environ["TF_WATCH_PROC"] = pt; os.environ["TF_WATCH_PGROUPS"] = pg
wr(pt, json.dumps({"5001": {"alive": False}, "5002": {"alive": False}}))
chk("leader dead and group empty: quiet", by(sc([task("l2", pid=5001, pgid=5000)]), "leader-only-stop"), [])

# silent-output
st = fresh()
empty = wr(os.path.join(ROOT, "empty%d.output" % _cnt[0]), "")
realf = wr(os.path.join(ROOT, "real%d.log" % _cnt[0]), "STEP=a RC=0\n")
fs = sc([task("so1", log=empty, argv=["bash", "job.sh", ">", realf, "2>&1"], cmd="bash job.sh > %s 2>&1" % realf)])
so = by(fs, "silent-output")
chk("silent-output", len(so), 1)
chk("silent-output action", so[0]["action"], "follow")
chk("silent-output target", so[0]["target"], realf)
has("silent-output line", so[0]["line"], "output goes to %s" % realf)

# stillborn-agent
st = fresh()
ag = os.path.join(ROOT, "agent%d" % _cnt[0]); os.makedirs(ag)
jl = shutil.copy(os.path.join(FX, "agent", "stillborn.jsonl"), os.path.join(ag, "aa11.jsonl"))
shutil.copy(os.path.join(FX, "agent", "stillborn.meta.json"), os.path.join(ag, "aa11.meta.json"))
lnk = os.path.join(ag, "aa11.output"); os.symlink(jl, lnk)
at = task("a0123456789abcdef", source="harness", kind="agent", log=lnk, startedAt=NOW - 400, lastOutput=NOW - 300)
fs = sc([at])
sb = by(fs, "stillborn-agent")
chk("stillborn-agent", len(sb), 1)
has("stillborn-agent line", sb[0]["line"], "never started working (1 record(s)")
st = fresh()
wr(os.path.join(ag, "aa11.meta.json"), json.dumps({"finished": True}))
chk("finished agent: quiet", by(sc([at]), "stillborn-agent"), [])
st = fresh()
wr(os.path.join(ag, "aa11.meta.json"), json.dumps({}))
wr(jl, '{"type":"assistant"}\n{"type":"user"}\n{"type":"assistant"}\n{"type":"assistant"}\n')
chk("busy agent: quiet", by(sc([at]), "stillborn-agent"), [])

# exit-marker-missing
st = fresh()
ho = wr(os.path.join(ROOT, "hb%d.output" % _cnt[0]), "starting\nrunning step 3\n")
op = os.path.join(ROOT, "open%d.json" % _cnt[0]); wr(op, "[]")
os.environ["TF_WATCH_OPENFILES"] = op
ht = task("b0123abcd", source="harness", kind="bash", log=ho, lastOutput=NOW - 600)
fs = sc([ht])
em = by(fs, "exit-marker-missing")
chk("exit-marker-missing", len(em), 1)
has("exit-marker-missing line", em[0]["line"], "task b0123abcd ended but the harness lost its notice; last line: running step 3")
st = fresh()
wr(op, json.dumps([ho])); os.environ["TF_WATCH_OPENFILES"] = op
chk("held open: quiet", by(sc([ht]), "exit-marker-missing"), [])
st = fresh()
wr(op, "[]"); os.environ["TF_WATCH_OPENFILES"] = op
chk("with exit marker: quiet", by(sc([dict(ht, exit={"code": 0, "at": NOW - 600})]), "exit-marker-missing"), [])

# ---- Review Focus 1: rotation and truncation
st = fresh()
rot = os.path.join(ROOT, "rot%d.log" % _cnt[0])
wr(rot, "not ok 1 - first failure\n  location: 'a.test.js:1:1'\n")
rt = task("r1", log=rot, exit={"code": 1, "at": NOW})
f1 = adv.scan(NOW, [rt]); tick()
chk("rotation: first read", [f["line"][:30] for f in f1 if f["pattern"] == "test-fail"] != [], True)
chk("rotation: no repeat when unchanged", adv.scan(NOW, [rt]), [])
tick()
os.rename(rot, rot + ".1")
wr(rot, "not ok 2 - second failure\n")
f2 = adv.scan(NOW, [rt])
chk("rotation: new file read from 0", len(f2), 1)
has("rotation: new failure reported", f2[0]["line"], "second failure")
tick()
wr(rot, "not ok 3 - third\n" + "x" * 5 + "\n")  # truncate in place (same inode), still longer than nothing
os.truncate(rot, 12)
f3 = adv.scan(NOW, [rt])
chk("truncation: no crash", isinstance(f3, list), True)
tick()
wr(rot, "")
chk("emptied file: no crash", adv.scan(NOW, [rt]), [])
tick()
wr(rot, "not ok 4 - fourth failure\n")
f4 = adv.scan(NOW, [rt])
has("truncate then regrow: re-read from 0", " ".join(f["line"] for f in f4), "fourth failure")
chk("missing file: no crash", adv.scan(NOW, [task("r2", log=os.path.join(ROOT, "nope.log"))]), [])
chk("directory as log: no crash", adv.scan(NOW, [task("r3", log=ROOT)]), [])

# ---- Review Focus 4: 50 MB line and binary, bounded
st = fresh()
big = os.path.join(ROOT, "big.log")
with open(big, "wb") as f:
    chunk = b"A" * (1 << 20)
    for _ in range(50):
        f.write(chunk)
t0 = time.time()
bf = sc([task("big1", log=big)], n=3)
dt = time.time() - t0
chk("50 MB no-newline line is bounded (<5 s)", dt < 5, True)
chk("50 MB line: no finding", bf, [])
bn = os.path.join(ROOT, "bin.log")
with open(bn, "wb") as f:
    f.write(os.urandom(300000) + b"\nSTEP=bin RC=3\n")
t0 = time.time()
bf = sc([task("bin1", log=bn, exit={"code": 0, "at": NOW})], n=2)
chk("binary log bounded (<5 s)", time.time() - t0 < 5, True)
chk("binary log: STEP line at the end is still found", len(by(bf, "rc-mask")), 1)

# ---- Review Focus 5: clock jump
st = fresh()
shutil.copy(os.path.join(FX, "registry.json"), os.path.join(st, "watch", "registry.json"))
reg = json.load(open(os.path.join(st, "watch", "registry.json")))
for i in range(20):
    reg["tasks"]["many%d" % i] = {"task": "n", "pid": 1, "start": 1, "heartbeat": 1799999999000, "exit": None, "sid": "sx%d" % i}
wr(os.path.join(st, "watch", "registry.json"), json.dumps(reg))
adv.scan(NOW, [])
tick(20)
adv.scan(NOW, [])  # everything fresh enough: only sup-dead is stale so far (already fired)
tick(20)
jump = NOW + 36000  # machine slept 10 h
tick(1)             # but monotonic time barely moved
chk("wake: no mass-fire (wall clock jumped, monotonic did not)", adv.scan(jump, []), [])
tick(1)
chk("wake: still quiet 1 s later", adv.scan(jump, []), [])
tick(20)
woke = by(adv.scan(jump, []), "lost-supervisor")
chk("after 2 spaced scans a real stale heartbeat reports (20 many + sup-live, sup-dead already told)", len(woke), 21)

# ---- dedupe until state changes
st = fresh()
dl = os.path.join(ROOT, "dd%d.log" % _cnt[0])
wr(dl, "STEP=a RC=1\n")
dt_ = task("dd1", log=dl, exit={"code": 0, "at": NOW})
chk("dedupe first", len(sc([dt_], n=1)), 1)
chk("dedupe same state", sc([dt_], n=3), [])
wr(dl, "STEP=b RC=2\n", "a")
nf = sc([dt_], n=1)
chk("new state re-reports", len(nf), 1)
has("new state content", nf[0]["line"], "step b failed (RC=2)")
st = fresh()
chk("state key re-arms after clear",
    [len(sc([task("ee", state="done", exit={"code": 0, "at": NOW}, leaked=[{"pid": 1, "cmd": "x"}])], n=1)),
     len(sc([task("ee", state="done", exit={"code": 0, "at": NOW}, leaked=[{"pid": 1, "cmd": "x"}])], n=1)),
     len(sc([task("ee", state="done", exit={"code": 0, "at": NOW})], n=1)),
     len(sc([task("ee", state="done", exit={"code": 0, "at": NOW}, leaked=[{"pid": 1, "cmd": "x"}])], n=1))],
    [1, 0, 0, 1])

# ---- rate cap on a one-hour replay (<= 6 per session-hour), clean replay is silent
st = fresh()
tasks = []
for i in range(10):
    p = wr(os.path.join(ROOT, "rp%d_%d.log" % (_cnt[0], i)), "STEP=s%d RC=1\n" % i)
    tasks.append(task("rp%d" % i, log=p, exit={"code": 0, "at": NOW}, state="done"))
total = []
for k in range(240):
    total += adv.scan(NOW + k * 15, tasks)
    tick(15)
chk("replay: at most 6 findings in the session hour", len(total), 6)
st = fresh()
quiet = []
ctasks = [task("q%d" % i, log=lg("clean.log"), exit={"code": 0, "at": NOW}, state="done") for i in range(5)]
for k in range(240):
    quiet += adv.scan(NOW + k * 15, ctasks)
    tick(15)
chk("clean replay: zero findings", quiet, [])

# ---- masking
st = fresh()
fs = sc([task("sec1", log=lg("secret.log"), exit={"code": 0, "at": NOW}, state="done")])
chk("secret fixture fires", len(by(fs, "rc-mask")), 1)
blob = json.dumps(fs)
for s in ("abcd1234secretvalue0001", "zzTopSecretBearer99", "hunter2pw"):
    lacks("masked %s" % s, blob, s)
chk("mask() keeps normal text", adv.mask("plain text 42%"), "plain text 42%")

# ---- state files: modes, stats, learned patterns
st = fresh()
sc([task("st1", log=lg("job-rcmask.log"), exit={"code": 0, "at": NOW})])
for nm in ("offsets.json", "advise-state.json", "pattern-stats.json"):
    p = os.path.join(st, "watch", nm)
    chk("%s exists mode 0600" % nm, (os.path.exists(p), oct(os.stat(p).st_mode & 0o777)), (True, "0o600"))
chk("stats count hits", json.load(open(os.path.join(st, "watch", "pattern-stats.json")))["rc-mask"]["hits"], 1)
st = fresh()
wr(os.path.join(st, "watch", "patterns", "learned.json"),
   json.dumps([{"id": "learned-oom", "kind": "log", "match": "Out of memory: (?P<proc>\\S+)", "advice": "{task}: OOM killed {proc}",
                "severity": 2, "mode": "active", "action": "reap"},
               {"id": "monitor-churn", "mode": "off"}]))
oo = wr(os.path.join(ROOT, "oom.log"), "boot\nOut of memory: java\n")
inbox(st, "S1", [{"tool": "Monitor", "cmd": "tail -F %s | grep x" % logf, "run_in_background": True}] * 5)
fs = sc([task("oo1", log=oo)])
lp = by(fs, "learned-oom")
chk("learned pattern fires", len(lp), 1)
chk("learned pattern never acts", lp[0]["action"], None)
has("learned advice", lp[0]["line"], "oo1: OOM killed java")
chk("mode off disables shipped pattern", by(fs, "monitor-churn"), [])
st = fresh()
wr(os.path.join(st, "watch", "patterns", "t.json"), json.dumps([{"id": "rc-mask", "mode": "trial"}]))
fs = sc([task("tr1", log=lg("job-rcmask.log"), exit={"code": 0, "at": NOW})])
has("trial mode marks advice", by(fs, "rc-mask")[0]["line"], "(trial) job tr1")

# ---- ACTIONS table
chk("ACTIONS", adv.ACTIONS, {"rc-mask": None, "test-fail": None, "lost-supervisor": None, "dead-session": "handoff",
                             "wrong-file": None, "sleep-poll": None, "monitor-churn": "stop_tail",
                             "escaped-fixture": "reap", "leader-only-stop": None, "silent-output": "follow",
                             "stillborn-agent": None, "exit-marker-missing": None})
chk("12 shipped patterns", sorted(adv.load_patterns()), sorted(adv.ACTIONS))

# ---- CLI
st = fresh()
td = os.path.join(st, "watch", "tasks")
os.makedirs(td)
wr(os.path.join(td, "cli1.json"), json.dumps(task("cli1", sid="SA", log=lg("job-rcmask.log"), exit={"code": 0, "at": NOW}, state="done")))
env = dict(os.environ)
def cli(*a):
    r = subprocess.run([sys.executable, "-I", ADV] + list(a), capture_output=True, text=True, env=env, timeout=60)
    return r.returncode, r.stdout, r.stderr
rc_, out, err = cli("advise", "--json")
chk("cli json rc", rc_, 0)
js = json.loads(out)
chk("cli json one finding", [f["pattern"] for f in js], ["rc-mask"])
rc_, out, err = cli("advise")
chk("cli text rc", rc_, 0)
has("cli text", out, "cli1 rc-mask: job cli1 exited 0 but step npm-test failed")
rc_, out, err = cli("advise", "--sid", "SB", "--json")
chk("cli other sid: nothing", (rc_, json.loads(out)), (3, []))
rc_, out, err = cli("advise", "--sid", "SA")
chk("cli own sid", rc_, 0)
rc_, out, err = cli("bogus")
chk("cli usage rc", rc_, 6)
st = fresh(); env = dict(os.environ)
rc_, out, err = cli("advise")
chk("cli nothing rc", rc_, 3)
print("PASS %d" % _n[0])
PYEOF
A2_OUT="$(python3 -I "$A2/body.py" "$ADV" "$FX" "$A2" 2>&1)" || { echo "FAIL: advise tests crashed:"; echo "$A2_OUT" | tail -25; exit 1; }
case "$A2_OUT" in *FAIL*) echo "$A2_OUT" | tail -25; exit 1;; esac
for _i in $(seq 1 "${A2_OUT##PASS }"); do ok; done
rm -rf "$A2"
[ -n "${A2_STANDALONE-}" ] && echo "v19-watch-advise: all passed ($n checks)"
true
