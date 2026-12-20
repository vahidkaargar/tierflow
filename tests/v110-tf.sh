# TierFlow 1.10 tf dispatcher, pages, init and kill switch checks. Runs standalone (bash tests/v110-tf.sh) or sourced by tests/v110.sh.
# No network, no claude CLI. State lives in a temp dir; nothing outside it is touched.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  TFX_STANDALONE=1
fi
TFX="$(mktemp -d)"
TFX_OLD_STATE="${TF_STATE-}"; TFX_OLD_HOME="${HOME-}"; TFX_OLD_TEST="${TF_TEST-}"
TFX_OLD_COORD="${TF_COORD_DIR-}"
export TF_STATE="$TFX/state" HOME="$TFX/home" TF_TEST=1 TF_COORD_DIR="$TFX/coord"; mkdir -p "$TF_STATE" "$HOME" "$TF_COORD_DIR"; : > "$TF_STATE/.tf-test-marker"
BIN="$D/plugins/tierflow/bin"
TF="$BIN/tf"; TS="$BIN/tf-stop"; EVL="$BIN/tf-events"; MIS="$BIN/tf-mission"
TFC(){ python3 "$TF" "$@"; }
TSC(){ python3 "$TS" "$@"; }
MISC(){ python3 "$MIS" "$@"; }
export TFX_BIN="$BIN"
cat > "$TFX/h.py" <<'PYEOF'
import importlib.machinery, importlib.util, json, os, sys
def lib(name, fname):
    p = os.path.join(os.environ["TFX_BIN"], fname)
    ld = importlib.machinery.SourceFileLoader(name, p)
    sp = importlib.util.spec_from_loader(name, ld)
    m = importlib.util.module_from_spec(sp); ld.exec_module(m); return m
PYEOF
PY(){ python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); exec(sys.argv[2])' "$TFX" "$1" "${@:2}"; }

[ -f "$TF" ] && ok || { echo "FAIL: tf missing"; exit 1; }
[ -f "$TS" ] && ok || { echo "FAIL: tf-stop missing"; exit 1; }
LINE0="TierFlow · 0 jobs running · 0 waiting on you · today 0% of budget · all healthy"

# --- status line, also through a symlink named tierflow
mkdir -p "$TFX/lnk"; ln -s "$TF" "$TFX/lnk/tierflow"
eq "$(TFC status --line)" "$LINE0" "status --line on empty state"
eq "$(python3 "$TFX/lnk/tierflow" status --line)" "$LINE0" "works when invoked as tierflow (symlink)"
eq "$(python3 "$EVL" line)" "$LINE0" "tf-events line agrees"
rc=0; out="$(TFC bogus 2>&1)" || rc=$?
eq "$rc" "6" "unknown command rc"
has "$out" "tierflow status" "usage names a real command"

# --- 20 random seeded event sets: tf status --line matches a hand count
cat > "$TFX/rand.py" <<'PYEOF'
import json, os, random, subprocess, sys, time
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
base, seed = sys.argv[1], int(sys.argv[2])
rnd = random.Random(seed)
st = os.path.join(base, "s%d" % seed)
os.makedirs(os.path.join(st, "events"))
now = time.time()
def day(ts): return time.strftime("%Y-%m-%d", time.localtime(ts))
rows = {}
tokens = 0
run = 0
for i in range(rnd.randint(0, 6)):
    sid = "sess%d" % i
    age = rnd.choice([5, 60, 300, 450, 700, 900, 1100])
    last = rnd.choice(["PreToolUse", "PostToolUse", "Stop", "SessionStart"])
    evs = [("PreToolUse", age + 40)] if rnd.random() < .5 else []
    evs.append((last, age))
    for name, a in evs:
        r = {"ts": now - a, "v": 1, "event": name, "session_id": sid, "project": "p"}
        if name == "Stop":
            r["tokens_in"] = rnd.randint(0, 90000); r["tokens_out"] = rnd.randint(0, 9000)
            if day(r["ts"]) == day(now): tokens += r["tokens_in"] + r["tokens_out"]
        rows.setdefault(day(r["ts"]), []).append(r)
    if last != "Stop" and age < 600: run += 1
for d, rs in rows.items():
    with open(os.path.join(st, "events", d + ".jsonl"), "w") as f:
        for r in rs: f.write(json.dumps(r) + "\n")
wait = 0
for j in range(rnd.randint(0, 3)):
    os.makedirs(os.path.join(st, "missions", "p"), exist_ok=True)
    with open(os.path.join(st, "missions", "p", "m%d.json" % j), "w") as f:
        json.dump({"id": "m%d" % j, "goal": "g%d" % j, "status": "BLOCKED", "steps": {}}, f)
    wait += 1
if rnd.random() < .4:
    os.makedirs(os.path.join(st, "stop")); wait += 1
    json.dump({"reason": "r"}, open(os.path.join(st, "stop", "ALL"), "w"))
want = "TierFlow · %d jobs running · %d waiting on you · today %d%% of budget · all healthy" % (run, wait, tokens * 100 // 2000000)
env = dict(os.environ, TF_STATE=st)
got = subprocess.run([sys.executable, os.path.join(os.environ["TFX_BIN"], "tf"), "status", "--line"], env=env, capture_output=True, text=True).stdout.strip()
js = json.loads(subprocess.run([sys.executable, os.path.join(os.environ["TFX_BIN"], "tf"), "status", "--json"], env=env, capture_output=True, text=True).stdout)
nw = json.loads(subprocess.run([sys.executable, os.path.join(os.environ["TFX_BIN"], "tf"), "now", "--json"], env=env, capture_output=True, text=True).stdout)
print("OK" if (got == want and js == nw and js["jobs_running"] == run) else "BAD seed %d: got [%s] want [%s]" % (seed, got, want))
PYEOF
bad=""
for s in $(seq 1 20); do
  r="$(python3 -I "$TFX/rand.py" "$TFX/rnd" "$s" 2>&1)"
  [ "$r" = "OK" ] || bad="$bad $r"
done
eq "$bad" "" "20 random event sets: status --line, status --json, now --json match the hand count"

# --- now and status agree; text sections; html escapes
mkdir -p "$TF_STATE/missions/p" "$TF_STATE/stop"
printf '%s' '{"id":"m9","goal":"Fix <script>alert(1)</script> now","status":"BLOCKED","steps":{}}' > "$TF_STATE/missions/p/m9.json"
printf '%s' '{"id":"m8","goal":"Ship the thing","status":"DONE","steps":{"S1":{"state":"pass","pr":"https://example.org/pr/1"}}}' > "$TF_STATE/missions/p/m8.json"
printf '%s' '{"ts":1,"reason":"owner pause","by":"owner"}' > "$TF_STATE/stop/ALL"
NOW_OUT="$(TFC now)"; ST_OUT="$(TFC status)"
has "$NOW_OUT" "Needs you" "now: Needs you section"
has "$NOW_OUT" "Recommended:" "now: recommended answer"
has "$NOW_OUT" "owner pause" "now: stop reason shown"
has "$NOW_OUT" "Done today" "now: Done today section"
has "$NOW_OUT" "https://example.org/pr/1" "now: PR shown"
case "$ST_OUT" in "TierFlow · 0 jobs running · 2 waiting on you"*) ok;; *) echo "FAIL: status first line: $ST_OUT"; exit 1;; esac
has "$ST_OUT" "$NOW_OUT" "status text contains the now text"
eq "$(TFC status --json | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["waiting"])')" "2" "status --json waiting count"
eq "$(TFC status --json)" "$(TFC now --json)" "status --json equals now --json"
P_OUT="$(TFC open --print-path)"; eq "$?" "0" "open --print-path rc"
eq "$P_OUT" "$TF_STATE/now.html" "open --print-path prints the page path"
HTML="$(cat "$TF_STATE/now.html")"
has "$HTML" "&lt;script&gt;alert(1)&lt;/script&gt;" "html escapes the script in a goal"
case "$HTML" in *"<script"*|*"onerror"*|*"javascript:"*) echo "FAIL: html has script"; exit 1;; *) ok;; esac
has "$HTML" "Needs you" "html has Needs you"
# open: not under TF_TEST; fake opener when TF_TEST is off
mkdir -p "$TFX/fakebin"
for b in open xdg-open; do printf '#!/bin/sh\necho "$@" >> "%s/open.log"\n' "$TFX" > "$TFX/fakebin/$b"; chmod +x "$TFX/fakebin/$b"; done
TFC open >/dev/null; eq "$(cat "$TFX/open.log" 2>/dev/null)" "" "tf open does not launch anything under TF_TEST"
env -u TF_TEST PATH="$TFX/fakebin:$PATH" python3 "$TF" open >/dev/null
has "$(cat "$TFX/open.log" 2>/dev/null)" "now.html" "tf open launches the opener outside TF_TEST"
rm -rf "$TF_STATE/missions" "$TF_STATE/stop" "$TF_STATE/now.html"

# --- switch / undo
# 1.11+: tf switch and tf undo hand over to tf-switch and tf-undo
out="$(TFC switch show 2>&1)"; has "$out" "merge-main" "tf switch show lists the switches"
rc=0; out="$(TFC undo list 2>&1)" || rc=$?
case "$rc" in 0|3) ok;; *) echo "FAIL: tf undo list rc $rc: $out"; exit 1;; esac
rc=0; out="$(TFC switch deploy off </dev/null 2>&1)" || rc=$?
eq "$rc" "6" "tf switch change refused without a terminal"

# --- tf init: one step per call, exact format
mkdir -p "$TFX/repoA/sub" "$TFX/repoB"
git -C "$TFX/repoA" init -q 2>/dev/null; git -C "$TFX/repoB" init -q 2>/dev/null
printf '#!/bin/sh\necho "wrote .tierflow/capabilities.json"\n' > "$TFX/doctor.sh"; chmod +x "$TFX/doctor.sh"
export TF_INIT_DOCTOR="$TFX/doctor.sh"
echo '{"Peer":{}}' > "$TFX/ts0.json"
echo '{"Peer":{"a":{"HostName":"x"},"b":{"HostName":"y"}}}' > "$TFX/ts2.json"
export TF_INIT_TAILSCALE_JSON="$TFX/ts0.json"
INIT(){ ( cd "$TFX/repoA/sub" && python3 "$TF" init "$@" 2>&1 ); }
steps_in(){ printf '%s\n' "$1" | grep -c '^\[Step [0-9]/5\]'; }
words_ok(){ [ "$(printf '%s' "$1" | wc -w)" -le 80 ]; }
out="$(INIT)"; rc=$?
eq "$rc" "0" "init step 1 rc"
has "$out" "[Step 1/5]" "init: step 1 header"
has "$out" "Action:" "init: Action line"
has "$out" "Check:" "init: Check line"
has "$out" "Reply:" "init: Reply line"
has "$out" "TierFlow found: repoA" "init: found the project (git root, not the sub folder)"
eq "$(steps_in "$out")" "1" "init: exactly one step per call"
words_ok "$out" && ok || { echo "FAIL: init step 1 too long"; exit 1; }
out="$(INIT done)"
has "$out" "[Step 2/5]" "init: done moves to step 2"
has "$out" "this machine only" "init: no tailscale peers -> this machine only"
eq "$(steps_in "$out")" "1" "init: one step after done"
out="$(INIT back)"; has "$out" "[Step 1/5]" "init: back returns to step 1"
out="$(INIT back)"; has "$out" "[Step 1/5]" "init: back at step 1 stays"
INIT done >/dev/null
out="$(INIT done)"; has "$out" "[Step 3/5]" "init: step 3"
rc=0; out="$(INIT done)" || rc=$?
eq "$rc" "3" "init: step 3 done without a preset waits"
has "$out" "[Step 3/5]" "init: still on step 3"
rc=0; out="$(INIT preset careful </dev/null)" || rc=$?
eq "$rc" "6" "init: preset refused without a TTY"
has "$out" "terminal" "init: preset says it needs a real terminal (tf-switch gate)"
[ ! -e "$TF_STATE/preset.json" ] && ok || { echo "FAIL: preset written without TTY"; exit 1; }
cat > "$TFX/ptyrun.py" <<'PYEOF'
import os, pty, subprocess, sys, time
word, cwd = sys.argv[1], sys.argv[2]
cmd = sys.argv[3:]
m, s = pty.openpty()
p = subprocess.Popen(cmd, stdin=s, stdout=s, stderr=s, cwd=cwd, close_fds=True)
os.close(s)
time.sleep(0.6)
os.write(m, (word + "\n").encode())
out = b""
end = time.time() + 10
while time.time() < end:
    try:
        d = os.read(m, 4096)
    except OSError:
        break
    if not d: break
    out += d
p.wait()
sys.stdout.write(out.decode("utf-8", "replace"))
sys.exit(p.returncode)
PYEOF
rc=0; python3 "$TFX/ptyrun.py" wrong "$TFX/repoA/sub" python3 "$TF" init preset careful >/dev/null || rc=$?
eq "$rc" "6" "init: wrong typed word refused on a TTY"
[ ! -e "$TF_STATE/preset.json" ] && ok || { echo "FAIL: preset written on wrong word"; exit 1; }
rc=0; : > "$TF_STATE/.tf-test-marker"; TF_TEST=1 TF_SWITCH_PROC=bash TF_OWNER_NONCE=careful python3 "$TFX/ptyrun.py" careful "$TFX/repoA/sub" python3 "$TF" init preset careful >/dev/null || rc=$?
eq "$rc" "0" "init: preset accepted on a TTY with the typed word"
eq "$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["preset"])' "$TF_STATE/preset.json")" "careful" "init: preset.json written"
out="$(INIT done)"; has "$out" "[Step 4/5]" "init: step 4"
eq "$(steps_in "$out")" "1" "init: one step"
rc=0; out="$(INIT done)" || rc=$?
eq "$rc" "3" "init: step 4 done without a goal waits"
out="$(INIT goal 'Make the <b>build</b> faster')"; rc=$?
eq "$rc" "0" "init goal rc"
MF="$(ls "$TF_STATE"/missions/repoA/*.json 2>/dev/null | head -1)"
[ -n "$MF" ] && ok || { echo "FAIL: init goal made no mission"; exit 1; }
has "$(cat "$MF")" "Make the <b>build</b> faster" "mission holds the goal"
out="$(INIT done)"; has "$out" "[Step 5/5]" "init: step 5"
rc=0; out="$(INIT done)" || rc=$?
eq "$rc" "3" "init: step 5 waits for an event with the workflow id"
WF="$(basename "$MF" .json)"
PY 'import h
h.lib("e","tf-events").append({"event":"PreToolUse","session_id":"sx","workflow_id":sys.argv[3],"project":"repoA"})' "$WF"
rc=0; out="$(INIT done)" || rc=$?
eq "$rc" "0" "init: step 5 done once an event is seen"
has "$out" "ready" "init: finished message"
KEYS="$(python3 -I -c 'import json,os,sys;d=json.load(open(sys.argv[1]));print(list(d)==[os.path.realpath(sys.argv[2])], d[list(d)[0]]["done"])' "$TF_STATE/init.json" "$TFX/repoA")"
eq "$KEYS" "True True" "init.json keyed by project root, marked done"
has "$(python3 -I "$EVL" tail --n 30 | grep tf.init | head -1)" "tf.init" "init emits tf.init events"
INIT reset >/dev/null
eq "$(python3 -I -c 'import json,sys;print(len(json.load(open(sys.argv[1]))))' "$TF_STATE/init.json")" "0" "init reset clears this project"
export TF_INIT_TAILSCALE_JSON="$TFX/ts2.json"
out="$( cd "$TFX/repoB" && python3 "$TF" init done 2>&1 )"
has "$out" "[Step 2/5]" "init: second project, step 2"
has "$out" "2 other machines" "init: tailscale peers counted"

# --- kill switch: tf-stop
rc=0; out="$(TSC --status)" || rc=$?
eq "$rc" "0" "tf-stop --status rc (running)"
has "$out" "running" "tf-stop --status says running"
cat > "$TFX/job.py" <<'PYEOF'
import json, os, subprocess, sys, time
import h
w = h.lib("tfw", "tf-watch")
p = subprocess.Popen(["sleep", "300"], start_new_session=True)
alive, start = w.real_proc(p.pid)
t = {"id": "w0a1b2c", "source": "run", "state": "running", "sid": "s", "cmd0": "sleep", "pid": p.pid, "pgid": p.pid,
     "pidStart": start, "safeKill": True, "deadline": None, "startedAt": time.time(), "cwd": os.getcwd()}
os.makedirs(w.TASKS, exist_ok=True)
w.save_task(t)
r = subprocess.run([sys.executable, os.path.join(os.environ["TFX_BIN"], "tf-stop"), "--all", "--reason", "test stop"], capture_output=True, text=True)
end = time.time() + 20
while p.poll() is None and time.time() < end: time.sleep(0.1)
print(r.returncode, p.poll(), r.stdout.strip().replace("\n", " | "))
PYEOF
out="$(PY 'exec(open(sys.argv[3]).read())' "$TFX/job.py" 2>&1)"
case "$out" in "0 -15 "*) ok;; *) echo "FAIL: tf-stop --all did not SIGTERM the tracked job: $out"; exit 1;; esac
has "$out" "1 running job" "tf-stop says how many jobs it stopped"
eq "$(python3 -I -c 'import json,sys;d=json.load(open(sys.argv[1]));print(d["reason"], "ts" in d, "by" in d)' "$TF_STATE/stop/ALL")" "test stop True True" "stop/ALL has reason, ts, by"
rc=0; out="$(TSC --status)" || rc=$?
has "$out" "test stop" "tf-stop --status shows the reason"
has "$(python3 -I "$EVL" tail --n 50 | grep tf.stop | head -1)" "tf.stop" "tf.stop event written"
has "$(TFC now)" "TierFlow is stopped" "stop shows in Needs you"
rc=0; out="$(TSC --resume </dev/null 2>&1)" || rc=$?
eq "$rc" "6" "resume without a TTY rc 6"
[ -e "$TF_STATE/stop/ALL" ] && ok || { echo "FAIL: resume without TTY cleared the stop"; exit 1; }
rc=0; TFC stop --resume </dev/null >/dev/null 2>&1 || rc=$?
eq "$rc" "6" "tf stop --resume without a TTY rc 6 too"
rc=0; python3 "$TFX/ptyrun.py" nope "$TFX" python3 "$TS" --resume >/dev/null || rc=$?
eq "$rc" "6" "resume with the wrong word rc 6"
[ -e "$TF_STATE/stop/ALL" ] && ok || { echo "FAIL: wrong word cleared the stop"; exit 1; }
rc=0; TF_TEST=1 TF_SWITCH_PROC=bash TF_OWNER_NONCE=resume python3 "$TFX/ptyrun.py" resume "$TFX" python3 "$TS" --resume >/dev/null || rc=$?
eq "$rc" "0" "resume with a TTY and the typed word rc 0"
[ ! -e "$TF_STATE/stop/ALL" ] && ok || { echo "FAIL: resume left the stop file"; exit 1; }
# one session; a hostile id never becomes a path
TSC '../../evil id' --reason "one" >/dev/null; eq "$?" "0" "tf-stop <sid> rc"
eq "$(find "$TF_STATE" -name 'evil*' | wc -l | tr -d ' ')" "0" "no file named from a hostile session id outside stop/"
eq "$(ls "$TF_STATE/stop" | wc -l | tr -d ' ')" "1" "one stop file for one session"
eq "$(PY 'import h; e = h.lib("e","tf-events"); print(e.stopped(sys.argv[3]), e.stopped("other"))' '../../evil id')" "one None" "stopped() sees only that session"
rm -rf "$TF_STATE/stop"
rc=0; out="$(TSC 2>&1)" || rc=$?
eq "$rc" "6" "tf-stop without a target rc 6"

# --- tf-mission refuses step doing while stopped
export TF_PROJECT=mp
MISC new "stop test" >/dev/null
MISC step S1 todo >/dev/null; eq "$?" "0" "step todo works"
mkdir -p "$TF_STATE/stop"; printf '%s' '{"ts":1,"reason":"owner pause","by":"owner"}' > "$TF_STATE/stop/ALL"
rc=0; out="$(MISC step S1 doing 2>&1)" || rc=$?
eq "$rc" "6" "step doing refused while stopped"
has "$out" "stopped" "refusal says why"
has "$out" "tf-stop --resume" "refusal names the owner action"
case "$(MISC show --json | python3 -I -c 'import json,sys;print(json.load(sys.stdin)["steps"]["S1"]["state"])')" in todo) ok;; *) echo "FAIL: refused call changed the step"; exit 1;; esac
rc=0; MISC step S1 blocked >/dev/null 2>&1 || rc=$?
eq "$rc" "0" "other step states still work while stopped"
rm -f "$TF_STATE/stop/ALL"
rc=0; MISC step S1 doing >/dev/null 2>&1 || rc=$?
eq "$rc" "0" "step doing works again after resume"
printf '%s' '{"ts":1,"reason":"one session","by":"owner"}' > "$TF_STATE/stop/sess-77"
rc=0; CLAUDE_CODE_SESSION_ID=sess-77 MISC step S2 doing >/dev/null 2>&1 || rc=$?
eq "$rc" "6" "step doing refused for a stopped session"
rc=0; CLAUDE_CODE_SESSION_ID=sess-78 MISC step S2 doing >/dev/null 2>&1 || rc=$?
case "$rc" in 0|2) ok;; *) echo "FAIL: other session wrongly refused rc=$rc"; exit 1;; esac
unset TF_PROJECT

# --- speed and hygiene
t0="$(python3 -c 'import time;print(time.time())')"
for i in 1 2 3 4 5 6 7 8; do TFC status --line >/dev/null; done
t1="$(python3 -c 'import time;print(time.time())')"
python3 -I -c 'import sys; sys.exit(0 if (float(sys.argv[2])-float(sys.argv[1]))/8 < 0.5 else 1)' "$t0" "$t1" && ok || { echo "FAIL: tf status --line avg over 500 ms"; exit 1; }
for f in "$TF" "$TS"; do
  if grep -En '/Users/|/home/[a-z]|\.ts\.net|trig_|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' "$f" >/dev/null 2>&1; then echo "FAIL: $f has a path, host or ip"; exit 1; fi
  ok
done

rm -rf "$TFX"
if [ -n "$TFX_OLD_STATE" ]; then export TF_STATE="$TFX_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$TFX_OLD_HOME" ]; then export HOME="$TFX_OLD_HOME"; else unset HOME; fi
if [ -n "$TFX_OLD_TEST" ]; then export TF_TEST="$TFX_OLD_TEST"; else unset TF_TEST; fi
if [ -n "$TFX_OLD_COORD" ]; then export TF_COORD_DIR="$TFX_OLD_COORD"; else unset TF_COORD_DIR; fi
unset TFX_BIN TF_INIT_DOCTOR TF_INIT_TAILSCALE_JSON
if [ -n "${TFX_STANDALONE-}" ]; then echo "v110-tf: $n checks passed"; fi
