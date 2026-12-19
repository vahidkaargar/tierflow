# TierFlow 1.10 tf-watch-guard checks. Runs standalone (bash tests/v110-guard.sh) or sourced by tests/v110.sh.
# Fake clock, fake process table, temp git repos. No network, no claude CLI.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  GD_STANDALONE=1
fi
GD="$(mktemp -d)"
GD_OLD_STATE="${TF_STATE-}"; GD_OLD_TEST="${TF_TEST-}"; GD_OLD_PROC="${TF_WATCH_PROC-}"; GD_OLD_NOW="${TF_WATCH_NOW-}"
export TF_TEST=1
mkdir -p "$GD/bin"
cp "$D/plugins/tierflow/bin/tf-watch-guard" "$GD/bin/tf-watch-guard" 2>/dev/null || true
# stub tf-events: records every event line, so the test sees tf.guard events without the real library
cat > "$GD/bin/tf-events" <<'EOF'
import json, os
def append(rec):
    with open(os.environ["GD_EVENTS"], "a") as f:
        f.write(json.dumps(rec) + "\n")
EOF
export GD_EVENTS="$GD/events.jsonl"
cat > "$GD/t.py" <<'EOF'
import importlib.machinery, importlib.util, json, os, shutil, subprocess, sys, tempfile
n = 0
def check(cond, msg):
    global n
    if not cond:
        print("FAIL: " + msg); sys.exit(1)
    n += 1
T = 1000000.0
GD = os.environ["GD"]
loader = importlib.machinery.SourceFileLoader("g", os.path.join(GD, "bin", "tf-watch-guard"))
spec = importlib.util.spec_from_loader("g", loader); g = importlib.util.module_from_spec(spec); loader.exec_module(g)
class Core:
    def __init__(self): self.rows = []
    def append_finding(self, tid, sid, pat, sev, line, ts): self.rows.append((tid, sid, pat, sev, line, ts)); return len(self.rows)
def fresh():
    st = tempfile.mkdtemp(dir=GD); os.environ["TF_STATE"] = st
    os.makedirs(st + "/heartbeats"); os.makedirs(st + "/watch/tasks")
    json.dump({"100": {"alive": True, "claudecode": True, "state": "S"}}, open(GD + "/proc.json", "w"))
    os.environ["TF_WATCH_PROC"] = GD + "/proc.json"
    return st
def proc(state, alive=True):
    json.dump({"100": {"alive": alive, "claudecode": True, "state": state}}, open(GD + "/proc.json", "w"))
def hb(st, sid="s1", **kw):
    d = {"sid": sid, "pid": 100, "cwd": GD + "/nowhere", "project": "demo", "agent": "main", "state": "busy", "tool": None,
         "tool_since": None, "last_beat": T, "tokens_total": 0, "first_ts": T - 4000, "mission": None, "step": None}
    d.update(kw); json.dump(d, open("%s/heartbeats/%s.json" % (st, sid), "w"))
def touch(path, ts):
    open(path, "a").close(); os.utime(path, (ts, ts))
def pats(core): return [r[2] for r in core.rows]

# 1. in a tool 9 min with a growing log: nothing
st = fresh(); core = Core()
log = st + "/watch/logs-x.log"; touch(log, T - 5)
json.dump({"id": "t1", "sid": "s1", "state": "running", "log": log, "startedAt": T - 600, "lastOutput": T - 5}, open(st + "/watch/tasks/t1.json", "w"))
hb(st, state="in_tool", tool="Bash", tool_since=T - 540, last_beat=T - 540)
check(g.step(core, T) == [] and core.rows == [], "9 min in flight with growing log must stay quiet")
# 2. idle session, silent 1 hour: nothing
st = fresh(); core = Core(); hb(st, state="idle", last_beat=T - 3600)
check(g.step(core, T) == [] and core.rows == [], "idle session must stay quiet")
# 3. busy, no beat 181 s, process stopped (T): flagged once
st = fresh(); core = Core(); proc("T")
tr = GD + "/tr1.jsonl"; touch(tr, T - 500); os.environ["TF_GUARD_TRANSCRIPTS"] = GD
os.replace(tr, GD + "/s1.jsonl")
hb(st, last_beat=T - 181)
r = g.step(core, T)
check(pats(core) == ["worker-stall"] and core.rows[0][3] == 3, "stall flagged with sev 3: %r" % core.rows)
check("stopped" in core.rows[0][4], "stall line names the stopped process")
check(g.step(core, T + 15) == [] and len(core.rows) == 1, "no second finding for the same episode")
ev = [json.loads(l) for l in open(os.environ["GD_EVENTS"])]
check(ev and ev[-1]["event"] == "tf.guard" and ev[-1]["verdict"] == "worker-stall", "tf.guard event written")
# a new beat then a new stall is a new state change
hb(st, last_beat=T + 100)
check(g.step(core, T + 100 + 190) != [] and len(core.rows) == 2, "new episode after a new beat is reported")
# 3b. 100 s without a beat: quiet. Transcript grew after the beat: quiet.
st = fresh(); core = Core(); hb(st, last_beat=T - 100)
check(g.step(core, T) == [], "100 s is not a stall")
st = fresh(); core = Core(); touch(GD + "/s1.jsonl", T - 20); hb(st, last_beat=T - 400)
check(g.step(core, T) == [], "growing transcript is not a stall")
touch(GD + "/s1.jsonl", T - 900)
# 3c. new commit since the last beat: quiet
repo = GD + "/repo"; os.makedirs(repo)
env = dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@e.x", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@e.x",
           GIT_COMMITTER_DATE="@%d +0000" % (T - 50), GIT_AUTHOR_DATE="@%d +0000" % (T - 50))
subprocess.run(["git", "init", "-q", repo], check=True); open(repo + "/a", "w").write("x")
subprocess.run(["git", "-C", repo, "add", "a"], check=True); subprocess.run(["git", "-C", repo, "commit", "-qm", "work"], check=True, env=env)
st = fresh(); core = Core(); hb(st, last_beat=T - 400, cwd=repo)
check(g.step(core, T) == [], "new commit is not a stall")
# 3d. dead process: nothing
st = fresh(); core = Core(); proc("S", alive=False); hb(st, last_beat=T - 900)
check(g.step(core, T) == [], "dead process is not reported as a stall")
# 4. hang: 601 s no output -> hang, 599 s -> quiet
for secs, want in ((599, []), (601, ["worker-hang"])):
    st = fresh(); core = Core(); hb(st, state="in_tool", tool="Bash", tool_since=T - secs, last_beat=T - secs)
    g.step(core, T); check(pats(core) == want, "hang at %d s: %r" % (secs, core.rows))
# 4b. watched run with its own deadline (700 s): limit 770 s
for secs, want in ((750, []), (780, ["worker-hang"])):
    st = fresh(); core = Core()
    json.dump({"id": "t2", "sid": "s1", "state": "running", "deadline": T - secs + 700, "startedAt": T - secs, "log": None},
              open(st + "/watch/tasks/t2.json", "w"))
    hb(st, state="in_tool", tool="Bash", tool_since=T - secs, last_beat=T - secs)
    g.step(core, T); check(pats(core) == want, "deadline x1.1 at %d s: %r" % (secs, core.rows))
# 5. loop guard: loop count 3 writes the stop file
st = fresh(); core = Core(); hb(st, last_beat=T - 5)
os.makedirs(st + "/events/.loop"); json.dump({"loop_count": 3}, open(st + "/events/.loop/s1.json", "w"))
g.step(core, T)
check(pats(core) == ["loop-guard"], "loop count 3: %r" % core.rows)
sf = json.load(open(st + "/stop/s1")); check(sf["by"] == "guard" and "3 times" in sf["reason"], "stop file written with reason")
check(g.step(core, T + 15) == [], "loop guard fires once")
# 5b. loop count 2 is fine
st = fresh(); core = Core(); hb(st, last_beat=T - 5)
os.makedirs(st + "/events/.loop"); json.dump({"loop_count": 2}, open(st + "/events/.loop/s1.json", "w"))
check(g.step(core, T) == [] and not os.path.exists(st + "/stop/s1"), "loop count 2 is quiet")
# 5c. step failed on attempt 3
st = fresh(); core = Core(); hb(st, last_beat=T - 5, mission="m1", step="S2")
os.makedirs(st + "/missions/demo")
json.dump({"id": "m1", "status": "IN_PROGRESS", "steps": {"S2": {"state": "fail", "attempt": "3"}}}, open(st + "/missions/demo/m1.json", "w"))
g.step(core, T); check(pats(core) == ["loop-guard"] and os.path.exists(st + "/stop/s1"), "attempt 3 with fail stops the session")
st = fresh(); core = Core(); hb(st, last_beat=T - 5, mission="m1", step="S2")
os.makedirs(st + "/missions/demo")
json.dump({"id": "m1", "status": "IN_PROGRESS", "steps": {"S2": {"state": "fail", "attempt": "2"}}}, open(st + "/missions/demo/m1.json", "w"))
check(g.step(core, T) == [], "attempt 2 is quiet")
# 5d. tokens 80% of the tier budget with no commit since first_ts
for tok, agent, want in ((160000, "main", ["loop-guard"]), (159000, "main", []), (40000, "haiku", ["loop-guard"]), (39000, "haiku", [])):
    st = fresh(); core = Core(); hb(st, last_beat=T - 5, tokens_total=tok, agent=agent)
    g.step(core, T); check(pats(core) == want, "tokens %d %s: %r" % (tok, agent, core.rows))
st = fresh(); core = Core(); hb(st, last_beat=T - 5, tokens_total=170000, cwd=repo, first_ts=T - 4000)
check(g.step(core, T) == [], "a commit since the start resets the token rule")
# 6. drift
def mission(st, files, goal):
    os.makedirs(st + "/missions/demo", exist_ok=True)
    json.dump({"id": "m9", "status": "IN_PROGRESS", "goal": goal, "root": GD + "/drepo", "session": "s1",
               "steps": {"S1": {"state": "doing", "files": files}}}, open(st + "/missions/demo/m9.json", "w"))
def commit(files, subject):
    d = GD + "/drepo"
    if not os.path.isdir(d):
        os.makedirs(d); subprocess.run(["git", "init", "-q", d], check=True)
    for f in files:
        os.makedirs(os.path.dirname(os.path.join(d, f)), exist_ok=True); open(os.path.join(d, f), "w").write(subject)
    subprocess.run(["git", "-C", d, "add", "-A"], check=True)
    subprocess.run(["git", "-C", d, "commit", "-qm", subject], check=True, env=dict(os.environ, GIT_AUTHOR_NAME="t", GIT_AUTHOR_EMAIL="t@e.x", GIT_COMMITTER_NAME="t", GIT_COMMITTER_EMAIL="t@e.x"))
st = fresh(); core = Core(); shutil.rmtree(GD + "/drepo", ignore_errors=True)
commit(["docs/a.md", "docs/b.md", "ops/c.sh"], "tidy unrelated things")
mission(st, "src/", "build the login page")
sc = g.evaluate_mission(json.load(open(st + "/missions/demo/m9.json")), g.conf())
check(sc["drift"] and sc["outside"] == 1.0, "drift detected: %r" % sc)
r = g.step(core, T)
check(pats(core) == ["goal-drift"] and core.rows[0][3] == 1, "goal-drift finding is advice only (sev 1)")
check(not os.path.exists(st + "/stop"), "drift writes no stop file")
check(g.step(core, T + 60) == [] and len(core.rows) == 1, "drift checked once per 30 min")
check(len(g.step(core, T + 1900)) == 1, "drift checked again after 30 min")
# on track: commit words match the goal and files inside scope
st = fresh(); core = Core(); shutil.rmtree(GD + "/drepo", ignore_errors=True); commit(["src/login.py", "src/page.py"], "build the login page form")
mission(st, "src/", "build the login page")
sc = g.evaluate_mission(json.load(open(st + "/missions/demo/m9.json")), g.conf())
check(not sc["drift"], "mixed commits with scope files are not drift: %r" % sc)
# unsure case + model seam
st = fresh(); core = Core()
shutil.rmtree(GD + "/drepo", ignore_errors=True)
commit(["src/a", "src/b", "src/c", "docs/x", "docs/y"], "update stuff")
mission(st, "src/", "refactor the billing module")
m = json.load(open(st + "/missions/demo/m9.json"))
c = g.conf(); sc = g.evaluate_mission(m, c)
check(not sc["drift"] and sc["unsure"], "unsure score is not drift without the model: %r" % sc)
json.dump({"drift_model": True}, open(st + "/guard.json", "w"))
os.environ["TF_DRIFT_CMD"] = "echo drift"
check(g.evaluate_mission(m, g.conf())["drift"], "model says drift on an unsure score")
os.environ["TF_DRIFT_CMD"] = "false"
check(not g.evaluate_mission(m, g.conf())["drift"], "model failure keeps the plain result")
os.environ["TF_DRIFT_CMD"] = "echo garbage"
check(not g.evaluate_mission(m, g.conf())["drift"], "unreadable model answer keeps the plain result")
del os.environ["TF_DRIFT_CMD"]
print("CHECKS %d" % n)
EOF
if [ -f "$GD/bin/tf-watch-guard" ]; then
  out="$(GD="$GD" python3 -I "$GD/t.py" 2>&1)"; rc=$?
  eq "$rc" "0" "guard rules ($out)"
  case "$out" in *"CHECKS "*) n=$((n + ${out##*CHECKS }));; *) echo "FAIL: guard test printed no count: $out"; exit 1;; esac
else
  echo "FAIL: tf-watch-guard missing"; exit 1
fi

# CLI: scan --json reports a stalled worker, writes nothing without --apply
export TF_STATE="$GD/cli"; mkdir -p "$TF_STATE/heartbeats"
export TF_WATCH_NOW=2000000 TF_WATCH_PROC="$GD/proc.json"
printf '{"100":{"alive":true,"claudecode":true,"state":"T"}}' > "$GD/proc.json"
printf '{"sid":"c1","pid":100,"cwd":"/nonexistent","project":"demo","agent":"main","state":"busy","last_beat":1999800,"tokens_total":0,"first_ts":1990000}' > "$TF_STATE/heartbeats/c1.json"
out="$(python3 -I "$D/plugins/tierflow/bin/tf-watch-guard" scan --json 2>&1)"; rc=$?
eq "$rc" "0" "scan rc"
has "$out" '"pattern": "worker-stall"' "scan json names the rule"
[ ! -e "$TF_STATE/guard" ] && [ ! -e "$TF_STATE/stop" ] && [ ! -e "$TF_STATE/watch/findings.jsonl" ] && ok || { echo "FAIL: scan without --apply wrote state"; exit 1; }
out="$(python3 -I "$D/plugins/tierflow/bin/tf-watch-guard" scan 2>&1)"; rc=$?
has "$out" "worker-stall" "scan text names the rule"
out="$(python3 -I "$D/plugins/tierflow/bin/tf-watch-guard" scan --apply 2>&1)"; rc=$?
eq "$rc" "0" "scan --apply rc"
has "$(cat "$TF_STATE/watch/findings.jsonl" 2>/dev/null)" "worker-stall" "scan --apply writes the finding"
out="$(python3 -I "$D/plugins/tierflow/bin/tf-watch-guard" drift --json 2>&1)"; rc=$?
eq "$rc" "0" "drift rc"
eq "$out" "[]" "drift with no mission"
rc=0; python3 -I "$D/plugins/tierflow/bin/tf-watch-guard" bogus >/dev/null 2>&1 || rc=$?
eq "$rc" "6" "usage rc"

rm -rf "$GD"
if [ -n "$GD_OLD_STATE" ]; then export TF_STATE="$GD_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$GD_OLD_TEST" ]; then export TF_TEST="$GD_OLD_TEST"; else unset TF_TEST; fi
if [ -n "$GD_OLD_PROC" ]; then export TF_WATCH_PROC="$GD_OLD_PROC"; else unset TF_WATCH_PROC; fi
if [ -n "$GD_OLD_NOW" ]; then export TF_WATCH_NOW="$GD_OLD_NOW"; else unset TF_WATCH_NOW; fi
unset GD_EVENTS TF_GUARD_TRANSCRIPTS TF_DRIFT_CMD
if [ -n "${GD_STANDALONE-}" ]; then echo "v110-guard: $n checks passed"; fi
