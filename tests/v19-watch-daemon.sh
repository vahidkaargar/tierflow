# TierFlow 1.9 A2 checks: tf-watch daemon (loop, notices, safe stops, wait, check, reap, tuning duty).
# Runs standalone (bash tests/v19-watch-daemon.sh) or sourced by tests/run.sh. No network. Fake clock and fake proc table
# for the rules; REAL child processes (own session) for every signal test; reaping is scoped to a test session id.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  W2_STANDALONE=1
fi
W2="$(mktemp -d)"
W2_OLD_STATE="${TF_STATE-}"; W2_OLD_TEST="${TF_TEST-}"
export TF_TEST=1
export TF_STATE="$W2/state"; mkdir -p "$TF_STATE"
export W2
TW="$D/plugins/tierflow/bin/tf-watch"; export TW
WT(){ python3 -I "$TW" "$@" 2>&1; }
WDIR="$TF_STATE/watch"
# test-only seams: module dir (stub advise + real triage/budget), harness root, sessions dir, alert + tuning recorders
mkdir -p "$W2/bin" "$W2/hroot" "$W2/sess-empty" "$W2/emptybin"
for f in tf-watch-triage tf-budget tf-doctor tf-metrics tf-tune; do ln -s "$D/plugins/tierflow/bin/$f" "$W2/bin/$f"; done
cat > "$W2/bin/tf-watch-advise" <<'STUBEOF'
import os, sys
ACTIONS = {"p-hi": None, "p-lo": None}
def scan(now_, tasks):
    if os.environ.get("TF_STUB_RAISE"):
        raise RuntimeError("stub boom")
    out = []
    for t in tasks:
        if t["id"] == "f1":
            out.append({"id": "f1", "sid": t.get("sid"), "pattern": "p-lo", "severity": 1, "line": "low advice",
                        "evidence": "e", "action": None})
            out.append({"id": "f1", "sid": t.get("sid"), "pattern": "p-hi", "severity": 3, "line": "high advice",
                        "evidence": "e", "action": None})
    return out
if __name__ == "__main__":
    print("stub-advise", sys.argv[1:])
STUBEOF
export TF_WATCH_BIN_DIR="$W2/bin" TF_WATCH_HARNESS_ROOT="$W2/hroot" TF_WATCH_SESSIONS_DIR="$W2/sess-empty"
export TF_WATCH_ALERT_RUN="$W2/alerts.log" TF_WATCH_ALERT_OS=linux TF_WATCH_TUNE_RUN="$W2/tune.log"
: > "$W2/alerts.log"
unset TF_WATCH_NOW TF_WATCH_PROC TF_WATCH_MONO TF_WATCH_REAP_SCOPE TF_WATCH_LOOP_SEC

cat > "$W2/pre.py" <<'PYEOF'
import importlib.machinery, importlib.util, json, os, subprocess, sys, time
TW = os.environ["TW"]; W2 = os.environ["W2"]
_l = importlib.machinery.SourceFileLoader("tfw", TW)
_s = importlib.util.spec_from_loader("tfw", _l)
w = importlib.util.module_from_spec(_s); _l.exec_module(w)
_n = [0]
def chk(name, got, want):
    _n[0] += 1
    if got != want:
        print("FAIL: %s: got [%r] want [%r]" % (name, got, want))
def fin():
    print("PASS %d" % _n[0])
def setnow(x): os.environ["TF_WATCH_NOW"] = str(x)
def setmono(x): os.environ["TF_WATCH_MONO"] = str(x)
def mk(tid, **kw):
    t = w.make_task(id=tid, **kw); w.save_task(t); return t
def ld(tid): return w.load_task(tid)
def rows(path):
    try:
        with open(path) as f:
            return [json.loads(x) for x in f if x.strip()]
    except OSError:
        return []
def notices(): return rows(w.NOTICES)
def alerts():
    try:
        with open(os.environ["TF_WATCH_ALERT_RUN"]) as f:
            return [json.loads(x)[1] for x in f if x.strip() and json.loads(x)[0] == "stderr"]
    except OSError:
        return []
def alive(pid):
    if not os.path.isdir("/proc/self"):  # macOS: no /proc, ask ps for the state letter
        r = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)], capture_output=True, text=True)
        st = r.stdout.strip()
        return bool(st) and st[0] not in "ZX"
    try:
        with open("/proc/%d/stat" % pid) as f:
            s = f.read()
    except OSError:
        return False
    return s[s.rindex(")") + 2] not in "ZX"
def waitgone(pid, t=5.0):
    end = time.time() + t
    while time.time() < end:
        if not alive(pid):
            return True
        time.sleep(0.05)
    return not alive(pid)
def runt(times, monos=None):
    setnow(times[0])
    if monos:
        setmono(monos[0])
    def after(i):
        if i + 1 < len(times):
            setnow(times[i + 1])
            if monos:
                setmono(monos[i + 1])
    w.daemon_loop(max_loops=len(times), after_loop=after)
def spawn_orphan(sid, cmd="sleep 300"):
    env = dict(os.environ, CLAUDECODE="1", CLAUDE_CODE_SESSION_ID=sid)
    p = subprocess.Popen(["sh", "-c", cmd + " >/dev/null 2>&1 & echo $!"], env=env, stdout=subprocess.PIPE, text=True,
                         start_new_session=True)
    pid = int(p.stdout.readline()); p.wait()
    return pid
def bg(argv, env=None):
    # long-lived test child: no inherited pipes (a held stdout would block the $(...) that runs this script)
    return subprocess.Popen(argv, env=env, start_new_session=True, stdin=subprocess.DEVNULL,
                            stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
def fresh_state(name):
    d = os.path.join(W2, name)
    os.makedirs(d, exist_ok=True)
    return d
PYEOF
PYT(){ # PYT <body-file>: runs pre + body, adds the check count
  local out; out="$(cat "$W2/pre.py" "$1" | python3 -I - 2>&1)" || { echo "FAIL: python test crashed: $out"; exit 1; }
  case "$out" in *FAIL*) echo "$out"; exit 1;; esac
  case "$out" in *"PASS "*) n=$((n + ${out##*PASS }));; *) echo "FAIL: no PASS line: $out"; exit 1;; esac
}
newstate(){ export TF_STATE="$W2/$1"; rm -rf "$TF_STATE"; mkdir -p "$TF_STATE"; WDIR="$TF_STATE/watch"; : > "$W2/alerts.log"; }

[ -f "$TW" ] || { echo "FAIL: tf-watch missing"; exit 1; }; ok

# ---- 1. real daemon process: single instance, heartbeat, sd_notify, SIGTERM
newstate s1
cat > "$W2/t1.py" <<'PYEOF'
import socket
sp = os.path.join(W2, "notify.sock")
if os.path.exists(sp): os.unlink(sp)
s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM); s.bind(sp); s.settimeout(10)
env = dict(os.environ, NOTIFY_SOCKET=sp, TF_WATCH_LOOP_SEC="1")
p = subprocess.Popen([sys.executable, "-I", TW, "daemon"], env=env, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)
msgs = set()
try:
    while not ({"READY=1", "WATCHDOG=1"} <= msgs):
        msgs.add(s.recv(256).decode())
except socket.timeout:
    pass
chk("sd_notify READY", "READY=1" in msgs, True)
chk("sd_notify WATCHDOG", "WATCHDOG=1" in msgs, True)
hb = os.path.join(w.WATCH, "heartbeat")
h1 = json.load(open(hb))
chk("heartbeat pid", h1["pid"], p.pid)
chk("heartbeat fields", sorted(h1) == sorted(["ts", "pid", "ver", "interval", "tasks", "loopMs", "fails", "failStreak", "taskFails", "modules"]), True)
chk("heartbeat mode 0600", oct(os.stat(hb).st_mode & 0o777), "0o600")
time.sleep(2.5)
h2 = json.load(open(hb))
chk("heartbeat advances each loop", h2["ts"] > h1["ts"], True)
chk("daemon.lock held", w.acquire_daemon_lock() is None, True)
r = subprocess.run([sys.executable, "-I", TW, "daemon"], env=dict(os.environ), capture_output=True, text=True, timeout=20)
chk("second daemon rc 6", r.returncode, 6)
chk("second daemon says running", "already running" in r.stderr, True)
p.terminate()
try:
    rc = p.wait(timeout=8)
except subprocess.TimeoutExpired:
    p.kill(); rc = "hung"
chk("SIGTERM stops daemon rc 0", rc, 0)
fd = w.acquire_daemon_lock()
chk("lock free after exit", fd is not None, True)
fin()
PYEOF
PYT "$W2/t1.py"

# ---- 2. transitions -> exactly one notice each (fake table, fake clock), heartbeat per loop, interval rules
newstate s2
cat > "$W2/t2.py" <<'PYEOF'
T0 = 1000000
os.environ["TF_LOAD"] = "0"; os.environ["TF_CORES"] = "4"; os.environ["TF_AVAIL_MB"] = "100000"
tbl = os.path.join(W2, "proc-t2.json")
json.dump({"501": {"alive": True, "start": "10", "cpu": 1.0}, "502": {"alive": True, "start": "20", "cpu": 1.0}},
          open(tbl, "w"))
os.environ["TF_WATCH_PROC"] = tbl
ex0 = {"code": 0, "signal": None, "timedOut": False, "at": T0 + 1}
ex3 = {"code": 3, "signal": None, "timedOut": False, "at": T0 + 1}
mk("done1", source="run", sid="sA", cmd0="x", startedAt=T0, lastOutput=T0, exit=ex0)
mk("fail1", source="run", sid="sA", cmd0="x", startedAt=T0, lastOutput=T0, exit=ex3)
mk("lost1", source="run", sid="sA", cmd0="x", pid=503, pgid=503, pidStart="30", startedAt=T0, lastOutput=T0 + 650)
mk("silent1", source="run", sid="sA", cmd0="x", pid=501, pgid=501, pidStart="10", expectSilence=600,
   startedAt=T0, lastOutput=T0)
mk("ok1", source="run", sid="sA", cmd0="x", pid=502, pgid=502, pidStart="20", expectSilence=600,
   startedAt=T0, lastOutput=T0 + 650)
runt([T0 + 700], None)
ns = notices()
ids = sorted(x["id"] for x in ns)
chk("loop1 notices: only the R1 exits", ids, ["done1", "fail1"])
chk("done notice state/rc", [(x["state"], x["rc"]) for x in ns if x["id"] == "done1"], [("done", 0)])
chk("failed notice state/rc", [(x["state"], x["rc"]) for x in ns if x["id"] == "fail1"], [("failed", 3)])
chk("loop1: stuck candidate held, no notice", ld("silent1")["state"], "running")
hb = json.load(open(os.path.join(w.WATCH, "heartbeat")))
chk("busy interval 15", hb["interval"], 15)
chk("heartbeat tasks count", hb["tasks"] >= 3, True)
runt([T0 + 720, T0 + 740, T0 + 760])
ns = notices()
cnt = {}
for x in ns:
    cnt[x["id"]] = cnt.get(x["id"], 0) + 1
chk("exactly one notice per transition", cnt, {"done1": 1, "fail1": 1, "lost1": 1, "silent1": 1})
chk("stuck notice", [x["state"] for x in ns if x["id"] == "silent1"], ["stuck"])
chk("lost notice", [x["state"] for x in ns if x["id"] == "lost1"], ["lost"])
chk("silent1 stored stuck", ld("silent1")["state"], "stuck")
chk("ok1 untouched", ld("ok1")["state"], "running")
al = alerts()
chk("stuck alert once", len([x for x in al if "event=stuck id=silent1" in x]), 1)
chk("lost alert once", len([x for x in al if "event=lost id=lost1" in x]), 1)
chk("no alert for done", len([x for x in al if "done1" in x or "fail1" in x]), 0)
# idle interval 60, doubled when tf-budget says WAIT
for tid in ("silent1", "ok1", "lost1"):
    os.unlink(w.task_path(tid))
runt([T0 + 800])
chk("idle interval 60", json.load(open(os.path.join(w.WATCH, "heartbeat")))["interval"], 60)
os.environ["TF_LOAD"] = "999"
runt([T0 + 900])
chk("idle interval x2 on WAIT", json.load(open(os.path.join(w.WATCH, "heartbeat")))["interval"], 120)
fin()
PYEOF
PYT "$W2/t2.py"

# ---- 3. safe kill: SIGTERM, SIGKILL after 10 s on a child that ignores TERM; restart mid-kill resumes; one notice each
newstate s3
cat > "$W2/t3a.py" <<'PYEOF'
T0 = 2000000
p = bg(["sh", "-c", 'trap "" TERM; while :; do sleep 1; done'])
time.sleep(0.3)
st = w.read_start(p.pid)
mk("k1", source="run", sid="sK", cmd0="sh", pid=p.pid, pgid=p.pid, pidStart=st, safeKill=True, expectSilence=1,
   startedAt=T0, lastOutput=T0)
open(os.path.join(W2, "k1.pid"), "w").write(str(p.pid))
runt([T0 + 5, T0 + 25, T0 + 30])
t = ld("k1")
chk("kill_pending after TERM", t["state"], "kill_pending")
chk("killed record rule", (t["killed"] or {}).get("rule"), "R5")
chk("killed record sig", (t["killed"] or {}).get("sig"), "TERM")
chk("child survives TERM", alive(p.pid), True)
chk("no SIGKILL inside the grace", alive(p.pid), True)
ns = [x for x in notices() if x["id"] == "k1"]
chk("one stuck notice so far", [x["state"] for x in ns], ["stuck"])
acts = rows(os.path.join(w.WATCH, "actions.jsonl"))
chk("action row TERM", [(a["rule"], a["pids"], a["result"]) for a in acts], [("R5", [p.pid], "term")])
chk("action row keys", sorted(acts[0]), ["evidence", "pids", "result", "rule", "ts"])
fin()
PYEOF
PYT "$W2/t3a.py"
cat > "$W2/t3b.py" <<'PYEOF'
T0 = 2000000
pid = int(open(os.path.join(W2, "k1.pid")).read())
# a NEW process = the restarted daemon: state kill_pending is on disk
chk("restart sees kill_pending", ld("k1")["state"], "kill_pending")
runt([T0 + 34])
chk("9 s: still alive", alive(pid), True)
runt([T0 + 36, T0 + 40])
chk("SIGKILL after the grace", waitgone(pid), True)
t = ld("k1")
chk("final state killed", t["state"], "killed")
ns = [(x["state"]) for x in notices() if x["id"] == "k1"]
chk("exactly one stuck and one killed notice", ns, ["stuck", "killed"])
acts = rows(os.path.join(w.WATCH, "actions.jsonl"))
chk("action rows term then kill", [a["result"] for a in acts], ["term", "kill"])
runt([T0 + 100, T0 + 120])
chk("no further notices", len([x for x in notices() if x["id"] == "k1"]), 2)
al = alerts()
chk("killed alert once", len([x for x in al if "event=killed id=k1" in x]), 1)
fin()
PYEOF
PYT "$W2/t3b.py"

# ---- 4. never signals: unregistered pid, pidStart mismatch, own pgid, pgid 1, safeKill off, harness, live-parented
newstate s4
cat > "$W2/t4.py" <<'PYEOF'
T0 = 3000000
def sl(env=None):
    p = bg(["sleep", "300"], env=env); time.sleep(0.2); return p
ps = []
def keep(p): ps.append(p); return p
a = keep(sl()); chk("unregistered pid refused", w.do_stop(a.pid, "orphan"), False); chk("a alive", alive(a.pid), True)
b = keep(sl())
tb = w.make_task(id="n1", source="run", pid=b.pid, pgid=b.pid, pidStart="999999999", safeKill=True)
chk("pidStart mismatch refused", w.do_stop(tb, "R5"), False); chk("b alive", alive(b.pid), True)
tc = w.make_task(id="n2", source="run", pid=os.getpid(), pgid=os.getpgrp(), pidStart=w.read_start(os.getpid()), safeKill=True)
chk("own pgid refused", w.do_stop(tc, "R5"), False)
td = w.make_task(id="n3", source="run", pid=1, pgid=1, pidStart=w.read_start(1), safeKill=True)
chk("pgid 1 refused", w.do_stop(td, "R5"), False)
c = keep(sl())
te = w.make_task(id="n4", source="run", pid=c.pid, pgid=c.pid, pidStart=w.read_start(c.pid), safeKill=False)
chk("safeKill off refused", w.do_stop(te, "R5"), False); chk("c alive", alive(c.pid), True)
tf = w.make_task(id="n5", source="harness", pid=c.pid, pgid=c.pid, pidStart=w.read_start(c.pid), safeKill=True)
chk("harness task refused", w.do_stop(tf, "R5"), False)
tg = w.make_task(id="n6", source="registry", pid=c.pid, pgid=c.pid, pidStart=w.read_start(c.pid), safeKill=True)
chk("registry task refused", w.do_stop(tg, "R5"), False); chk("c still alive", alive(c.pid), True)
# live-session-parented: env says session S-live-x which is alive; parent is this process (not init)
sd = os.path.join(W2, "sess-live"); os.makedirs(sd, exist_ok=True)
json.dump({"pid": os.getpid(), "sessionId": "S-live-x"}, open(os.path.join(sd, "%d.json" % os.getpid()), "w"))
os.environ["TF_WATCH_SESSIONS_DIR"] = sd
os.environ["TF_WATCH_REAP_SCOPE"] = "S-live-x"
setnow(time.time() + 10000)
d = keep(sl(dict(os.environ, CLAUDECODE="1", CLAUDE_CODE_SESSION_ID="S-live-x")))
chk("live-session-parented refused", w.do_stop(d.pid, "orphan", manual=True), False)
w.daemon_loop(max_loops=1)
chk("daemon loop leaves it alone", alive(d.pid), True)
chk("no action rows", rows(os.path.join(w.WATCH, "actions.jsonl")), [])
# a dead-session process is refused when the scope seam is not set (tests never reap real processes)
os.environ["TF_WATCH_SESSIONS_DIR"] = os.path.join(W2, "sess-empty")
del os.environ["TF_WATCH_REAP_SCOPE"]
pid = spawn_orphan("S-dead-noscope")
runt([time.time() + 10000 + 60 * i for i in range(6)])
chk("no scope seam: nothing reaped in test mode", alive(pid), True)
for x in ps:
    x.kill()
os.kill(pid, 9)
fin()
PYEOF
PYT "$W2/t4.py"

# ---- 5. reap: reparented process of a gone session (rule a), R11 alert once, one notice
newstate s5
cat > "$W2/t5.py" <<'PYEOF'
pid = spawn_orphan("S-dead-aaa")
os.environ["TF_WATCH_REAP_SCOPE"] = "S-dead-aaa"
base = time.time() + 10000
runt([base + 60 * i for i in range(3)])
chk("not before 3 idle scans", alive(pid), True)
runt([base + 180 + 60 * i for i in range(3)])
if sys.platform == "darwin":
    # macOS hides the environment of Apple platform binaries (sleep): "env not readable" -> never reap (fail safe)
    chk("macOS unreadable env: orphan not reaped", alive(pid), True)
    chk("macOS unreadable env: no action rows", rows(os.path.join(w.WATCH, "actions.jsonl")), [])
    os.kill(pid, 9)
    fin()
    sys.exit(0)
chk("orphan of a gone session stopped", waitgone(pid), True)
acts = rows(os.path.join(w.WATCH, "actions.jsonl"))
chk("action row rule/pids", [(a["rule"], a["pids"], a["result"]) for a in acts][:1], [("orphan", [pid], "term")])
al = alerts()
chk("orphan alert once", len([x for x in al if "event=orphan id=pid%d" % pid in x]), 1)
ns = [x for x in notices() if x["id"] == "pid%d" % pid]
chk("one reaped notice", [(x["state"], x["sid"]) for x in ns], [("reaped", "S-dead-aaa")])
runt([base + 400, base + 460])
chk("no repeat notice", len([x for x in notices() if x["id"] == "pid%d" % pid]), 1)
fin()
PYEOF
PYT "$W2/t5.py"
if [ "$(uname)" != Darwin ]; then  # macOS cannot read the env of Apple binaries: the reap CLI never lists them
newstate s5b
pid="$(python3 -I -c 'import os,subprocess,sys
e=dict(os.environ); e["CLAUDECODE"]="1"; e["CLAUDE_CODE_SESSION_ID"]=sys.argv[1]
p=subprocess.Popen(["sh","-c","sleep 300 >/dev/null 2>&1 & echo $!"],env=e,stdout=subprocess.PIPE,text=True,start_new_session=True)
print(p.stdout.readline().strip()); p.wait()' S-dead-ccc)"
far=$(( $(date +%s) + 10000 ))
rc=0; out="$(TF_WATCH_NOW=$far TF_WATCH_REAP_SCOPE=S-dead-ccc WT reap "$pid")" || rc=$?
eq "$rc" "0" "reap without --yes rc 0"
has "$out" "$pid" "reap without --yes lists the pid"
has "$out" "--yes" "reap without --yes says how to proceed"
python3 -I -c 'import os,sys; os.kill(int(sys.argv[1]),0)' "$pid" || { echo "FAIL: reap without --yes killed pid"; exit 1; }; ok
rc=0; out="$(TF_WATCH_NOW=$far TF_WATCH_REAP_SCOPE=S-dead-ccc WT reap "$pid" --yes)" || rc=$?
eq "$rc" "0" "reap --yes rc 0"
sleep 1
# zombie or gone both count as stopped; an orphan is reaped by init within a moment
st="$(cat /proc/$pid/stat 2>/dev/null | sed 's/.*) //' | cut -c1)" || st=""  # pipefail: a gone pid is fine
case "$st" in ""|Z|X) ok;; *) echo "FAIL: reap --yes left pid $pid running ($st)"; kill -9 "$pid"; exit 1;; esac
rc=0; out="$(TF_WATCH_NOW=$far TF_WATCH_REAP_SCOPE=S-dead-ccc WT reap 1 --yes)" || rc=$?
eq "$rc" "6" "reap of an unlisted pid rc 6"
has "$out" "not a listed" "reap says why it refused"
fi

# ---- 6. leftover of a tf-watch run job (tree diff) reaped after the job ended
newstate s6
WT run --id lk1 --sid sLK -- sh -c 'sleep 300 >/dev/null 2>&1 & sleep 0.3; exit 0' >/dev/null
cat > "$W2/t6.py" <<'PYEOF'
t = ld("lk1")
chk("run job finished", t["state"], "done")
chk("run wrote the leaked processes", [x["cmd"] for x in t["leaked"]], ["sleep"])
pg = t["pgid"]
def members():
    out = []
    if not os.path.isdir("/proc"):  # macOS
        for line in subprocess.run(["ps", "-A", "-o", "pid=,pgid=,stat="], capture_output=True, text=True).stdout.splitlines():
            q = line.split()
            if len(q) == 3 and q[1] == str(pg) and q[2][0] not in "ZX":
                out.append(int(q[0]))
        return out
    for nm in os.listdir("/proc"):
        if nm.isdigit():
            f = w._linux_stat(int(nm))
            if f and f[2] == str(pg) and f[0] not in "ZX":
                out.append(int(nm))
    return out
m = members()
chk("one leftover member of the job group", len(m), 1)
now_ = time.time()
runt([now_ + 5])
chk("inside the 30 s grace: alive", alive(m[0]), True)
runt([now_ + 40, now_ + 100])
chk("leftover reaped", waitgone(m[0]), True)
acts = rows(os.path.join(w.WATCH, "actions.jsonl"))
chk("action rule leftover", [(a["rule"], a["pids"]) for a in acts][:1], [("leftover", m)])
ns = [x for x in notices() if x["id"] == "pid%d" % m[0]]
chk("one reaped notice for the job sid", [(x["state"], x["sid"]) for x in ns], [("reaped", "sLK")])
fin()
PYEOF
PYT "$W2/t6.py"

# ---- 7. stuck `tail -F` of a gone session stopped; a live one with a fresh log is left alone
newstate s7
cat > "$W2/t7.py" <<'PYEOF'
pid = spawn_orphan("S-dead-tail", "tail -F %s/nolog-dead" % W2)
sd = os.path.join(W2, "sess-live7"); os.makedirs(sd, exist_ok=True)
lg = os.path.join(W2, "freshlog"); open(lg, "w").write("x\n")
live = spawn_orphan("S-live-tail", "tail -F %s" % lg)
os.environ["TF_WATCH_REAP_SCOPE"] = "S-dead-tail"
b = time.time() + 100
runt([b])
chk("first sight: not yet", alive(pid), True)
runt([b + 60, b + 120, b + 180])
if sys.platform == "darwin":  # env of Apple platform binaries (tail) is unreadable: never reap
    chk("macOS unreadable env: tail not reaped", alive(pid), True)
    os.kill(pid, 9); os.kill(live, 9)
    fin()
    sys.exit(0)
chk("stuck tail of a gone session stopped", waitgone(pid), True)
acts = rows(os.path.join(w.WATCH, "actions.jsonl"))
chk("action rule tail", [(a["rule"], a["pids"]) for a in acts][:1], [("tail", [pid])])
chk("out-of-scope tail untouched", alive(live), True)
os.kill(live, 9)
fin()
PYEOF
PYT "$W2/t7.py"

# ---- 8. action cap 50 per day
newstate s8
cat > "$W2/t8.py" <<'PYEOF'
T0 = 4000000
p = bg(["sleep", "300"]); time.sleep(0.2)
t = mk("c1", source="run", pid=p.pid, pgid=p.pid, pidStart=w.read_start(p.pid), safeKill=True)
setnow(T0)
ap = os.path.join(w.WATCH, "actions.jsonl")
with open(ap, "w") as f:
    for i in range(50):
        f.write(json.dumps({"ts": T0 - 100 + i, "rule": "orphan", "pids": [i + 2], "evidence": "e", "result": "term"}) + "\n")
chk("cap reached: refused", w.do_stop(t, "R5"), False)
chk("cap: process untouched", alive(p.pid), True)
with open(ap, "w") as f:
    for i in range(50):
        f.write(json.dumps({"ts": T0 - 3 * 86400 + i, "rule": "orphan", "pids": [i + 2], "evidence": "e", "result": "term"}) + "\n")
chk("yesterday's actions do not count", w.do_stop(t, "R5"), True)
chk("term row appended", rows(ap)[-1]["result"], "term")
w.kill_step(T0 + 20)
chk("killed after the grace", waitgone(p.pid), True)
fin()
PYEOF
PYT "$W2/t8.py"

# ---- 9. clock jump (suspend/resume): no mass firing; 2 consecutive scans needed
newstate s9
cat > "$W2/t9.py" <<'PYEOF'
T0, M0 = 5000000, 1000
json.dump({"601": {"alive": True, "start": "5", "cpu": 1.0}}, open(os.path.join(W2, "proc9.json"), "w"))
os.environ["TF_WATCH_PROC"] = os.path.join(W2, "proc9.json")
for i in range(4):
    mk("j%d" % i, source="run", sid="sJ", cmd0="x", pid=601, pgid=601, pidStart="5", expectSilence=600,
       startedAt=T0, lastOutput=T0 + 90)
mk("jd", source="run", sid="sJ", cmd0="x", pid=601, pgid=601, pidStart="5", expectSilence=0, deadline=T0 + 500,
   startedAt=T0, lastOutput=T0 + 90)
runt([T0 + 100, T0 + 115, T0 + 100000, T0 + 100015, T0 + 100030],
     [M0, M0 + 15, M0 + 30, M0 + 45, M0 + 60])
chk("wake: no stuck notices at all", notices(), [])
chk("wake: nothing marked stuck", sorted(t["state"] for t in w.list_tasks()), ["running"] * 5)
runt([T0 + 100700], [M0 + 730])
chk("first scan in the stuck condition: held", notices(), [])
runt([T0 + 100700, T0 + 100715], [M0 + 730, M0 + 745])
ids = sorted(x["id"] for x in notices())
chk("2nd scan: one notice each", ids, ["j0", "j1", "j2", "j3", "jd"])
chk("all stuck", sorted(set(x["state"] for x in notices())), ["stuck"])
fin()
PYEOF
PYT "$W2/t9.py"

# ---- 10. wait: exit codes, never kills, works with the daemon down
newstate s10
rc=0; WT run --id wd0 -- true >/dev/null || rc=$?; eq "$rc" "0" "wait prep: job ok"
rc=0; WT run --id wd1 -- sh -c 'exit 3' >/dev/null || rc=$?; eq "$rc" "3" "wait prep: job failed rc 3"
rc=0; WT wait wd0 --max 5 >/dev/null || rc=$?; eq "$rc" "0" "wait: done rc 0 -> 0"
rc=0; WT wait wd1 --max 5 >/dev/null || rc=$?; eq "$rc" "10" "wait: failed -> 10"
rc=0; WT wait nope --max 1 >/dev/null || rc=$?; eq "$rc" "6" "wait: unknown id -> 6"
rc=0; WT wait >/dev/null || rc=$?; eq "$rc" "6" "wait: no id -> 6"
WT run --id wst --deadline 1 --silence 100000 --safe-kill -- sleep 7 >/dev/null &
bg=$!
rc=6; for _i in $(seq 1 40); do sleep 0.25; rc=0; WT wait wst --max 20 >/dev/null || rc=$?; [ "$rc" != 6 ] && break; done  # retry while the job is not registered yet (slow start under load gives 6)
eq "$rc" "11" "wait: deadline passed -> 11 (stuck)"
rc=0; wait "$bg" || rc=$?; eq "$rc" "0" "wait never kills: the job ended on its own (rc 0)"
WT run --id wrun --silence 100000 -- sleep 6 >/dev/null &
bg=$!
sleep 0.5
t0=$(date +%s)
rc=0; WT wait wrun --max 2 >/dev/null || rc=$?; eq "$rc" "12" "wait: cap reached while running -> 12"
t1=$(date +%s)
[ $((t1 - t0)) -le 5 ] || { echo "FAIL: wait --max 2 took $((t1 - t0)) s"; exit 1; }; ok
rc=0; wait "$bg" || rc=$?; eq "$rc" "0" "wait cap: job unharmed"
cat > "$W2/t10.py" <<'PYEOF'
chk("wait_max default", w.wait_max(None), 120)
chk("wait_max clamp", w.wait_max("9999"), 540)
chk("wait_max value", w.wait_max("30"), 30)
try:
    w.wait_max("abc"); r = "no error"
except SystemExit as e:
    r = e.code
chk("wait_max bad value rc 6", r, 6)
fin()
PYEOF
PYT "$W2/t10.py"

# ---- 11. check: rc 0 / 3 / 4 (live daemon in the background)
newstate s11
export TF_WATCH_CHECK_UNIT=skip
cat > "$W2/hooks-good.json" <<'HEOF'
{"hooks": {"SessionStart": [], "UserPromptSubmit": [{"hooks": []}], "PostToolUse": [{"hooks": []}]}}
HEOF
cat > "$W2/hooks-bad.json" <<'HEOF'
{"hooks": {"SessionStart": []}}
HEOF
export TF_WATCH_HOOKS_JSON="$W2/hooks-good.json"
rc=0; out="$(WT check)" || rc=$?; eq "$rc" "3" "check: not installed -> 3"
has "$out" "not installed" "check says not installed"
mkdir -p "$WDIR"; : > "$WDIR/installed"
rc=0; out="$(WT check)" || rc=$?; eq "$rc" "4" "check: installed but no heartbeat -> 4"
has "$out" "heartbeat" "check names the heartbeat"
TF_WATCH_LOOP_SEC=1 python3 -I "$TW" daemon >/dev/null 2>&1 &
dpid=$!
for _i in 1 2 3 4 5 6 7 8 9 10; do [ -f "$WDIR/heartbeat" ] && break; sleep 0.5; done
rc=0; out="$(WT check)" || rc=$?; eq "$rc" "0" "check: healthy -> 0 ($out)"
export TF_WATCH_HOOKS_JSON="$W2/hooks-bad.json"
rc=0; out="$(WT check)" || rc=$?; eq "$rc" "4" "check: hooks.json lacks events -> 4"
has "$out" "UserPromptSubmit" "check names the missing hook event"
export TF_WATCH_HOOKS_JSON="$W2/hooks-good.json"
export TF_WATCH_CHECK_UNIT=inactive
rc=0; out="$(WT check)" || rc=$?; eq "$rc" "4" "check: unit inactive -> 4"
has "$out" "unit" "check names the unit"
export TF_WATCH_CHECK_UNIT=skip
if [ "$(id -u)" != "0" ]; then
  chmod 500 "$WDIR"
  rc=0; out="$(WT check)" || rc=$?; eq "$rc" "4" "check: state not writable -> 4"
  has "$out" "writable" "check names the write problem"
  chmod 700 "$WDIR"
fi
kill "$dpid"; wait "$dpid" 2>/dev/null || true
rc=0; out="$(WT check)" || rc=$?; eq "$rc" "4" "check: daemon gone (lock free) -> 4"
has "$out" "daemon.lock" "check names the lock"
python3 -I -c 'import json,sys,time; json.dump({"ts": time.time()-1000, "pid": 1, "ver": "x", "interval": 15, "tasks": 0, "loopMs": 1}, open(sys.argv[1],"w"))' "$WDIR/heartbeat"
rc=0; out="$(WT check)" || rc=$?; eq "$rc" "4" "check: stale heartbeat -> 4"
has "$out" "older" "check says the heartbeat is old"
unset TF_WATCH_CHECK_UNIT TF_WATCH_HOOKS_JSON

# ---- 12. tuning duty every 6 h; notice + findings rotation
newstate s12
: > "$W2/tune.log"
cat > "$W2/t12.py" <<'PYEOF'
T0 = 6000000
runt([T0, T0 + 3 * 3600, T0 + 6 * 3600 + 5])
tr = rows(os.environ["TF_WATCH_TUNE_RUN"])
names = [os.path.basename(r[2]) for r in tr]
chk("duty ran twice (first loop + 6 h later), 3 commands each", names,
    ["tf-doctor", "tf-metrics", "tf-tune"] * 2)
chk("duty args", tr[2][-2:], ["tick", "--quiet"])
runt([T0 + 6 * 3600 + 100])
chk("restarted daemon: not due again", len(rows(os.environ["TF_WATCH_TUNE_RUN"])), 6)
# rotation: 600 lines -> 500 and seq continues
with open(w.NOTICES, "w") as f:
    for i in range(1, 601):
        f.write(json.dumps({"seq": i, "ts": T0, "id": "r%d" % i, "sid": None, "state": "done", "rc": 0, "reason": "x"}) + "\n")
runt([T0 + 7 * 3600])
ls = rows(w.NOTICES)
chk("rotated to 500 lines", len(ls), 500)
chk("rotation keeps the newest", (ls[0]["seq"], ls[-1]["seq"]), (101, 600))
chk("seq continues after rotation", w.append_notice("zz", None, "done", 0, "x", T0), 601)
w.rotate_jsonl(w.NOTICES, w.NOTICES_LOCK, T0 + 20 * 86400)
ls = rows(w.NOTICES)
chk("7 day rule keeps the last line only", [x["seq"] for x in ls], [601])
chk("seq still continues", w.append_notice("zz2", None, "done", 0, "x", T0), 602)
fin()
PYEOF
PYT "$W2/t12.py"

# ---- 13. findings from the (stub) advise module: written deduped, alert only for severity >= 2; bad/missing module safe
newstate s13
cat > "$W2/t13.py" <<'PYEOF'
T0 = 7000000
json.dump({"701": {"alive": True, "start": "5", "cpu": 1.0}}, open(os.path.join(W2, "proc13.json"), "w"))
os.environ["TF_WATCH_PROC"] = os.path.join(W2, "proc13.json")
mk("f1", source="run", sid="sF", cmd0="x", pid=701, pgid=701, pidStart="5", expectSilence=100000, startedAt=T0,
   lastOutput=T0)
runt([T0 + 10, T0 + 25])
fp = os.path.join(w.WATCH, "findings.jsonl")
fr = rows(fp)
chk("two findings, deduped across loops", [(x["seq"], x["pattern"], x["severity"], x["line"]) for x in fr],
    [(1, "p-lo", 1, "low advice"), (2, "p-hi", 3, "high advice")])
chk("finding row keys", sorted(fr[0]), ["id", "line", "pattern", "seq", "severity", "sid", "ts"])
chk("finding row id/sid", (fr[0]["id"], fr[0]["sid"]), ("f1", "sF"))
chk("findings mode 0600", oct(os.stat(fp).st_mode & 0o777), "0o600")
al = alerts()
chk("alert for severity 3", len([x for x in al if "high advice" in x]), 1)
chk("no alert for severity 1", len([x for x in al if "low advice" in x]), 0)
t = ld("f1"); t["exit"] = {"code": 0, "signal": None, "timedOut": False, "at": T0 + 30}; w.save_task(t)
runt([T0 + 40, T0 + 55])
chk("state change re-emits once", len(rows(fp)), 4)
runt([T0 + 70])
chk("then deduped again", len(rows(fp)), 4)
os.environ["TF_STUB_RAISE"] = "1"
runt([T0 + 90])
chk("a raising advise module does not crash the loop", len(rows(fp)), 4)
del os.environ["TF_STUB_RAISE"]
os.environ["TF_WATCH_BIN_DIR"] = os.path.join(W2, "emptybin")
os.unlink(fp)
runt([T0 + 120])
chk("missing advise module: no advice, no crash", os.path.exists(fp), False)
fin()
PYEOF
PYT "$W2/t13.py"
newstate s13b
rc=0; out="$(WT advise --sid x --json)" || rc=$?
eq "$rc" "0" "advise delegates rc"
has "$out" "stub-advise ['advise', '--sid', 'x', '--json']" "advise passes its arguments to tf-watch-advise"
rc=0; out="$(TF_WATCH_BIN_DIR="$W2/emptybin" WT advise)" || rc=$?
eq "$rc" "3" "advise without the module rc 3"

# ---- 14. hand-off file for a dead session + inbox records read and deleted each loop
newstate s14
cat > "$W2/t14.py" <<'PYEOF'
T0 = 8000000
proj = os.path.join(W2, "projx"); os.makedirs(proj, exist_ok=True)
ex0 = {"code": 0, "signal": None, "timedOut": False, "at": T0 + 1}
mk("h1", source="run", sid="S-gone-h", cmd0="make", startedAt=T0, lastOutput=T0, exit=ex0, cwd=proj)
runt([T0 + 10])
hp = os.path.join(w.WATCH, "handoff", "projx.md")
chk("hand-off file written for the dead session", os.path.exists(hp), True)
txt = open(hp).read()
chk("hand-off names the task and state", ("h1" in txt, "done" in txt), (True, True))
chk("hand-off mode 0600", oct(os.stat(hp).st_mode & 0o777), "0o600")
runt([T0 + 30])
chk("hand-off line written once", open(hp).read().count("h1"), 1)
# git root wins over cwd
sub = os.path.join(W2, "gitproj", "src"); os.makedirs(sub, exist_ok=True)
os.makedirs(os.path.join(W2, "gitproj", ".git"), exist_ok=True)
chk("project = git root basename", w.project_of(sub), "gitproj")
chk("project = cwd basename without git", w.project_of(proj), "projx")
# inbox: read, label the harness task, delete
mk("b1234abcd", source="harness", sid="S-live-in", kind="bash", cmd0="bash", startedAt=T0, lastOutput=T0 + 100,
   log=os.path.join(W2, "nolog"))
ib = os.path.join(w.WATCH, "inbox"); os.makedirs(ib, exist_ok=True)
rec = os.path.join(ib, "S-live-in-%d.json" % T0)
json.dump({"sid": "S-live-in", "tool": "Bash", "cmd": "npm test", "run_in_background": True,
           "backgroundTaskId": "b1234abcd"}, open(rec, "w"))
runt([T0 + 120])
chk("fresh inbox file kept (advise reads it)", os.path.exists(rec), True)
chk("harness task labelled from the inbox", ld("b1234abcd")["cmd0"], "npm")
runt([T0 + 700])
chk("inbox file older than 10 min deleted", os.path.exists(rec), False)
fin()
PYEOF
PYT "$W2/t14.py"

# ---- 15. R8: AI triage of "unclear" running tasks annotates the stuck notice, never stops anything
newstate s15
cat > "$W2/t15.py" <<'PYEOF'
T0 = 9000000
tbl = os.path.join(W2, "proc-r8.json")
json.dump({str(p): {"alive": True, "start": str(p), "cpu": 5.0} for p in (601, 602, 603, 604, 605)}, open(tbl, "w"))
os.environ["TF_WATCH_PROC"] = tbl
fake = os.path.join(W2, "r8fake.json")
open(fake, "w").write('{"verdict":"wait","confidence":0.8,"reason":"compiling"}')
os.environ["TF_WATCH_LLM_URL"] = "http://127.0.0.1:9/never"; os.environ["TF_WATCH_KEY"] = "k"
os.environ["TF_WATCH_LLM_FAKE"] = fake
def used():
    try:
        return json.load(open(os.path.join(w.WATCH, "llm-budget.json")))["count"]
    except OSError:
        return 0
mk("u1", source="run", sid="sA", cmd0="make", pid=601, pgid=601, pidStart="601", expectSilence=600,
   startedAt=T0 - 100, lastOutput=T0, cpuT=1.0)            # silent 400, cpu moving: unclear
mk("c1", source="run", sid="sA", cmd0="make", pid=602, pgid=602, pidStart="602", expectSilence=600,
   startedAt=T0 - 100, lastOutput=T0 + 300, cpuT=1.0)      # silent 100: clear
mk("f1", source="run", sid="sA", cmd0="make", pid=603, pgid=603, pidStart="603", expectSilence=600,
   startedAt=T0 - 100, lastOutput=T0, cpuT=5.0, cpuFlat=3)  # flat cpu, past half: already high confidence
mk("d1", source="run", sid="sA", cmd0="make", pid=604, pgid=604, pidStart="604",
   startedAt=T0 - 300, lastOutput=T0 - 160, cpuT=5.0)       # no expectSilence, 560 s of 600: near the default
runt([T0 + 400])
chk("triage called for the 2 unclear tasks only", used(), 2)
tu = ld("u1").get("triage") or {}
chk("verdict stored on u1", (tu.get("verdict"), tu.get("reason")), ("wait", "compiling"))
chk("clear task not triaged", ld("c1").get("triage"), None)
chk("flat-cpu task not triaged", ld("f1").get("triage"), None)
chk("near-default task triaged", (ld("d1").get("triage") or {}).get("verdict"), "wait")
chk("no notice from triage alone", [x for x in notices() if x["id"] in ("u1", "d1")], [])
runt([T0 + 430])
chk("per-task throttle: no second call", used(), 2)
# a "stuck" verdict never stops a safeKill task
open(fake, "w").write('{"verdict":"stuck","confidence":0.9,"reason":"no progress"}')
mk("k1", source="run", sid="sA", cmd0="make", pid=605, pgid=605, pidStart="605", expectSilence=600, safeKill=True,
   startedAt=T0 - 100, lastOutput=T0 + 20, cpuT=1.0)
runt([T0 + 450])
chk("k1 got the stuck verdict", (ld("k1").get("triage") or {}).get("verdict"), "stuck")
chk("k1 still running, nothing killed", (ld("k1")["state"], ld("k1").get("killed")), ("running", None))
chk("no stop action logged", rows(w.ACTIONS_LOG), [])
os.unlink(w.task_path("k1"))
# the stuck notice carries the stored verdict as text
runt([T0 + 700, T0 + 720, T0 + 740])
ns = [x for x in notices() if x["id"] == "u1" and x["state"] == "stuck"]
chk("one stuck notice for u1", len(ns), 1)
chk("notice text annotated", ("triage" in ns[0]["reason"], "compiling" in ns[0]["reason"]), (True, True))
chk("notice still starts with the plain reason", ns[0]["reason"].startswith("silent "), True)
# triage off: nothing is called, nothing stored
del os.environ["TF_WATCH_LLM_URL"]
before = used()
mk("n1", source="run", sid="sA", cmd0="make", pid=602, pgid=602, pidStart="602", expectSilence=600,
   startedAt=T0 + 700, lastOutput=T0 + 740, cpuT=1.0)
runt([T0 + 1100])
chk("disabled: no call", used(), before)
chk("disabled: nothing stored", ld("n1").get("triage"), None)
fin()
PYEOF
PYT "$W2/t15.py"
unset TF_WATCH_LLM_URL TF_WATCH_KEY TF_WATCH_LLM_FAKE

# ---- 16. review fixes F1 F2 F3 F5 F6 F7 F8 F9 F11 (one group per finding; each guard turns a crash into a FAIL line)
newstate s16
mkdir -p "$W2/bin-broken"
for f in tf-watch-triage tf-budget tf-doctor tf-metrics tf-tune; do ln -sf "$D/plugins/tierflow/bin/$f" "$W2/bin-broken/$f"; done
printf 'def scan(:\n' > "$W2/bin-broken/tf-watch-advise"
cat > "$W2/t16.py" <<'PYEOF'
import io, contextlib, socket, stat, traceback
def guard(name, fn):
    try:
        fn()
    except BaseException as e:  # noqa: BLE001
        chk(name + " (no crash)", "crash %s: %s" % (type(e).__name__, e), "ok")
def kids(p):
    return [x for x in w.group_pids(p) if x != p]

# ---- F1: kill_step signals verified pids one by one, never killpg, never a late squatter
def f1():
    calls = []
    real_killpg = os.killpg
    os.killpg = lambda *a: calls.append(a)
    try:
        # A: leader verified by pidStart is killed; a group member that started after the TERM is spared
        L = bg(["sh", "-c", "trap '' TERM; sleep 300 & wait"]); time.sleep(0.4)
        C = kids(L.pid)[0]
        at = time.time() - 30
        mk("fa", source="run", sid="s1", cmd0="sh", pid=L.pid, pgid=L.pid, pidStart=w.read_start(L.pid), safeKill=True,
           state="kill_pending", killed={"at": at, "atReal": at, "sig": "TERM", "rule": "R5", "noticed": False})
        w.kill_step(time.time() + 5)
        chk("F1 leader killed", waitgone(L.pid), True)
        chk("F1 late member spared", alive(C), True)
        chk("F1 task closed", ld("fa")["state"], "killed")
        os.kill(C, 9)
        # B: leader gone (pid reused by a squatter that started after the TERM): nothing signalled, task closed
        S = bg(["sleep", "300"]); time.sleep(0.2)
        at = time.time() - 30
        mk("fb", source="run", sid="s1", cmd0="x", pid=S.pid, pgid=S.pid, pidStart="1", safeKill=True,
           state="kill_pending", killed={"at": at, "atReal": at, "sig": "TERM", "rule": "R5", "noticed": False})
        w.kill_step(time.time() + 5)
        chk("F1 squatter spared", alive(S.pid), True)
        chk("F1 squatter task closed", ld("fb")["state"], "killed")
        os.kill(S.pid, 9)
        # C: members that predate the TERM are signalled one by one
        L2 = bg(["sh", "-c", "trap '' TERM; sleep 300 & wait"]); time.sleep(0.4)
        M = kids(L2.pid)[0]
        at = time.time() + 3
        mk("fc", source="run", sid="s1", cmd0="sh", pid=L2.pid, pgid=L2.pid, pidStart="1", safeKill=True,
           state="kill_pending", killed={"at": at - 40, "atReal": at, "sig": "TERM", "rule": "R5", "noticed": False})
        w.kill_step(time.time() + 5)
        chk("F1 old member killed", waitgone(M), True)
        chk("F1 old leader as member killed", waitgone(L2.pid), True)
        # D: record without a real-clock stamp: members cannot be re-identified, only the verified leader is killed
        L3 = bg(["sh", "-c", "trap '' TERM; sleep 300 & wait"]); time.sleep(0.4)
        M3 = kids(L3.pid)[0]
        mk("fd", source="run", sid="s1", cmd0="sh", pid=L3.pid, pgid=L3.pid, pidStart=w.read_start(L3.pid), safeKill=True,
           state="kill_pending", killed={"at": 1, "sig": "TERM", "rule": "R5", "noticed": False})
        w.kill_step(time.time() + 5)
        chk("F1 no stamp: leader killed", waitgone(L3.pid), True)
        chk("F1 no stamp: member not signalled", alive(M3), True)
        os.kill(M3, 9)
        # E: task file written before the upgrade (no atReal, nothing but the old killed fields), leader gone:
        # closes without signalling any group member
        L4 = bg(["sh", "-c", "trap '' TERM; sleep 300 & wait"]); time.sleep(0.4)
        M4 = kids(L4.pid)[0]
        pg4 = L4.pid
        os.kill(L4.pid, 9); waitgone(L4.pid)
        mk("fe", source="run", sid="s1", cmd0="sh", pid=L4.pid, pgid=pg4, pidStart="1", safeKill=True,
           state="kill_pending", killed={"at": 1, "sig": "TERM", "rule": "R5", "noticed": False})
        w.kill_step(time.time() + 5)
        chk("F1 pre-upgrade: leader gone, task closed", ld("fe")["state"], "killed")
        chk("F1 pre-upgrade: orphaned member not signalled", alive(M4), True)
        os.kill(M4, 9)
        chk("F1 killpg never used", calls, [])
    finally:
        os.killpg = real_killpg
guard("F1", f1)

# ---- F2: sessions
def f2():
    sd = fresh_state("sess-f2")
    os.environ["TF_WATCH_PROC"] = os.path.join(W2, "proc-f2.json")
    json.dump({"111": {"alive": True}}, open(os.environ["TF_WATCH_PROC"], "w"))
    os.environ["TF_WATCH_SESSIONS_DIR"] = sd
    json.dump({"pid": 111, "sessionId": "S-live"}, open(sd + "/111.json", "w"))
    chk("F2 clean dir ok", w.live_sessions(), ({"S-live"}, True))
    open(sd + "/222.json", "w").write("{broken")
    chk("F2 unparsable file => not ok", w.live_sessions()[1], False)
    os.unlink(sd + "/222.json")
    json.dump({"pid": "abc", "sessionId": "S-x"}, open(sd + "/333.json", "w"))
    chk("F2 non-int pid => not ok", w.live_sessions()[1], False)
    os.unlink(sd + "/333.json")
    json.dump(["x"], open(sd + "/444.json", "w"))
    chk("F2 non-dict record => not ok", w.live_sessions()[1], False)
    os.unlink(sd + "/444.json")
    h = getattr(w, "claude_sessions_dir", None)
    chk("F2 config dir helper", h and h({"CLAUDE_CONFIG_DIR": "/x/cc"}), "/x/cc/sessions")
    chk("F2 default config dir", h and h({}), os.path.expanduser("~/.claude/sessions"))
    # manual reap needs a reparented process
    now_ = 9000000.0
    P = lambda **k: dict({"pid": 4242, "ppid": 77, "parent": "bash", "sid": "S-dead", "start": "9", "start_ts": now_ - 10000,
                          "args": "node x", "cwd": None, "cpu": 1.0}, **k)
    row = {"pid": 4242, "age": 10000, "cmd0": "node", "sid": "S-dead", "sid8": "S-dead", "cwd": None,
           "reason": "session gone", "idle": 5, "orphan": True}
    chk("F2 manual: live-parented refused", w.stop_targets(now_, manual=True, procs=[P()], rows=[row]), [])
    chk("F2 manual: reparented listed", [t["pid"] for t in w.stop_targets(now_, manual=True, procs=[P(ppid=1, parent="systemd")], rows=[row])], [4242])
    chk("F2 claude parent is never an orphan",
        w.orphan_reason(P(parent="claude"), {"S-live"}, True, now_), None)
    del os.environ["TF_WATCH_SESSIONS_DIR"]; del os.environ["TF_WATCH_PROC"]
guard("F2", f2)

# ---- F3: watchers
def f3():
    old = os.path.join(W2, "oldlog"); open(old, "w").write("x\n"); os.utime(old, (1, 1))
    exe = os.path.join(W2, "oldexe"); open(exe, "w").write("x\n"); os.chmod(exe, 0o755); os.utime(exe, (1, 1))
    now_ = time.time()
    W = lambda a: w._is_watcher({"args": a})
    chk("F3 tail -F file", W("tail -F %s" % old), True)
    chk("F3 tail -f without a file", W("tail -f"), False)
    chk("F3 tail -n 5 -F file", W("tail -n 5 -F %s" % old), True)
    chk("F3 plain until/sleep shell", W("bash -c until false; do sleep 1; done"), False)
    chk("F3 until-loop reading a log", W("bash -c until grep -q DONE %s; do sleep 5; done" % old), True)
    chk("F3 stale log (tail)", w._log_stale({"args": "tail -F %s" % old}, now_), True)
    chk("F3 stale log (until)", w._log_stale({"args": "bash -c until grep -q DONE %s; do sleep 5; done" % old}, now_), True)
    chk("F3 executable is not a log", w._log_stale({"args": "tail -F %s" % exe}, now_), False)
    chk("F3 directory is not a log", w._log_stale({"args": "tail -F %s" % W2}, now_), False)
    chk("F3 tail target, not last path", w._log_stale({"args": "tail -F %s -n 5 %s" % (old, exe)}, now_), True)
guard("F3", f3)

# ---- F5: cmd0
def f5():
    c = getattr(w, "cmd0_of", None)
    chk("F5 env words and wrappers skipped", c and c("FOO=1 BAR=2 sudo -n nice -n 5 env X=1 /usr/bin/make all"), "make")
    chk("F5 only assignments", c and c("TOKEN=abc"), "")
    chk("F5 plain", c and c("npm test"), "npm")
    d = w.Daemon()
    os.makedirs(os.path.join(w.WATCH, "inbox"), exist_ok=True)
    mk("bxyz12345", source="harness", sid="s5", kind="bash", cmd0="bash", startedAt=1, lastOutput=1, log=None)
    json.dump({"backgroundTaskId": "bxyz12345", "cmd": "DB_PASSWORD=hunter2secret sudo make test"},
              open(os.path.join(w.WATCH, "inbox", "s5-%d.json" % int(time.time() * 1000)), "w"))
    d.inbox(time.time())
    chk("F5 inbox cmd0 is the program", ld("bxyz12345")["cmd0"], "make")
guard("F5", f5)

# ---- F6: failing sections, failStreak, watchdog
def f6():
    sp = os.path.join(W2, "notify6.sock")
    if os.path.exists(sp): os.unlink(sp)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM); s.bind(sp); s.settimeout(0.3)
    os.environ["NOTIFY_SOCKET"] = sp
    def pings():
        n = 0
        while True:
            try:
                if s.recv(256) == b"WATCHDOG=1": n += 1
            except socket.timeout:
                return n
    d = w.Daemon()
    def boom(now_): raise RuntimeError("section boom")
    d.findings = boom
    hb = lambda: json.load(open(os.path.join(w.WATCH, "heartbeat")))
    d.once(); h1 = hb()
    chk("F6 fails counted", (h1.get("fails"), h1.get("failStreak")), (1, 1))
    chk("F6 ping while streak < 3", pings(), 1)
    d.once(); d.once(); h3 = hb()
    chk("F6 streak 3", h3.get("failStreak"), 3)
    pings()
    d.once()
    chk("F6 no watchdog ping at streak >= 3", pings(), 0)
    d.findings = lambda now_: None
    d.once(); h5 = hb()
    chk("F6 healthy loop resets", (h5.get("fails"), h5.get("failStreak")), (0, 0))
    chk("F6 ping resumes", pings(), 1)
    # check: failStreak >= 3 is rc 4
    open(w.INSTALLED, "w").close()
    json.dump({"ts": time.time(), "pid": os.getpid(), "ver": "x", "interval": 15, "tasks": 0, "loopMs": 1,
               "fails": 2, "failStreak": 3, "modules": {"advise": "ok", "triage": "ok"}}, open(w.HEARTBEAT, "w"))
    os.environ["TF_WATCH_CHECK_UNIT"] = "skip"
    fd = w.acquire_daemon_lock()
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        rc = w.cmd_check(None)
    chk("F6 check rc 4 on failStreak", rc, 4)
    chk("F6 check names it", "fail" in buf.getvalue(), True)
    json.dump({"ts": time.time(), "pid": os.getpid(), "ver": "x", "interval": 15, "tasks": 0, "loopMs": 1,
               "fails": 0, "failStreak": 0, "modules": {"advise": "ok", "triage": "ok"}}, open(w.HEARTBEAT, "w"))
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        rc = w.cmd_check(None)
    chk("F6 check rc 0 when healthy", rc, 0)
    # F9: a failed module makes check rc 4
    json.dump({"ts": time.time(), "pid": os.getpid(), "ver": "x", "interval": 15, "tasks": 0, "loopMs": 1,
               "fails": 0, "failStreak": 0, "modules": {"advise": "failed", "triage": "ok"}}, open(w.HEARTBEAT, "w"))
    buf = io.StringIO()
    with contextlib.redirect_stdout(buf):
        rc = w.cmd_check(None)
    chk("F9 check rc 4 on failed module", rc, 4)
    chk("F9 check names the module", "advise" in buf.getvalue(), True)
    os.close(fd); del os.environ["TF_WATCH_CHECK_UNIT"]; del os.environ["NOTIFY_SOCKET"]
guard("F6", f6)

# ---- F6b: a task whose scan raises every loop is counted per task (no restart loop, check turns red)
def f6b():
    sp = os.path.join(W2, "notify6b.sock")
    if os.path.exists(sp): os.unlink(sp)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_DGRAM); s.bind(sp); s.settimeout(0.3)
    os.environ["NOTIFY_SOCKET"] = sp
    def pings():
        n = 0
        while True:
            try:
                if s.recv(256) == b"WATCHDOG=1": n += 1
            except socket.timeout:
                return n
    mk("tbad", source="run", sid="s6b", cmd0="x", pid=801, pgid=801, pidStart="1", startedAt=1, lastOutput=1)
    mk("tok", source="run", sid="s6b", cmd0="x", startedAt=2, lastOutput=2)
    real = w.proc_info
    def pi(t):
        if t["id"] == "tbad": raise RuntimeError("bad task")
        return real(t)
    w.proc_info = pi
    d = w.Daemon()
    hb = lambda: json.load(open(os.path.join(w.WATCH, "heartbeat")))
    try:
        with contextlib.redirect_stderr(io.StringIO()):
            d.once(); h1 = hb()
            chk("F6b taskFails after 1 loop", h1.get("taskFails"), {"tbad": 1})
            chk("F6b section fails stay 0", (h1.get("fails"), h1.get("failStreak")), (0, 0))
            pings()
            d.once(); d.once(); h3 = hb()
            chk("F6b taskFails after 3 loops", h3.get("taskFails"), {"tbad": 3})
            chk("F6b watchdog still pings", pings(), 2)
            open(w.INSTALLED, "w").close()
            os.environ["TF_WATCH_CHECK_UNIT"] = "skip"
            fd = w.acquire_daemon_lock()
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = w.cmd_check(None)
            chk("F6b check rc 4", rc, 4)
            chk("F6b check names task and loops", "task tbad scan failing 3 loops" in buf.getvalue(), True)
            json.dump(dict(h3, taskFails={"tbad": 2}), open(w.HEARTBEAT, "w"))
            buf = io.StringIO()
            with contextlib.redirect_stdout(buf):
                rc = w.cmd_check(None)
            chk("F6b check rc 0 at 2 loops", rc, 0)
            os.close(fd); del os.environ["TF_WATCH_CHECK_UNIT"]
        w.proc_info = real
        with contextlib.redirect_stderr(io.StringIO()):
            d.once()
        chk("F6b recovery clears taskFails", hb().get("taskFails"), {})
        # cap at 20 entries
        w.proc_info = lambda t: (_ for _ in ()).throw(RuntimeError("all bad"))
        for i in range(25):
            mk("c%02d" % i, source="run", sid="s6b", cmd0="x", pid=802, pgid=802, pidStart="1", startedAt=1, lastOutput=1)
        with contextlib.redirect_stderr(io.StringIO()):
            d.once()
        chk("F6b taskFails capped at 20", len(hb().get("taskFails")), 20)
    finally:
        w.proc_info = real
        del os.environ["NOTIFY_SOCKET"]
        for x in w.list_tasks(): os.unlink(w.task_path(x["id"]))
guard("F6b", f6b)

# ---- F7: one bad task does not drop the others; notices are retried
def f7():
    mk("a-bad", source="run", sid="s7", cmd0="x", pid=801, pgid=801, pidStart="1", startedAt=1, lastOutput=1)
    mk("z-ok", source="run", sid="s7", cmd0="x", startedAt=2, lastOutput=2, exit={"code": 0, "signal": None, "timedOut": False, "at": 5})
    real = w.proc_info
    def pi(t):
        if t["id"] == "a-bad": raise RuntimeError("bad task")
        return real(t)
    w.proc_info = pi
    err = io.StringIO()
    try:
        with contextlib.redirect_stderr(err):
            trs = w.scan_once(1000.0)
    finally:
        w.proc_info = real
    chk("F7 other task still transitions", [(t["id"], t["new"]) for t in trs], [("z-ok", "done")])
    chk("F7 failure logged", "a-bad" in err.getvalue(), True)
    # pendingNotice: kept while append_notice fails, cleared after it works
    os.unlink(w.task_path("a-bad")); os.unlink(w.task_path("z-ok"))
    mk("p7", source="run", sid="s7", cmd0="x", startedAt=2, lastOutput=2, exit={"code": 0, "signal": None, "timedOut": False, "at": 5})
    d = w.Daemon()
    real_an = w.append_notice
    w.append_notice = lambda *a, **k: None
    try:
        with contextlib.redirect_stderr(io.StringIO()):
            d.once()
    finally:
        w.append_notice = real_an
    chk("F7 state done though notice failed", ld("p7")["state"], "done")
    chk("F7 pendingNotice kept", bool(ld("p7").get("pendingNotice")), True)
    chk("F7 no notice yet", [x for x in notices() if x["id"] == "p7"], [])
    d.once()
    chk("F7 notice retried", [x["state"] for x in notices() if x["id"] == "p7"], ["done"])
    chk("F7 pendingNotice cleared", bool(ld("p7").get("pendingNotice")), False)
    d.once()
    chk("F7 exactly once", len([x for x in notices() if x["id"] == "p7"]), 1)
guard("F7", f7)

# ---- F8: killed notice only after the append worked
def f8():
    mk("k8", source="run", sid="s8", cmd0="x", state="killed", stateAt=1, killed={"at": 1, "sig": "TERM", "rule": "R5", "noticed": False})
    real_an = w.append_notice
    w.append_notice = lambda *a, **k: None
    try:
        with contextlib.redirect_stderr(io.StringIO()):
            w.killed_notices(100.0)
    finally:
        w.append_notice = real_an
    chk("F8 not noticed after a failed append", ld("k8")["killed"]["noticed"], False)
    chk("F8 no alert yet", len([x for x in alerts() if "id=k8" in x]), 0)
    w.killed_notices(101.0)
    chk("F8 noticed after the retry", ld("k8")["killed"]["noticed"], True)
    chk("F8 one notice", [x["state"] for x in notices() if x["id"] == "k8"], ["killed"])
    chk("F8 one alert", len([x for x in alerts() if "id=k8" in x]), 1)
    w.killed_notices(102.0)
    chk("F8 no repeat", len([x for x in notices() if x["id"] == "k8"]), 1)
guard("F8", f8)

# ---- F9: broken module is reported once and shown in the heartbeat
def f9():
    d = w.Daemon()
    d.once()
    hb = json.load(open(os.path.join(w.WATCH, "heartbeat")))
    chk("F9 modules ok", hb.get("modules"), {"advise": "ok", "triage": "ok"})
    old_bin = os.environ["TF_WATCH_BIN_DIR"]
    os.environ["TF_WATCH_BIN_DIR"] = os.path.join(W2, "bin-broken")
    w._MODS.clear()
    err = io.StringIO()
    with contextlib.redirect_stderr(err):
        d.once(); d.once()
    hb = json.load(open(os.path.join(w.WATCH, "heartbeat")))
    chk("F9 modules failed", hb.get("modules"), {"advise": "failed", "triage": "ok"})
    chk("F9 failure logged once", len([x for x in err.getvalue().splitlines() if "tf-watch-advise" in x]), 1)
    os.environ["TF_WATCH_BIN_DIR"] = old_bin
    w._MODS.clear()
guard("F9", f9)

# ---- F11: non-regular files are skipped, never opened
def f11():
    ff = os.path.join(W2, "fifo11"); os.mkfifo(ff)
    code = ("import importlib.machinery, importlib.util, sys, os\n"
            "l = importlib.machinery.SourceFileLoader('tfw', sys.argv[1]); s = importlib.util.spec_from_loader('tfw', l)\n"
            "w = importlib.util.module_from_spec(s); l.exec_module(w)\n"
            "print(repr(w._tail(sys.argv[2])))\n"
            "d = os.path.join(sys.argv[3], 'sid11', 'tasks'); os.makedirs(d)\n"
            "p = os.path.join(d, 'b12345678.output'); os.mkfifo(p)\n"
            "print(repr(w._harness_rec(p, 1e12)))\n")
    try:
        r = subprocess.run([sys.executable, "-I", "-c", code, TW, ff, os.path.join(W2, "h11")], capture_output=True,
                           text=True, timeout=6, env=dict(os.environ))
        out = r.stdout.split()
    except subprocess.TimeoutExpired:
        out = ["hang"]
    chk("F11 fifo: _tail and _harness_rec skip", out, ["''", "None"])
guard("F11", f11)
fin()
PYEOF
PYT "$W2/t16.py"

# ---- cleanup
rm -rf "$W2/state" 2>/dev/null
unset TF_WATCH_BIN_DIR TF_WATCH_HARNESS_ROOT TF_WATCH_SESSIONS_DIR TF_WATCH_ALERT_RUN TF_WATCH_ALERT_OS TF_WATCH_TUNE_RUN TW
unset TF_WATCH_NOW TF_WATCH_PROC TF_WATCH_MONO TF_WATCH_REAP_SCOPE TF_WATCH_LOOP_SEC TF_LOAD
export TF_STATE="$W2_OLD_STATE"; [ -z "$W2_OLD_STATE" ] && unset TF_STATE
[ -n "$W2_OLD_TEST" ] && export TF_TEST="$W2_OLD_TEST" || unset TF_TEST
rm -rf "$W2"
[ -n "${W2_STANDALONE:-}" ] && echo "v19-watch-daemon: all $n checks passed"
true
