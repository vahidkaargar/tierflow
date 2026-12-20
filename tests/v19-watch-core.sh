# TierFlow 1.9 A1 checks: tf-watch core (store, run/register/done/status, proc layer, rules R1-R7, harness + registry ingest).
# Runs standalone (bash tests/v19-watch-core.sh) or sourced by tests/run.sh. No network; fake proc table and fake clock.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  W1_STANDALONE=1
fi
W1="$(mktemp -d)"
W1_OLD_STATE="${TF_STATE-}"; W1_OLD_TEST="${TF_TEST-}"
export TF_TEST=1
export TF_STATE="$W1/state"; mkdir -p "$TF_STATE"
export W1
TW="$D/plugins/tierflow/bin/tf-watch"
WT(){ python3 -I "$TW" "$@" 2>&1; }
WDIR="$TF_STATE/watch"
mt(){ python3 -I -c 'import os,sys; print(int(os.stat(sys.argv[1]).st_mtime))' "$1"; }
fmode(){ python3 -I -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777)[2:])' "$1"; }
tg(){ python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$1" "$2"; }
tl(){ tail -n1 "$1" | python3 -I -c 'import json,sys; m=json.loads(sys.stdin.read()); print(eval(sys.argv[1]))' "$2"; }

# python harness: loads tf-watch as a module; chk(name, got, want) counts, FAIL lines on mismatch
cat > "$W1/pre.py" <<PYEOF
import importlib.machinery, importlib.util, json, os, sys
_l = importlib.machinery.SourceFileLoader("tfw", "$TW")
_s = importlib.util.spec_from_loader("tfw", _l)
w = importlib.util.module_from_spec(_s); _l.exec_module(w)
_n = [0]
def chk(name, got, want):
    _n[0] += 1
    if got != want:
        print("FAIL: %s: got [%r] want [%r]" % (name, got, want))
def fin():
    print("PASS %d" % _n[0])
PYEOF
PYT(){ # PYT <body-file>: runs pre + body, adds the check count
  local out; out="$(cat "$W1/pre.py" "$1" | python3 -I - 2>&1)" || { echo "FAIL: python test crashed: $out"; exit 1; }
  case "$out" in *FAIL*) echo "$out"; exit 1;; esac
  case "$out" in *"PASS "*) n=$((n + ${out##*PASS }));; *) echo "FAIL: no PASS line: $out"; exit 1;; esac
}

[ -f "$TW" ] || { echo "FAIL: tf-watch missing"; exit 1; }; ok

# ---- daemon-era commands (built in v19-watch-daemon.sh)
rc=0; WT wait x >/dev/null || rc=$?; eq "$rc" "6" "wait: unknown id rc 6"
rc=0; WT check >/dev/null || rc=$?; eq "$rc" "3" "check: not installed rc 3"
rc=0; WT bogus >/dev/null || rc=$?; eq "$rc" "6" "usage rc 6"

# ---- run wrapper: real short commands
rc=0; out="$(WT run --id r-ok --sid sidAAAAAAAA -- /bin/sh -c 'echo hello-out; echo hello-err >&2')" || rc=$?
eq "$rc" "0" "run rc 0"
has "$out" "hello-out" "run tees stdout to caller"
has "$(cat "$WDIR/logs/r-ok.log")" "hello-err" "run logs stderr"
has "$(cat "$WDIR/logs/r-ok.log")" "hello-out" "run logs stdout"
tf="$WDIR/tasks/r-ok.json"
eq "$(fmode "$tf")" "600" "task file mode 0600"
eq "$(tg "$tf" 'm["state"]')" "done" "run: state done"
eq "$(tg "$tf" 'm["exit"]["code"]')" "0" "run: exit code 0"
eq "$(tg "$tf" 'm["cmd0"]')" "sh" "run: cmd0 is basename only"
eq "$(tg "$tf" 'm["sid"]')" "sidAAAAAAAA" "run: sid"
eq "$(tg "$tf" 'm["pgid"]==m["pid"]')" "True" "run: pgid == pid"
eq "$(tg "$tf" 'bool(m["pidStart"])')" "True" "run: pidStart recorded"
eq "$(wc -l < "$WDIR/notices.jsonl" | tr -d ' ')" "1" "run: exactly one notice"
eq "$(tl "$WDIR/notices.jsonl" 'm["state"]+":"+str(m["rc"])+":"+str(m["seq"])')" "done:0:1" "notice content"
eq "$(tl "$WDIR/notices.jsonl" '"echo" not in json.dumps(m)')" "True" "notice has no full command"

rc=0; WT run --id r-bad -- /bin/sh -c 'echo bye; exit 3' >/dev/null || rc=$?
eq "$rc" "3" "run propagates rc 3"
tf="$WDIR/tasks/r-bad.json"
eq "$(tg "$tf" 'm["state"]')" "failed" "run rc3: state failed"
eq "$(tg "$tf" 'm["exit"]["code"]')" "3" "run rc3: exit code 3"
eq "$(wc -l < "$WDIR/notices.jsonl" | tr -d ' ')" "2" "run rc3: second notice"
eq "$(tl "$WDIR/notices.jsonl" 'str(m["seq"])+" "+m["state"]+" "+str(m["rc"])')" "2 failed 3" "notice seq increments"
rc=0; WT run --id r-bad -- true >/dev/null || rc=$?; eq "$rc" "6" "run: duplicate id refused"
rc=0; WT run --id 'bad/id' -- true >/dev/null || rc=$?; eq "$rc" "6" "run: bad id refused"
rc=0; WT run -- >/dev/null || rc=$?; eq "$rc" "6" "run: empty command refused"
rc=0; WT run --id r-nocmd -- /nonexistent/cmd-xyz >/dev/null || rc=$?; eq "$rc" "127" "run: missing command rc 127"

# ---- register + pidStart mismatch
sleep 30 & SP=$!
out="$(WT register --pid $SP --id reg1 --sid sidBBBBBBBB --silence 120)"; has "$out" "reg1" "register prints id"
tf="$WDIR/tasks/reg1.json"
eq "$(tg "$tf" 'm["source"]')" "register" "register source"
eq "$(tg "$tf" 'bool(m["pidStart"])')" "True" "register pidStart recorded"
eq "$(tg "$tf" 'm["safeKill"]')" "False" "register safeKill false by default"
eq "$(tg "$tf" 'm["expectSilence"]')" "120" "register silence"
rc=0; WT register --pid 99999999 >/dev/null || rc=$?; eq "$rc" "6" "register dead pid refused"
WT register --pid $SP --id reg2 --safe-kill >/dev/null
eq "$(tg "$WDIR/tasks/reg2.json" 'm["safeKill"]')" "True" "register --safe-kill with verified pidStart"
cat > "$W1/t_reg.py" <<'PYEOF'
t = w.load_task("reg1")
p = w.proc_info(t)
chk("real proc alive", p["alive"], True)
chk("real proc match", p["start"] == t["pidStart"], True)
chk("pgroup cpu number", isinstance(p["cpu"], float) or p["cpu"] is None, True)
# pidStart mismatch: the same pid now has another start time => treated as not ours
fake = {str(t["pid"]): {"alive": True, "zombie": False, "start": "DIFFERENT", "cpu": 1.0}}
open(os.environ["W1"] + "/proc.json", "w").write(json.dumps(fake))
os.environ["TF_WATCH_PROC"] = os.environ["W1"] + "/proc.json"
p = w.proc_info(t)
chk("fake table used", p["start"], "DIFFERENT")
chk("mismatch detected", w.pid_matches(t, p), False)
tt = dict(t); tt.update(w.track(t, p, 1000.0))
tt.update(w.track(tt, p, 1011.0))
chk("mismatch => lost (R2)", w.evaluate(tt, p, 1011.0)[0], "lost")
fake[str(t["pid"])]["start"] = t["pidStart"]
open(os.environ["W1"] + "/proc.json", "w").write(json.dumps(fake))
p = w.proc_info(t)
chk("match ok", w.pid_matches(t, p), True)
fin()
PYEOF
PYT "$W1/t_reg.py"
kill $SP 2>/dev/null || true; wait $SP 2>/dev/null || true
unset TF_WATCH_PROC

# ---- done (manual close)
out="$(WT done reg1 --rc 4)"; has "$out" "reg1" "done prints"
eq "$(tg "$WDIR/tasks/reg1.json" 'm["state"]+":"+str(m["exit"]["code"])')" "failed:4" "done --rc 4 => failed"
eq "$(tl "$WDIR/notices.jsonl" 'm["id"]+" "+m["state"]+" "+str(m["rc"])')" "reg1 failed 4" "done writes a notice"
rc=0; WT done reg1 --rc 0 >/dev/null || rc=$?; eq "$rc" "6" "done on terminal task refused"
rc=0; WT done nope --rc 0 >/dev/null || rc=$?; eq "$rc" "6" "done unknown id"
WT done reg2 --rc 0 >/dev/null; eq "$(tg "$WDIR/tasks/reg2.json" 'm["state"]')" "done" "done --rc 0 => done"

# ---- rules R1-R7: positive + negative (pure functions, fake clock values)
cat > "$W1/t_rules.py" <<'PYEOF'
NOW = 100000.0
def T(**kw):
    t = {"id": "x", "source": "run", "sid": "s", "cmd0": "c", "pid": 4242, "pgid": 4242, "pidStart": "S1",
         "safeKill": True, "deadline": None, "expectSilence": 600, "startedAt": NOW - 100, "lastOutput": NOW - 10,
         "state": "running", "exit": None, "cpuT": None, "cpuFlat": 0, "deadSince": None, "deadScans": 0,
         "zombieSince": None}
    t.update(kw); return t
ALIVE = {"alive": True, "zombie": False, "start": "S1", "cpu": 5.0}
DEAD = {"alive": False, "zombie": False, "start": None, "cpu": None}
ZOMB = {"alive": True, "zombie": True, "start": "S1", "cpu": None}
def ev(t, p, now=NOW): return w.evaluate(t, p, now)
# R1
chk("R1 exit 0 done", ev(T(exit={"code": 0, "at": NOW}), ALIVE), ("done", "exit", False))
chk("R1 exit 3 failed", ev(T(exit={"code": 3, "at": NOW}), DEAD)[0], "failed")
chk("R1 signal failed", ev(T(exit={"code": 137, "signal": "SIGKILL", "at": NOW}), DEAD)[0], "failed")
chk("R1 harness killed", ev(T(source="harness", pid=None, exit={"code": None, "signal": "killed", "at": NOW}), None)[0], "killed")
chk("R1 beats dead pid", ev(T(exit={"code": 0}, deadSince=NOW - 500, deadScans=9), DEAD)[0], "done")
chk("R1 negative: no exit alive stays running", ev(T(), ALIVE)[0], "running")
chk("R1 stuck becomes done", ev(T(state="stuck", exit={"code": 0}), ALIVE)[0], "done")
chk("terminal stays", ev(T(state="done", exit={"code": 0}), DEAD)[0], "done")
chk("terminal lost stays", ev(T(state="lost"), ALIVE)[0], "lost")
# R2
chk("R2 first sight dead: not yet", ev(T(deadSince=NOW, deadScans=1), DEAD)[0], "running")
chk("R2 dead 2 scans", ev(T(deadSince=NOW - 1, deadScans=2), DEAD)[0], "lost")
chk("R2 dead > 10 s", ev(T(deadSince=NOW - 11, deadScans=1), DEAD)[0], "lost")
chk("R2 never kills", ev(T(deadSince=NOW - 11, deadScans=3), DEAD)[2], False)
chk("R2 negative: alive", ev(T(deadSince=None, deadScans=0), ALIVE)[0], "running")
chk("R2 pidStart mismatch counts dead", ev(T(deadSince=NOW - 11, deadScans=3), dict(ALIVE, start="OTHER"))[0], "lost")
# track
tr = w.track(T(), DEAD, NOW); chk("track dead sets deadSince", (tr["deadSince"], tr["deadScans"]), (NOW, 1))
tr2 = w.track(T(deadSince=NOW - 15, deadScans=1), DEAD, NOW); chk("track dead keeps since", (tr2["deadSince"], tr2["deadScans"]), (NOW - 15, 2))
tr3 = w.track(T(deadSince=NOW - 15, deadScans=2), ALIVE, NOW); chk("track alive resets", (tr3["deadSince"], tr3["deadScans"]), (None, 0))
tr4 = w.track(T(zombieSince=None), ZOMB, NOW); chk("track zombie since", tr4["zombieSince"], NOW)
tr5 = w.track(T(zombieSince=NOW - 5), ALIVE, NOW); chk("track zombie reset", tr5["zombieSince"], None)
# R3
chk("R3 zombie > 60 s", ev(T(zombieSince=NOW - 61), ZOMB), ("lost", "zombie", False))
chk("R3 zombie 59 s: still running", ev(T(zombieSince=NOW - 59), ZOMB)[0], "running")
chk("R3 not zombie", ev(T(zombieSince=None), ALIVE)[0], "running")
# R4
chk("R4 past deadline kill eligible", ev(T(deadline=NOW - 1), ALIVE), ("stuck", "deadline", True))
chk("R4 not safeKill: no kill", ev(T(deadline=NOW - 1, safeKill=False), ALIVE), ("stuck", "deadline", False))
chk("R4 before deadline", ev(T(deadline=NOW + 50), ALIVE)[0], "running")
chk("R4 no deadline", ev(T(deadline=None), ALIVE)[0], "running")
chk("R4 beats R5", ev(T(deadline=NOW - 1, lastOutput=NOW - 5000), ALIVE)[1], "deadline")
# R5
chk("R5 silent > 600", ev(T(lastOutput=NOW - 601), ALIVE), ("stuck", "silent", True))
chk("R5 silent, no safeKill", ev(T(lastOutput=NOW - 601, safeKill=False), ALIVE)[2], False)
chk("R5 600 exactly not yet", ev(T(lastOutput=NOW - 600), ALIVE)[0], "running")
chk("R5 custom 30", ev(T(expectSilence=30, lastOutput=NOW - 31), ALIVE)[0], "stuck")
chk("R5 disabled with 0", ev(T(expectSilence=0, lastOutput=NOW - 99999), ALIVE)[0], "running")
chk("R5 default 600 when None", ev(T(expectSilence=None, lastOutput=NOW - 601), ALIVE)[0], "stuck")
chk("R5 uses startedAt when no output", ev(T(lastOutput=None, startedAt=NOW - 700), ALIVE)[0], "stuck")
chk("R5 registry: off unless explicit", ev(T(source="registry", expectSilence=None, lastOutput=NOW - 9999, safeKill=False), ALIVE)[0], "running")
chk("R5 registry never kill eligible", ev(T(source="registry", expectSilence=10, lastOutput=NOW - 9999, safeKill=True), ALIVE)[2], False)
chk("stuck stays stuck", ev(T(state="stuck", lastOutput=NOW - 700), ALIVE)[0], "stuck")
chk("kill_pending kept", ev(T(state="kill_pending", lastOutput=NOW - 700), ALIVE)[0], "kill_pending")
chk("kill_pending exit => killed", ev(T(state="kill_pending", exit={"code": 143, "signal": "SIGTERM"}), DEAD)[0], "killed")
# R6 confidence
chk("R6 high", w.confidence(T(cpuFlat=3, lastOutput=NOW - 301), NOW), "high")
chk("R6 only 2 scans", w.confidence(T(cpuFlat=2, lastOutput=NOW - 301), NOW), "normal")
chk("R6 not silent enough", w.confidence(T(cpuFlat=3, lastOutput=NOW - 100), NOW), "normal")
chk("R6 no expectSilence uses default", w.confidence(T(cpuFlat=5, expectSilence=None, lastOutput=NOW - 301), NOW), "high")
chk("R6 silence disabled", w.confidence(T(cpuFlat=5, expectSilence=0, lastOutput=NOW - 9999), NOW), "normal")
t6 = T(cpuT=5.0, cpuFlat=2); chk("track cpu flat +1", w.track(t6, ALIVE, NOW)["cpuFlat"], 3)
chk("track cpu moved resets", w.track(t6, dict(ALIVE, cpu=6.5), NOW)["cpuFlat"], 0)
chk("track records cpuT", w.track(t6, dict(ALIVE, cpu=6.5), NOW)["cpuT"], 6.5)
# R7 harness
H = dict(source="harness", pid=None, pgid=None, pidStart=None, safeKill=False)
chk("R7 agent silent > 15m", ev(T(kind="agent", lastOutput=NOW - 901, expectSilence=None, **H), None), ("stuck", "silent", False))
chk("R7 agent 14m ok", ev(T(kind="agent", lastOutput=NOW - 840, expectSilence=None, **H), None)[0], "running")
chk("R7 bash default 30m", ev(T(kind="bash", lastOutput=NOW - 1801, expectSilence=None, **H), None)[0], "stuck")
chk("R7 bash 29m ok", ev(T(kind="bash", lastOutput=NOW - 1740, expectSilence=None, **H), None)[0], "running")
chk("R7 never kill", ev(T(kind="bash", lastOutput=NOW - 9999, expectSilence=None, safeKill=True, source="harness", pid=None), None)[2], False)
chk("R7 harness has no pid: no R2", ev(T(kind="bash", deadSince=NOW - 99, deadScans=9, expectSilence=None, **H), None)[0], "running")
chk("R7 explicit expectSilence honoured", ev(T(kind="bash", lastOutput=NOW - 100, expectSilence=60, **H), None)[0], "stuck")
chk("realert at 2x", w.realert_due(T(state="stuck", lastOutput=NOW - 1300, stateAt=NOW - 100), NOW), True)
chk("no realert early", w.realert_due(T(state="stuck", lastOutput=NOW - 700, stateAt=NOW - 100), NOW), False)
fin()
PYEOF
PYT "$W1/t_rules.py"

# ---- scan_once: transitions via the fake table + clock
cat > "$W1/t_scan.py" <<'PYEOF'
W = os.environ["W1"]
os.environ["TF_WATCH_PROC"] = W + "/proc2.json"; os.environ["TF_WATCH_NOW"] = "5000"
def setproc(d): open(W + "/proc2.json", "w").write(json.dumps(d))
base = {"id": "sc1", "source": "register", "sid": "s", "cmd0": "x", "pid": 777, "pgid": 777, "pidStart": "P", "safeKill": False,
        "deadline": None, "expectSilence": 600, "startedAt": 4900.0, "lastOutput": 4990.0, "log": None, "state": "running"}
w.save_task(dict(base))
setproc({"777": {"alive": True, "zombie": False, "start": "P", "cpu": 1.0}})
chk("now seam", w.now(), 5000.0)
chk("scan quiet", w.scan_once(5000.0), [])
setproc({})
chk("scan 1 dead: no transition", w.scan_once(5001.0), [])
tr = w.scan_once(5002.0)
chk("scan 2 dead: lost", [(t["id"], t["old"], t["new"], t["reason"]) for t in tr], [("sc1", "running", "lost", "pid gone")])
chk("stored lost", w.load_task("sc1")["state"], "lost")
chk("not rescanned", w.scan_once(5003.0), [])
fin()
PYEOF
PYT "$W1/t_scan.py"
rm -f "$WDIR/tasks/sc1.json"
unset TF_WATCH_PROC TF_WATCH_NOW

# ---- registry.json ingest: read-only, old format
mkdir -p "$WDIR"
cat > "$WDIR/registry.json" <<'REGEOF'
{"tasks": {"bld": {"startedAt": 1700000000000, "pid": 99999998, "start": "x", "lastOutput": 1700000100000, "log": "/tmp/bld.log"},
           "tst": {"startedAt": 1700000200000, "pid": 99999997, "exit": {"code": 2, "at": 1700000300000, "timedOut": false}},
           "junk": "nope", "nostart": {"pid": 1}}}
REGEOF
sum1="$(cksum < "$WDIR/registry.json")"; mt1="$(mt "$WDIR/registry.json")"
cat > "$W1/t_regi.py" <<'PYEOF'
rows = w.ingest_registry()
chk("registry ids", sorted(r["id"] for r in rows), ["bld", "tst"])
by = {r["id"]: r for r in rows}
chk("registry source", by["bld"]["source"], "registry")
chk("registry never safeKill", by["bld"]["safeKill"], False)
chk("registry ms -> s", by["bld"]["startedAt"], 1700000000.0)
chk("registry pidStart from start", by["bld"]["pidStart"], "x")
chk("registry exit parsed", (by["tst"]["exit"]["code"], by["tst"]["exit"]["at"]), (2, 1700000300.0))
chk("registry exit => failed", w.evaluate(by["tst"], None, 1700000400.0)[0], "failed")
chk("registry no exit alive: running", w.evaluate(by["bld"], {"alive": True, "zombie": False, "start": "x", "cpu": None}, 1700000400.0)[0], "running")
fin()
PYEOF
PYT "$W1/t_regi.py"
export TF_WATCH_HARNESS_ROOT="$W1/nonexistent"
has "$(WT status --json)" '"bld"' "status shows registry task"
unset TF_WATCH_HARNESS_ROOT
eq "$(cksum < "$WDIR/registry.json")" "$sum1" "registry.json bytes unchanged"
eq "$(mt "$WDIR/registry.json")" "$mt1" "registry.json mtime unchanged"

# ---- harness source scanner (fake tmp tree)
HR="$W1/htmp"; UID_="$(id -u)"; HB="$HR/claude-$UID_/-proj-slug/sess-1234-abcd/tasks"; mkdir -p "$HB"
printf 'line1\nline2\n[exited with code 2]\n' > "$HB/b1234abcd.output"
printf 'x\n[exited with code 0]\n' > "$HB/b0000okok.output"
printf 'out\n[killed]\n' > "$HB/bkilled01.output"
printf 'still going\n' > "$HB/brunning1.output"
touch -d '2 minutes ago' "$HB/brunning1.output" 2>/dev/null || touch -t "$(date -v-2M +%Y%m%d%H%M.%S)" "$HB/brunning1.output"
SUBD="$W1/proj/-proj-slug/sess-1234-abcd/subagents"; mkdir -p "$SUBD"
for a in a1111111111111111 a2222222222222222 a3333333333333333 a4444444444444444; do
  printf '{"type":"user"}\n{"type":"assistant","message":{"content":[{"type":"text","text":"hi"}]}}\n' > "$SUBD/agent-$a.jsonl"
  ln -s "$SUBD/agent-$a.jsonl" "$HB/$a.output"
done
echo '{"finished": true}' > "$SUBD/agent-a1111111111111111.meta.json"
echo '{"finished": true, "stoppedByUser": true}' > "$SUBD/agent-a2222222222222222.meta.json"
echo '{"agentType": "x"}' > "$SUBD/agent-a3333333333333333.meta.json"
printf '{"type":"assistant","message":{"content":[{"type":"tool_use","id":"t1","name":"Bash"}]}}\n' > "$SUBD/agent-a4444444444444444.jsonl"
ln -s "$SUBD/agent-a5555555555555555.jsonl" "$HB/a5555555555555555.output"  # dangling => gone, dropped silently
mkdir -p "$HR/claude-$UID_/-weird/notasid"; echo junk > "$HR/claude-$UID_/-weird/notasid/file"
export TF_WATCH_HARNESS_ROOT="$HR" HB
cat > "$W1/t_harn.py" <<'PYEOF'
import time
HB = os.environ["HB"]
rows = {r["id"]: r for r in w.scan_harness(time.time())}
want = ["a1111111111111111", "a2222222222222222", "a3333333333333333", "a4444444444444444", "b0000okok", "b1234abcd", "bkilled01", "brunning1"]
chk("harness ids (dangling+junk skipped)", sorted(rows), want)
n_ = time.time()
st = lambda i: w.evaluate(rows[i], None, n_)
chk("bash exit 2 => failed", st("b1234abcd")[0], "failed")
chk("bash exit 2 code", rows["b1234abcd"]["exit"]["code"], 2)
chk("bash exit 0 => done", st("b0000okok")[0], "done")
chk("bash [killed] => killed", st("bkilled01")[0], "killed")
chk("bash no marker => running", st("brunning1")[0], "running")
chk("bash lastOutput = mtime", abs(rows["brunning1"]["lastOutput"] - (n_ - 120)) < 30, True)
chk("agent finished => done", st("a1111111111111111")[0], "done")
chk("agent stoppedByUser => killed", st("a2222222222222222")[0], "killed")
chk("agent no finished => running", st("a3333333333333333")[0], "running")
chk("agent in tool note", rows["a4444444444444444"]["note"], "in tool")
chk("sid from path", rows["b1234abcd"]["sid"], "sess-1234-abcd")
chk("source harness", rows["a1111111111111111"]["source"], "harness")
chk("kind bash/agent", (rows["b1234abcd"]["kind"], rows["a3333333333333333"]["kind"]), ("bash", "agent"))
chk("never safeKill", [r["safeKill"] for r in rows.values()], [False] * len(rows))
chk("no pid", [r["pid"] for r in rows.values()], [None] * len(rows))
old = time.time() - 90000
os.utime(HB + "/b0000okok.output", (old, old))
rows2 = {r["id"] for r in w.scan_harness(time.time())}
chk("finished > 24h dropped", "b0000okok" in rows2, False)
chk("running old still kept", "brunning1" in rows2, True)
big = HB + "/bbigfil01.output"
open(big, "w").write("[exited with code 9]\n" + "z" * 20000 + "\n")
r3 = {r["id"]: r for r in w.scan_harness(time.time())}
chk("marker beyond 4KB tail ignored", r3["bbigfil01"]["exit"], None)
open(big, "w").write("y" * 20000 + "\n[exited with code 7]\n")
r4 = {r["id"]: r for r in w.scan_harness(time.time())}
chk("marker in tail found", r4["bbigfil01"]["exit"]["code"], 7)
root = os.environ["TF_WATCH_HARNESS_ROOT"]
os.environ["TF_WATCH_HARNESS_ROOT"] = os.environ["W1"] + "/nonexistent"
chk("no harness dir => empty", w.scan_harness(time.time()), [])
chk("harness dir found flag false", w.harness_dir_found(), False)
os.environ["TF_WATCH_HARNESS_ROOT"] = root
chk("harness dir found", w.harness_dir_found(), True)
fin()
PYEOF
PYT "$W1/t_harn.py"
has "$(WT status --json)" '"sess-1234-abcd"' "status includes harness tasks"
unset TF_WATCH_HARNESS_ROOT

# ---- ADDENDUM 1: session mapping, R9, R10, R11, real registry shape + host filter
cat > "$W1/t_add.py" <<'PYEOF'
import subprocess, time
W = os.environ["W1"]
NOW = 1000000.0
# process -> session mapping from the real environment (Linux /proc only; macOS is best effort)
if os.path.isdir("/proc/self"):
    ch = subprocess.Popen(["sleep", "20"], env=dict(os.environ, CLAUDECODE="1", CLAUDE_CODE_SESSION_ID="sid-real-1"))
    time.sleep(0.2)
    chk("proc_env real", w.proc_env(ch.pid), {"claudecode": True, "sid": "sid-real-1"})
    chk("list_procs finds it", [p["sid"] for p in w.list_procs() if p["pid"] == ch.pid], ["sid-real-1"])
    ch2 = subprocess.Popen(["sleep", "20"], env={"PATH": os.environ.get("PATH", "")})
    time.sleep(0.2)
    chk("proc_env without marker", w.proc_env(ch2.pid), {"claudecode": False, "sid": None})
    chk("list_procs skips unmarked", [p for p in w.list_procs() if p["pid"] == ch2.pid], [])
    ch.kill(); ch2.kill(); ch.wait(); ch2.wait()
# live sessions: file per pid, alive iff pid exists (fake table)
sd = W + "/sessions"; os.makedirs(sd, exist_ok=True)
open(sd + "/111.json", "w").write(json.dumps({"pid": 111, "sessionId": "S-live"}))
open(sd + "/222.json", "w").write(json.dumps({"pid": 222, "sessionId": "S-dead"}))
os.environ["TF_WATCH_PROC"] = W + "/proc3.json"
open(W + "/proc3.json", "w").write(json.dumps({"111": {"alive": True}, "222": {"alive": False}}))
os.environ["TF_WATCH_SESSIONS_DIR"] = sd
chk("live sessions", w.live_sessions(), ({"S-live"}, True))
open(sd + "/333.json", "w").write("not json")  # F2: an unreadable session file means "cannot tell", never "gone"
chk("live sessions: bad file => not ok", w.live_sessions(), ({"S-live"}, False))
os.unlink(sd + "/333.json")
os.environ["TF_WATCH_SESSIONS_DIR"] = W + "/nosuchdir"
chk("sessions dir missing => unknown", w.live_sessions(), (set(), False))
del os.environ["TF_WATCH_SESSIONS_DIR"]
chk("test mode: no seam => unknown", w.live_sessions(), (set(), False))
# R9 / R10
def T(**kw):
    t = {"id": "h1", "source": "harness", "kind": "bash", "sid": "S-live", "cmd0": "bash", "pid": None, "pgid": None,
         "pidStart": None, "safeKill": False, "deadline": None, "expectSilence": None, "startedAt": NOW - 5000,
         "lastOutput": NOW - 10, "state": "running", "exit": None, "cpuFlat": 0, "deadSince": None, "deadScans": 0,
         "zombieSince": None}
    t.update(kw); return t
CTX = {"live_sids": {"S-live"}, "sessions_ok": True, "procs": []}
ev = lambda t, p=None, ctx=CTX: w.evaluate(t, p, NOW, ctx)
chk("R9 session gone", ev(T(sid="S-dead")), ("lost", "session ended, no exit record", False))
chk("R9 live session: running", ev(T())[0], "running")
chk("R9 sessions unknown: no verdict", ev(T(sid="S-dead"), None, {"live_sids": set(), "sessions_ok": False, "procs": []})[0], "running")
chk("R9 no ctx: no verdict", w.evaluate(T(sid="S-dead"), None, NOW)[0], "running")
chk("R9 no sid: no verdict", ev(T(sid=None))[0], "running")
RUNP = {"alive": True, "zombie": False, "start": "P", "cpu": 1.0}
chk("R9 own process alive: kept", ev(T(source="run", sid="S-dead", pid=5, pgid=5, pidStart="P"), RUNP)[0], "running")
chk("R9 own process unknown: lost", ev(T(source="run", sid="S-dead", pid=5, pgid=5, pidStart="P"), None)[0], "lost")
chk("R9 exit record wins", ev(T(sid="S-dead", exit={"code": 0}))[0], "done")
chk("R9 stuck -> lost too", ev(T(sid="S-dead", state="stuck"))[0], "lost")
# R10
OLD = T(lastOutput=NOW - 601)
chk("R10 ended without notice", ev(OLD), ("lost", "ended, notice never written", False))
chk("R10 not silent 10 min", ev(T(lastOutput=NOW - 500))[0], "running")
mk = lambda **p: dict({"pid": 9, "sid": "S-live", "start_ts": NOW - 100, "args": "bash -c work"}, **p)
cx = lambda *ps: {"live_sids": {"S-live"}, "sessions_ok": True, "procs": list(ps)}
chk("R10 live later process => alive", ev(OLD, None, cx(mk()))[0], "running")
chk("R10 only an MCP server => lost", ev(OLD, None, cx(mk(args="node mcp-server.js")))[0], "lost")
chk("R10 process older than task => lost", ev(OLD, None, cx(mk(start_ts=NOW - 9000)))[0], "lost")
chk("R10 other session's process => lost", ev(OLD, None, cx(mk(sid="S-other")))[0], "lost")
chk("R10 agent kind: not applied", ev(T(kind="agent", lastOutput=NOW - 601))[0], "running")
chk("R10 exit marker: R1", ev(T(lastOutput=NOW - 601, exit={"code": 2}))[0], "failed")
# R11 static rule
age = lambda s: NOW - s
P = lambda **k: dict({"pid": 901, "ppid": 1, "parent": "systemd", "sid": "S-live", "start_ts": age(10000), "args": "node -e x"}, **k)
chk("R11 reparented", w.orphan_reason(P(), {"S-live"}, True, NOW), "reparented")
chk("R11 init ppid 1 only", w.orphan_reason(P(parent="bash"), {"S-live"}, True, NOW), "reparented")
chk("R11 user init parent", w.orphan_reason(P(ppid=77, parent="systemd"), {"S-live"}, True, NOW), "reparented")
chk("R11 launchd parent", w.orphan_reason(P(ppid=77, parent="launchd"), {"S-live"}, True, NOW), "reparented")
chk("R11 too young", w.orphan_reason(P(start_ts=age(7000)), {"S-live"}, True, NOW), None)
chk("R11 normal child of live session", w.orphan_reason(P(ppid=50, parent="bash"), {"S-live"}, True, NOW), None)
chk("R11 session gone", w.orphan_reason(P(ppid=50, parent="bash", sid="S-dead"), {"S-live"}, True, NOW), "session gone")
chk("R11 sessions unknown: no gone verdict", w.orphan_reason(P(ppid=50, parent="bash", sid="S-dead"), set(), False, NOW), None)
chk("R11 mcp server reparented: spared", w.orphan_reason(P(args="node mcp-x.js"), {"S-live"}, True, NOW), None)
chk("R11 mcp server, session gone", w.orphan_reason(P(args="node mcp-x.js", sid="S-dead"), {"S-live"}, True, NOW), "session gone")
UC = lambda yes: (lambda p: yes)
chk("R11 claude ancestor: reparented flag ignored", w.orphan_reason(P(), {"S-live"}, True, NOW, UC(True)), None)
chk("R11 claude ancestor beats session gone", w.orphan_reason(P(ppid=50, parent="bash", sid="S-dead"), {"S-live"}, True, NOW, UC(True)), None)
chk("R11 claude ancestor beats mcp name", w.orphan_reason(P(args="node mcp-x.js", sid="S-dead", ppid=50, parent="bash"), {"S-live"}, True, NOW, UC(True)), None)
chk("R11 no claude ancestor: unchanged", w.orphan_reason(P(), {"S-live"}, True, NOW, UC(False)), "reparented")
AT = os.path.join(os.environ.get("TMPDIR", "/tmp"), "anc-%d.json" % os.getpid())
json.dump({"10": {"alive": True, "ppid": 1, "name": "claude"}, "11": {"alive": True, "ppid": 10, "name": "zsh"},
           "12": {"alive": True, "ppid": 11, "name": "bash"}, "13": {"alive": True, "ppid": 12, "name": "node"},
           "20": {"alive": True, "ppid": 1, "name": "sshd"}, "21": {"alive": True, "ppid": 20, "name": "bash"}}, open(AT, "w"))
OLDP = os.environ.get("TF_WATCH_PROC")
os.environ["TF_WATCH_PROC"] = AT
u = w.make_under_claude()
chk("R11 chain: grandchild of claude", u({"ppid": 13}), True)
chk("R11 chain: direct", u({"ppid": 10}), True)
chk("R11 chain: no claude above", u({"ppid": 21}), False)
chk("R11 chain: parent gone", u({"ppid": 999}), False)
chk("R11 chain: ppid 1", u({"ppid": 1}), False)
json.dump({str(100 + i): {"alive": True, "ppid": 101 + i, "name": "bash"} for i in range(8)} | {"108": {"alive": True, "ppid": 1, "name": "claude"}}, open(AT, "w"))
chk("R11 chain: claude beyond 6 ancestors ignored", w.make_under_claude()({"ppid": 102}), False)
chk("R11 chain: claude at 6th ancestor", w.make_under_claude()({"ppid": 103}), True)
os.unlink(AT)
if OLDP is None: del os.environ["TF_WATCH_PROC"]
else: os.environ["TF_WATCH_PROC"] = OLDP
# R11 scan: three idle scans => ORPHAN; tracker file; never signals
os.environ["TF_WATCH_SESSIONS_DIR"] = sd
tbl = {"111": {"alive": True},
       "901": {"claudecode": True, "alive": True, "ppid": 1, "parent": "systemd", "sid": "abcdef123456", "start": "7",
               "started": NOW - 10000, "args": "node -e setInterval", "cwd": "/work/x", "cpu": 1.0},
       "902": {"claudecode": True, "alive": True, "ppid": 1, "parent": "systemd", "sid": "S-live", "start": "8",
               "started": NOW - 100, "args": "sleep 5", "cwd": "/w", "cpu": 0.0},
       "903": {"claudecode": True, "alive": True, "ppid": 50, "parent": "bash", "sid": "S-live", "start": "9",
               "started": NOW - 99999, "args": "make", "cwd": "/w", "cpu": 3.0}}
open(W + "/proc3.json", "w").write(json.dumps(tbl))
seq = []
for i in range(4):
    r = w.orphan_scan(NOW + i * 15)
    seq.append([(x["pid"], x["idle"], x["orphan"]) for x in r])
chk("R11 only the left-over listed", [len(s) for s in seq], [1, 1, 1, 1])
chk("R11 idle counts to 3", [s[0][1] for s in seq], [0, 1, 2, 3])
chk("R11 orphan flag at 3", [s[0][2] for s in seq], [False, False, False, True])
last = w.orphan_scan(NOW + 60, save=False)[0]
chk("R11 fields", (last["sid8"], last["cmd0"], last["cwd"], last["reason"]), ("abcdef12", "node", "/work/x", "session gone"))
tbl["901"]["cpu"] = 9.0
open(W + "/proc3.json", "w").write(json.dumps(tbl))
chk("R11 cpu moved: idle resets", w.orphan_scan(NOW + 75)[0]["idle"], 0)
chk("R11 tracker file", os.path.exists(os.environ["TF_STATE"] + "/watch/orphans.json"), True)
chk("R11 process stays alive (never stopped)", w.pid_exists(901), True)
fin()
PYEOF
PYT "$W1/t_add.py"
# CLI: status --orphans, reap stub (fake table + clock + sessions via the test seams)
mkdir -p "$W1/sess2"; printf '{"pid":111,"sessionId":"S-live"}' > "$W1/sess2/111.json"
cat > "$W1/proc4.json" <<'PEOF'
{"111": {"alive": true},
 "901": {"claudecode": true, "alive": true, "ppid": 1, "parent": "systemd", "sid": "abcdef123456", "start": "7",
         "started": 1000, "args": "node -e setInterval", "cwd": "/work/x", "cpu": 1.0}}
PEOF
export TF_WATCH_PROC="$W1/proc4.json" TF_WATCH_NOW=1000000 TF_WATCH_SESSIONS_DIR="$W1/sess2"
rm -f "$WDIR/orphans.json"
O="$(WT status --orphans)"
has "$O" "pid=901" "status --orphans lists the process"
has "$O" "cmd0=node" "status --orphans cmd0"
has "$O" "sid8=abcdef12" "status --orphans sid8"
has "$O" "cwd=/work/x" "status --orphans cwd"
has "$O" "idle=0/3" "status --orphans idle counter"
has "$(WT status --orphans --json)" '"pid": 901' "status --orphans --json"
rc=0; WT reap 901 --yes >/dev/null || rc=$?; eq "$rc" "6" "reap stub rc 6"
unset TF_WATCH_PROC TF_WATCH_NOW TF_WATCH_SESSIONS_DIR

# registry.json real shape + host filter
cat > "$WDIR/registry.json" <<'REGEOF'
{"tasks": {"real1": {"task": "build", "pid": 99999990, "start": "123456", "host": "hostx", "supervisor": 12,
                     "supervisorStart": "99", "fp": "ab", "cmd": "/usr/bin/make -j4 all"},
           "other": {"task": "x", "pid": 99999991, "start": "5", "host": "elsewhere"},
           "nohost": {"task": "y", "pid": 99999992, "start": "6"}}}
REGEOF
sum2="$(cksum < "$WDIR/registry.json")"
cat > "$W1/t_real.py" <<'PYEOF'
os.environ["TF_WATCH_HOST"] = "hostx"
by = {r["id"]: r for r in w.ingest_registry()}
chk("real shape: foreign host ignored", sorted(by), ["nohost", "real1"])
chk("real shape: pid/start/cmd0", (by["real1"]["pid"], by["real1"]["pidStart"], by["real1"]["cmd0"]), (99999990, "123456", "make"))
chk("real shape: startedAt from file mtime", by["real1"]["startedAt"] > 1e9, True)
chk("real shape: never safeKill", by["real1"]["safeKill"], False)
os.environ["TF_WATCH_HOST"] = "hostx.example.org"
chk("host short-name match", sorted(w.ingest_registry_ids()) if hasattr(w, "ingest_registry_ids") else sorted(r["id"] for r in w.ingest_registry()), ["nohost", "real1"])
os.environ["TF_WATCH_HOST"] = "elsewhere"
chk("other host selects its own", sorted(r["id"] for r in w.ingest_registry()), ["nohost", "other"])
fin()
PYEOF
PYT "$W1/t_real.py"
eq "$(cksum < "$WDIR/registry.json")" "$sum2" "registry.json (real shape) bytes unchanged"
rm -f "$WDIR/registry.json"

# ---- status (harness off: no tree)
export TF_WATCH_HARNESS_ROOT="$W1/nonexistent"
rm -f "$WDIR/registry.json"
S="$(WT status)"; has "$S" "r-ok" "status lists tasks"
eq "$(printf '%s\n' "$S" | grep -c '^r-ok ')" "1" "status: one line per task"
has "$(WT status r-bad)" '"state": "failed"' "status <id> detail"
rc=0; WT status nonexistent-id >/dev/null || rc=$?; eq "$rc" "6" "status unknown id rc 6"
has "$(WT status --sid sidAAAAAAAA)" "r-ok" "status --sid match"
eq "$(WT status --sid nothere | grep -c .)" "0" "status --sid filters"
has "$(WT status --json --sid sidAAAAAAAA)" '"id": "r-ok"' "status --json"
eq "$(WT status --json | python3 -I -c 'import json,sys; print(type(json.load(sys.stdin)).__name__)')" "list" "status json is a list"

# ---- 500 tasks status under 1 s
rm -rf "$WDIR/tasks"; mkdir -p "$WDIR/tasks"
python3 -I - "$WDIR/tasks" <<'PYEOF'
import json, sys, os
for i in range(500):
    p = "%s/t%04d.json" % (sys.argv[1], i)
    fd = os.open(p, os.O_WRONLY | os.O_CREAT, 0o600)
    with os.fdopen(fd, "w") as f:
        json.dump({"id": "t%04d" % i, "source": "run", "sid": "s%d" % (i % 7), "cmd0": "make", "pid": 1, "pgid": 1,
                   "pidStart": "1", "safeKill": False, "deadline": None, "expectSilence": 600, "startedAt": 1.0,
                   "lastOutput": 2.0, "log": None, "state": "running", "stateAt": 1.0, "exit": None, "killed": None,
                   "cpuT": None, "note": ""}, f)
PYEOF
t0=$(python3 -c 'import time; print(time.time())')
cnt="$(WT status | grep -c .)"
t1=$(python3 -c 'import time; print(time.time())')
eq "$cnt" "500" "500 tasks listed"
eq "$(python3 -c "print(1 if $t1-$t0 < 1.0 else 0)")" "1" "500-task status under 1 s"
unset TF_WATCH_HARNESS_ROOT

export TF_STATE="$W1_OLD_STATE"; [ -z "$W1_OLD_STATE" ] && unset TF_STATE
[ -n "$W1_OLD_TEST" ] && export TF_TEST="$W1_OLD_TEST" || unset TF_TEST
rm -rf "$W1"
[ -n "${W1_STANDALONE:-}" ] && echo "v19-watch-core: all $n checks passed"
true
