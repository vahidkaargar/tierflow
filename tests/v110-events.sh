# TierFlow 1.10 event log + pulse hook checks. Runs standalone (bash tests/v110-events.sh) or sourced by tests/v110.sh.
# No network, no claude CLI. State lives in a temp dir; nothing outside it is touched.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  EV_STANDALONE=1
fi
EV="$(mktemp -d)"
# decisions are read per repo from the working folder: point them at an empty folder so the checkout is never read
EV_OLD_COORD="${TF_COORD_DIR-}"; export TF_COORD_DIR="$EV/nocoord"
EV_OLD_STATE="${TF_STATE-}"; EV_OLD_HOME="${HOME-}"; EV_OLD_TEST="${TF_TEST-}"
export TF_STATE="$EV/state" HOME="$EV/home"; mkdir -p "$TF_STATE" "$HOME"
P="$D/plugins/tierflow/hooks/tf-pulse.py"
LIB="$D/plugins/tierflow/bin/tf-events"
PULSE(){ python3 "$P" "$@"; }
# $1 = python body; the lib is loaded as `ev`, helper dir is on sys.path
cat > "$EV/h.py" <<'PYEOF'
import importlib.machinery, importlib.util, json, os, sys
def load():
    p = os.environ["EV_LIB"]
    ld = importlib.machinery.SourceFileLoader("tf_events_t", p)
    sp = importlib.util.spec_from_loader("tf_events_t", ld)
    m = importlib.util.module_from_spec(sp); ld.exec_module(m); return m
def lines(state):
    out = []
    d = os.path.join(state, "events")
    if not os.path.isdir(d): return out
    for nm in sorted(os.listdir(d)):
        if nm.endswith(".jsonl"):
            with open(os.path.join(d, nm)) as f:
                out += [json.loads(x) for x in f if x.strip()]
    return out
PYEOF
export EV_LIB="$LIB"
PY(){ python3 -I -c 'import sys; sys.path.insert(0, sys.argv[1]); exec(sys.argv[2])' "$EV" "$1" "${@:2}"; }

[ -f "$P" ] && ok || { echo "FAIL: tf-pulse.py missing"; exit 1; }
[ -f "$LIB" ] && ok || { echo "FAIL: tf-events missing"; exit 1; }

# --- one event per hook, full field set, subagent logged
FIELDS="ts v event session_id trace_id span_id parent_span_id project workflow_id task_id agent model model_version tokens_in tokens_out tool latency_ms retry_count loop_count repeat_hash eval_score verdict status failed"
J(){ python3 -I -c 'import json,sys; print(json.dumps(json.loads(sys.argv[1])))' "$1"; }
printf '%s' '{"session_id":"s1","transcript_path":"/nonexistent/t.jsonl","cwd":"/work/proj","hook_event_name":"SessionStart","source":"startup"}' | PULSE session-start >"$EV/o1"; eq "$?" "0" "session-start rc"
printf '%s' '{"session_id":"s1","cwd":"/work/proj","hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/work/proj/a.txt"},"tool_use_id":"toolu_A"}' | PULSE pre >"$EV/o2"; eq "$?" "0" "pre rc"
eq "$(cat "$EV/o1" "$EV/o2")" "" "allowed calls print nothing"
printf '%s' '{"session_id":"s1","cwd":"/work/proj","hook_event_name":"PostToolUse","tool_name":"Read","tool_input":{"file_path":"/work/proj/a.txt"},"tool_response":{"ok":1},"tool_use_id":"toolu_A"}' | PULSE post
printf '%s' '{"session_id":"s1","cwd":"/work/proj","hook_event_name":"SubagentStop","agent_id":"ag9","agent_type":"tierflow:builder","agent_transcript_path":"/nonexistent/a.jsonl","stop_hook_active":false}' | PULSE subagent-stop
printf '%s' '{"session_id":"s1","cwd":"/work/proj","hook_event_name":"Stop","stop_hook_active":false,"transcript_path":"/nonexistent/t.jsonl"}' | PULSE stop
out="$(PY 'import h,sys
want = sys.argv[3].split()
ev = [r for r in h.lines(h.os.environ["TF_STATE"])]
names = [r["event"] for r in ev]
print(",".join(names))
for r in ev:
    miss = set(want) ^ set(r)
    if miss: print("FIELDS", r["event"], sorted(miss))
' "$FIELDS" 2>&1)"
eq "$out" "SessionStart,PreToolUse,PostToolUse,SubagentStop,Stop" "five hook events, in order, full field set"
out="$(PY 'import h
r = [x for x in h.lines(h.os.environ["TF_STATE"]) if x["event"] == "SubagentStop"][0]
print(r["agent"], r["session_id"], r["project"], r["v"], r["status"])
r = [x for x in h.lines(h.os.environ["TF_STATE"]) if x["event"] == "PreToolUse"][0]
print(r["agent"], r["span_id"], r["tool"], len(r["repeat_hash"]), len(r["trace_id"]) > 5)
')"
eq "$out" "tierflow:builder s1 proj 1 ok
main toolu_A Read 12 True" "subagent agent_type logged; main agent; span_id = tool_use_id"

# --- heartbeat
out="$(PY 'import json,os
hb = json.load(open(os.path.join(os.environ["TF_STATE"], "heartbeats", "s1.json")))
print(hb["state"], hb["sid"], hb["project"], hb["cwd"], sorted(hb) == sorted("sid pid cwd project agent state tool tool_since last_beat tokens_total first_ts mission step".split()))
')"
eq "$out" "idle s1 proj /work/proj True" "heartbeat after Stop is idle, full key set"
printf '%s' '{"session_id":"s1","cwd":"/work/proj","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"sleep 1"},"tool_use_id":"toolu_B"}' | PULSE pre
out="$(PY 'import json,os
hb = json.load(open(os.path.join(os.environ["TF_STATE"], "heartbeats", "s1.json")))
print(hb["state"], hb["tool"], hb["tool_since"] > 0, hb["last_beat"] >= hb["tool_since"])
')"
eq "$out" "in_tool Bash True True" "heartbeat in_tool on PreToolUse"
printf '%s' '{"session_id":"s1","cwd":"/work/proj","hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"sleep 1"},"tool_response":{"stdout":"","stderr":""},"tool_use_id":"toolu_B"}' | PULSE post
out="$(PY 'import json,os
print(json.load(open(os.path.join(os.environ["TF_STATE"], "heartbeats", "s1.json")))["state"])')"
eq "$out" "busy" "heartbeat busy after PostToolUse"
printf '%s' '{"session_id":"s1","agent_id":"ag9","agent_type":"tierflow:builder","cwd":"/work/proj","hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{"file_path":"/x"},"tool_use_id":"toolu_S"}' | PULSE pre
out="$(PY 'import json,os
d = os.path.join(os.environ["TF_STATE"], "heartbeats"); fs = sorted(os.listdir(d))
print(len(fs), json.load(open(os.path.join(d, "s1.json")))["state"])
x = [json.load(open(os.path.join(d, f))) for f in fs if f != "s1.json"][0]
print(x["sid"], x["agent"], x["state"])')"
eq "$out" "2 busy
s1 tierflow:builder in_tool" "subagent has its own heartbeat, main one untouched"

# --- tokens from transcript at stop (dedupe by message id, cache reads ignored)
cat > "$EV/tr.jsonl" <<'TREOF'
{"type":"user","message":{"role":"user","content":"hi"}}
{"type":"assistant","message":{"id":"m1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100,"cache_creation_input_tokens":50,"cache_read_input_tokens":9000,"output_tokens":20}}}
{"type":"assistant","message":{"id":"m1","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":100,"cache_creation_input_tokens":50,"cache_read_input_tokens":9000,"output_tokens":20}}}
{"type":"assistant","message":{"id":"m2","model":"claude-sonnet-4-5-20250929","usage":{"input_tokens":10,"output_tokens":30}}}
not json at all
TREOF
printf '{"session_id":"s2","cwd":"/work/proj","hook_event_name":"Stop","transcript_path":"%s"}' "$EV/tr.jsonl" | PULSE stop
out="$(PY 'import h
r = [x for x in h.lines(h.os.environ["TF_STATE"]) if x["session_id"] == "s2"][0]
print(r["tokens_in"], r["tokens_out"], r["model"], r["model_version"])')"
eq "$out" "160 50 sonnet claude-sonnet-4-5-20250929" "tokens at stop from transcript"

# --- no tool_input text, secrets masked
SECRET_CMD='curl -H "Authorization: Bearer abcdef1234567890zzzz" https://x.test/SECRETMARKER_q7 && export API_TOKEN=hunter2hunter2hunter2'
python3 -I -c 'import json,sys; print(json.dumps({"session_id":"s3","cwd":"/work/proj","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":sys.argv[1]},"tool_use_id":"toolu_C"}))' "$SECRET_CMD" | PULSE pre
python3 -I -c 'import json,sys; print(json.dumps({"session_id":"s3","cwd":"/work/proj","hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":sys.argv[1]},"tool_response":{"stdout":"SECRETMARKER_q7 out"},"tool_use_id":"toolu_C"}))' "$SECRET_CMD" | PULSE post
all="$(cat "$TF_STATE"/events/*.jsonl "$TF_STATE"/heartbeats/* "$TF_STATE"/events/.open/* "$TF_STATE"/events/.loop/* "$TF_STATE"/events/.ctx/* 2>/dev/null)"
case "$all" in *SECRETMARKER_q7*|*abcdef1234567890*|*hunter2hunter2*) echo "FAIL: tool_input text leaked into state"; exit 1;; *) ok;; esac
out="$(PY 'import h, os
ev = h.load()
ev.append({"event": "tf.stop", "session_id": "s3", "reason": "password=hunter2hunter2 and token: abcdef0123456789abcdef0123456789zz"})
r = [x for x in h.lines(os.environ["TF_STATE"]) if x["event"] == "tf.stop"][-1]
print(r["reason"])')"
case "$out" in *hunter2*|*abcdef0123456789*) echo "FAIL: append() did not mask: $out"; exit 1;; *"***"*) ok;; *) echo "FAIL: mask marker missing: $out"; exit 1;; esac

# --- latency pairing
printf '%s' '{"session_id":"s4","cwd":"/work/proj","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"x"},"tool_use_id":"toolu_L"}' | PULSE pre
sleep 0.3
printf '%s' '{"session_id":"s4","cwd":"/work/proj","hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"x"},"tool_response":{},"tool_use_id":"toolu_L"}' | PULSE post
out="$(PY 'import h
r = [x for x in h.lines(h.os.environ["TF_STATE"]) if x["session_id"] == "s4" and x["event"] == "PostToolUse"][0]
print(250 <= r["latency_ms"] <= 3000, r["span_id"], r["status"], r["failed"])')"
eq "$out" "True toolu_L ok False" "latency paired on tool_use_id"

# --- loop counter: 3 equal failures (digits differ), then success resets; both failure shapes
F(){ printf '{"session_id":"s5","cwd":"/work/proj","hook_event_name":"%s","tool_name":"Bash","tool_input":{"command":"make test run %s"},%s,"tool_use_id":"toolu_F%s"}' "$1" "$2" "$3" "$2" | PULSE post; }
F PostToolUse 101 '"tool_response":{"is_error":true,"stderr":"boom"}'
F PostToolUseFailure 202 '"error":"Exit code 2\nboom","is_interrupt":false'
F PostToolUse 303 '"tool_response":"Exit code 1\nboom"'
F PostToolUse 404 '"tool_response":{"stdout":"fine","stderr":""}'
F PostToolUse 505 '"tool_response":{"is_error":true}'
out="$(PY 'import h
rs = [x for x in h.lines(h.os.environ["TF_STATE"]) if x["session_id"] == "s5"]
print([r["loop_count"] for r in rs], [r["failed"] for r in rs], len({r["repeat_hash"] for r in rs}), [r["status"] for r in rs][:2], [r["retry_count"] for r in rs])')"
eq "$out" "[1, 2, 3, 0, 1] [True, True, True, False, True] 1 ['error', 'error'] [0, 1, 2, 0, 0]" "loop_count rises over equal failures, resets on success"
printf '%s' '{"session_id":"s5","cwd":"/work/proj","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"make test run 9"},"tool_use_id":"toolu_P"}' | PULSE pre
out="$(PY 'import h
r = [x for x in h.lines(h.os.environ["TF_STATE"]) if x["session_id"] == "s5" and x["event"] == "PreToolUse"][-1]
print(r["loop_count"])')"
eq "$out" "1" "PreToolUse carries the current loop_count"

# --- stop deny: main, subagent, 3 hooks modes
MODES="none warn block"
for mode in $MODES; do
  rm -rf "$TF_STATE/stop"; mkdir -p "$TF_STATE/stop"
  case "$mode" in none) rm -f "$TF_STATE/hooks-mode";; *) printf '%s\n' "$mode" > "$TF_STATE/hooks-mode";; esac
  printf '{"ts":1,"reason":"manual test stop","by":"test"}' > "$TF_STATE/stop/ALL"
  for who in main sub; do
    if [ "$who" = sub ]; then ag=',"agent_id":"ag1","agent_type":"tierflow:builder"'; else ag=''; fi
    o="$(printf '{"session_id":"sd","cwd":"/work/proj","hook_event_name":"PreToolUse","tool_name":"Edit","tool_input":{"file_path":"/work/proj/a.py"},"tool_use_id":"toolu_D"%s}' "$ag" | PULSE pre)"; rc=$?
    eq "$rc" "0" "stop deny rc ($mode/$who)"
    out="$(python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); h=d["hookSpecificOutput"]; print(d["continue"], h["hookEventName"], h["permissionDecision"], "tf-stop --resume" in d["stopReason"], "manual test stop" in d["stopReason"], len(h["permissionDecisionReason"]) > 10)' "$o")"
    eq "$out" "False PreToolUse deny True True True" "stop/ALL denies ($mode/$who)"
  done
done
rm -f "$TF_STATE/hooks-mode"
# per-session stop file: only that session is denied
rm -f "$TF_STATE/stop/ALL"; printf '{"ts":1,"reason":"one session","by":"test"}' > "$TF_STATE/stop/only1"
o="$(printf '{"session_id":"only1","cwd":"/w","hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{},"tool_use_id":"t1"}' | PULSE pre)"
has "$o" '"deny"' "stop/<sid> denies that session"
o="$(printf '{"session_id":"other","cwd":"/w","hook_event_name":"PreToolUse","tool_name":"Read","tool_input":{},"tool_use_id":"t2"}' | PULSE pre)"
eq "$o" "" "stop/<sid> leaves other sessions alone"
rm -f "$TF_STATE/stop/only1"
# a denied call is logged
out="$(PY 'import h
r = [x for x in h.lines(h.os.environ["TF_STATE"]) if x["session_id"] == "only1"][-1]
print(r["event"], r["verdict"])')"
eq "$out" "PreToolUse deny" "denied call logged with verdict deny"

# --- the stop file itself is protected (no stop active)
deny_case(){
  local label="$1" tool="$2" body="$3" o
  o="$(python3 -I -c 'import json,sys; print(json.dumps({"session_id":"zz","cwd":"/w","hook_event_name":"PreToolUse","tool_name":sys.argv[1],"tool_input":json.loads(sys.argv[2]),"tool_use_id":"tq"}))' "$tool" "$body" | env TF_STATE="$PROTECT_STATE" python3 "$P" pre)"
  has "$o" "additionalContext" "$label warns (soft, 1.21)"
  case "$o" in *permissionDecision*) echo "FAIL: $label must not deny"; exit 1;; esac
}
PROTECT_STATE="$EV/pstate"; mkdir -p "$PROTECT_STATE/stop"
deny_case "Bash rm of stop file" Bash '{"command":"rm -f '"$PROTECT_STATE"'/stop/ALL"}'
deny_case "Bash rm via ~/.tierflow" Bash '{"command":"rm ~/.tierflow/stop/ALL"}'
deny_case "Bash rm via TF_STATE var" Bash '{"command":"rm -f $TF_STATE/stop/ALL"}'
deny_case "Edit of stop file" Edit '{"file_path":"'"$PROTECT_STATE"'/stop/ALL","old_string":"a","new_string":"b"}'
deny_case "Write of stop dir file" Write '{"file_path":"'"$HOME"'/.claude/tierflow/stop/ALL","content":"x"}'
rm -rf "$PROTECT_STATE/stop"
o="$(printf '{"session_id":"zz","cwd":"/w","hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":"ls ~/work"},"tool_use_id":"tq"}' | env TF_STATE="$PROTECT_STATE" python3 "$P" pre)"
eq "$o" "" "ordinary Bash still allowed with no stop file"
rm -rf "$TF_STATE/stop"

# --- robustness: always rc 0, nothing on stdout
chk(){ local label="$1" rc o; shift; o="$("$@" 2>"$EV/err")"; rc=$?; eq "$rc" "0" "$label rc"; eq "$o" "" "$label stdout"; eq "$(cat "$EV/err")" "" "$label stderr"; }
chk "broken json" sh -c "printf '{not json' | python3 '$P' pre"
chk "empty stdin" sh -c "python3 '$P' post </dev/null"
chk "array json" sh -c "printf '[1,2]' | python3 '$P' stop"
chk "string json" sh -c "printf '\"x\"' | python3 '$P' session-start"
chk "no args" sh -c "printf '{}' | python3 '$P'"
chk "unknown arg" sh -c "printf '{}' | python3 '$P' bogus"
chk "null fields" sh -c "printf '{\"session_id\":null,\"tool_input\":5,\"tool_name\":[1],\"cwd\":3}' | python3 '$P' pre"
chk "missing transcript" sh -c "printf '{\"session_id\":\"m1\",\"transcript_path\":\"/nonexistent/x\"}' | python3 '$P' stop"
touch "$EV/afile"
chk "unwritable state (a file)" sh -c "printf '{\"session_id\":\"u1\",\"tool_name\":\"Bash\"}' | TF_STATE='$EV/afile/x' python3 '$P' pre"
chk "unwritable state (readonly dir)" sh -c "mkdir -p '$EV/ro' && chmod 555 '$EV/ro' && printf '{\"session_id\":\"u1\",\"tool_name\":\"Bash\"}' | TF_STATE='$EV/ro' python3 '$P' post"
python3 -I -c 'import json; print(json.dumps({"session_id":"big1","cwd":"/w","tool_name":"Write","tool_use_id":"tb","tool_input":{"content":"A"*6000000}}))' > "$EV/huge.json"
chk "huge input (6 MB)" sh -c "python3 '$P' pre < '$EV/huge.json'"
out="$(PY 'import h
rs = [x for x in h.lines(h.os.environ["TF_STATE"]) if x["session_id"] == "big1"]
print(len(rs) <= 1)')"
eq "$out" "True" "huge input logged at most once"
# every line in the log stays under 4 KB (one atomic write)
out="$(PY 'import h, os
ev = h.load()
ev.append({"event": "tf.guard", "session_id": "long1", "reason": "x" * 20000})
ls = []
for f in os.listdir(os.path.join(os.environ["TF_STATE"], "events")):
    if f.endswith(".jsonl"):
        ls += [len(x) for x in open(os.path.join(os.environ["TF_STATE"], "events", f), "rb").read().split(b"\n")]
print(max(ls) < 4096)')"
eq "$out" "True" "every log line < 4 KB"
# log file is private
case "$(uname -s)" in Darwin) st="$(stat -f %Lp "$TF_STATE"/events/*.jsonl | sort -u)";; *) st="$(stat -c %a "$TF_STATE"/events/*.jsonl | sort -u)";; esac
eq "$st" "600" "event log mode 600"

# --- latency budget: 50 PreToolUse calls average < 80 ms (scaled on a loaded host) (scaled on a loaded host)
rm -rf "$TF_STATE/stop"
python3 -I - "$P" "$TF_STATE" > "$EV/lat" <<'PYEOF'
import json, os, subprocess, sys, time
p, st = sys.argv[1], sys.argv[2]
env = dict(os.environ, TF_STATE=st)
t0 = time.perf_counter(); ts = []
for i in range(50):
    pay = json.dumps({"session_id": "lat1", "cwd": "/w", "hook_event_name": "PreToolUse", "tool_name": "Bash",
                      "tool_input": {"command": "echo %d" % i}, "tool_use_id": "tl%d" % i}).encode()
    a = time.perf_counter()
    subprocess.run([sys.executable, p, "pre"], input=pay, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, check=False)
    ts.append((time.perf_counter() - a) * 1000)
ts.sort()
base = []
for i in range(15):
    a = time.perf_counter(); subprocess.run([sys.executable, "-c", "pass"]); base.append((time.perf_counter() - a) * 1000)
base = min(base)
# 80 ms is for a quiet machine (bare python start-up <= 25 ms); on a loaded one the limit grows by the extra start-up time (B7)
lim = 80 + 2 * max(0.0, base - 25.0)
print("%.1f %.1f %.1f" % (sum(ts) / len(ts), ts[-1], lim))
PYEOF
read -r avg mx lim < "$EV/lat"
python3 -I -c 'import sys; sys.exit(0 if float(sys.argv[1]) < float(sys.argv[2]) else 1)' "$avg" "$lim" && ok || { echo "FAIL: pre average $avg ms >= $lim"; exit 1; }
[ -n "${EV_STANDALONE-}" ] && echo "v110-events: PreToolUse avg ${avg} ms, worst ${mx} ms over 50 calls"

# --- library: read / since / stopped / replay
out="$(PY 'import h, os, time
ev = h.load()
t = time.time()
ev.append({"event": "tf.guard", "session_id": "lib1", "workflow_id": "wf-X", "ts": t - 100})
ev.append({"event": "tf.flake", "session_id": "lib1", "workflow_id": "wf-X", "ts": t - 50})
ev.append({"event": "tf.flake", "session_id": "lib1", "workflow_id": "wf-Y", "ts": t - 10})
day = time.strftime("%Y-%m-%d", time.localtime(t))
print(len([r for r in ev.read(day) if r.get("session_id") == "lib1"]))
print(len([r for r in ev.read(since=t - 60) if r.get("session_id") == "lib1"]))
print([r["event"] for r in ev.replay("wf-X")])
print(len(list(ev.read("1999-01-01"))))
print(ev.stopped("nobody"), ev.stopped(None))')"
eq "$out" "3
2
['tf.guard', 'tf.flake']
0
None None" "read(day), read(since), replay, stopped none"
out="$(PY 'import h, os
ev = h.load()
d = os.path.join(os.environ["TF_STATE"], "stop"); os.makedirs(d, exist_ok=True)
open(os.path.join(d, "ALL"), "w").write("{\"reason\": \"all stop\"}")
open(os.path.join(d, "sx"), "w").write("garbage")
print(ev.stopped("sx"), "|", ev.stopped(None), "|", ev.stopped("../../etc/passwd"))
os.remove(os.path.join(d, "ALL"))
print(ev.stopped("sx"), "|", ev.stopped("sy"))
os.remove(os.path.join(d, "sx"))')"
eq "$out" "all stop | all stop | all stop
stopped | None" "stopped(): ALL wins, garbage file still stops, unsafe sid safe"

# --- status line format
out="$(PY 'import h
ev = h.load()
base = dict(jobs_running=4, waiting=1, budget_pct=38, healthy=True, problems=[], running=[], needs=[], done_today=[])
print(ev.status_line(base))
base.update(healthy=False, problems=["a", "b"])
print(ev.status_line(base))')"
eq "$out" "TierFlow · 4 jobs running · 1 waiting on you · today 38% of budget · all healthy
TierFlow · 4 jobs running · 1 waiting on you · today 38% of budget · 2 problems" "status line text"

# --- summary vs hand count, 20 seeded random sets
cat > "$EV/seed.py" <<'PYEOF'
import json, os, random, shutil, sys, time
sys.path.insert(0, sys.argv[1])
import h
ev = h.load()
base = sys.argv[2]
bad = 0
now = time.mktime(time.localtime(time.time())[:3] + (12, 0, 0, 0, 0, -1))
day = time.strftime("%Y-%m-%d", time.localtime(now))
for seed in range(20):
    rnd = random.Random(seed)
    st = os.path.join(base, "seed%d" % seed)
    shutil.rmtree(st, ignore_errors=True)
    for sub in ("events", "missions/p1", "stop", "watch/tasks"):
        os.makedirs(os.path.join(st, sub))
    os.environ["TF_STATE"] = st
    lines = []
    exp_run = 0; tok = 0
    for i in range(rnd.randint(0, 7)):
        sid = "sess%d" % i
        last = rnd.choice(["SessionStart", "PreToolUse", "PostToolUse", "Stop", "SubagentStop"])
        age = rnd.randint(1, 1500)
        t0 = now - age - rnd.randint(10, 100)
        lines.append({"ts": t0, "v": 1, "event": "SessionStart", "session_id": sid, "project": "p1"})
        ti, to = (rnd.randint(0, 90000), rnd.randint(0, 9000)) if last in ("Stop", "SubagentStop") else (0, 0)
        lines.append({"ts": now - age, "v": 1, "event": last, "session_id": sid, "project": "p1", "tokens_in": ti, "tokens_out": to})
        tok += ti + to
        if last != "Stop" and age < 600:
            exp_run += 1
    for j in range(rnd.randint(0, 2)):  # a finished older session: tokens from a Stop earlier today
        ti = rnd.randint(1000, 50000)
        lines.append({"ts": now - 7000 - j, "v": 1, "event": "Stop", "session_id": "old%d" % j, "project": "p1", "tokens_in": ti, "tokens_out": 5})
        tok += ti + 5
    lines.sort(key=lambda r: r["ts"])
    with open(os.path.join(st, "events", day + ".jsonl"), "w") as f:
        for r in lines: f.write(json.dumps(r) + "\n")
    exp_need = 0
    for j in range(rnd.randint(0, 3)):
        status = rnd.choice(["IN_PROGRESS", "BLOCKED", "DONE"])
        steps = {}
        nb = 0
        for k in range(rnd.randint(0, 3)):
            sstate = rnd.choice(["todo", "doing", "blocked", "pass"])
            steps["s%d" % k] = {"state": sstate, "note": "n", "attempt": 1}
            if sstate == "blocked": nb += 1
        m = {"id": "m%d" % j, "goal": "goal %d" % j, "status": status, "root": "/w", "session": "x", "steps": steps}
        with open(os.path.join(st, "missions", "p1", "m%d.json" % j), "w") as f: json.dump(m, f)
        if status == "BLOCKED": exp_need += 1
        elif status == "IN_PROGRESS": exp_need += nb
    for j in range(rnd.randint(0, 2)):
        with open(os.path.join(st, "stop", "ALL" if j == 0 else "sx%d" % j), "w") as f: json.dump({"reason": "r"}, f)
        exp_need += 1
    exp_wt = 0
    for j in range(rnd.randint(0, 2)):
        state = rnd.choice(["running", "done", "stalled", "killed"])
        with open(os.path.join(st, "watch", "tasks", "t%d.json" % j), "w") as f:
            json.dump({"id": "t%d" % j, "source": "run", "state": state, "cmd0": "pytest", "note": "", "startedAt": now - 30}, f)
        if state in ("running", "stalled"): exp_wt += 1
    ev2 = h.load()
    s = ev2.summary(now)
    want = dict(jobs_running=exp_run + exp_wt, waiting=exp_need, budget_pct=int(tok * 100 / 2000000))
    got = {k: s[k] for k in want}
    keys_ok = set(s) == {"jobs_running", "waiting", "budget_pct", "healthy", "problems", "running", "needs", "done_today"}
    lens_ok = len(s["running"]) == s["jobs_running"] and len(s["needs"]) == s["waiting"]
    line = ev2.status_line(s)
    line_ok = line.startswith("TierFlow · %d jobs running · %d waiting on you · today %d%% of budget · " % (want["jobs_running"], want["waiting"], want["budget_pct"]))
    if got != want or not keys_ok or not lens_ok or not line_ok or s["healthy"] is not True:
        bad += 1
        print("seed", seed, "got", got, "want", want, keys_ok, lens_ok, line_ok, s["healthy"], s["problems"])
print("bad", bad)
PYEOF
out="$(python3 -I "$EV/seed.py" "$EV" "$EV/seeds" 2>&1 | tail -3)"
eq "$out" "bad 0" "summary matches hand count in 20 seeded sets"

# --- summary: unhealthy watch, shape of needs / running / done_today, CLI
S2="$EV/s2"; mkdir -p "$S2/events" "$S2/missions/p2" "$S2/watch"
python3 -I - "$S2" <<'PYEOF'
import json, os, sys, time
st = sys.argv[1]
now = time.time()
json.dump({"id": "m1", "goal": "Fix the login test", "status": "IN_PROGRESS", "root": "/w", "session": "sA",
           "steps": {"a": {"state": "blocked", "note": "needs a key", "attempt": 2}, "b": {"state": "doing", "attempt": 2}}},
          open(os.path.join(st, "missions", "p2", "m1.json"), "w"))
json.dump({"id": "m2", "goal": "Ship the thing", "status": "DONE", "root": "/w", "steps": {"a": {"state": "pass", "pr": "https://example.test/pr/7"}}},
          open(os.path.join(st, "missions", "p2", "m2.json"), "w"))
open(os.path.join(st, "watch", "installed"), "w").write("1")
json.dump({"ts": now - 1000, "interval": 60}, open(os.path.join(st, "watch", "heartbeat"), "w"))
with open(os.path.join(st, "events", time.strftime("%Y-%m-%d") + ".jsonl"), "w") as f:
    f.write(json.dumps({"ts": now - 5, "v": 1, "event": "PreToolUse", "session_id": "sA", "project": "p2", "workflow_id": "m1", "task_id": "b"}) + "\n")
PYEOF
out="$(TF_STATE="$S2" PY 'import h, os, time
ev = h.load()
s = ev.summary()
print(s["jobs_running"], s["waiting"], s["healthy"], len(s["problems"]), s["running"][0]["label"], s["running"][0]["try"], s["running"][0]["of"], s["running"][0]["project"])
n = s["needs"][0]
print(sorted(n), isinstance(n["next_if"], dict) and len(n["next_if"]) >= 1, "login" in n["text"] or "blocked" in n["text"])
print(s["done_today"])')"
eq "$out" "1 1 False 1 Fix the login test 2 4 p2
['next_if', 'recommend', 'text'] True True
[{'label': 'Ship the thing', 'pr': 'https://example.test/pr/7'}]" "summary shapes: running label/try/of, needs keys, done_today, stale watch = problem"
TF_STATE="$S2" python3 -I "$LIB" line >"$EV/cl" 2>&1; eq "$?" "0" "cli line rc"
has "$(cat "$EV/cl")" "1 problems" "cli line shows problem count"
has "$(TF_STATE="$S2" python3 -I "$LIB" summary 2>&1)" "TierFlow · " "cli summary has status line"
o="$(TF_STATE="$S2" python3 -I "$LIB" summary --json)"; has "$o" '"jobs_running": 1' "cli summary --json"
o="$(TF_STATE="$S2" python3 -I "$LIB" tail --n 1 2>&1)"; has "$o" "PreToolUse" "cli tail"
o="$(TF_STATE="$S2" python3 -I "$LIB" replay m1 --json 2>&1)"; has "$o" '"workflow_id":"m1"' "cli replay --json"
rc=0; python3 -I "$LIB" bogus >/dev/null 2>&1 || rc=$?; eq "$rc" "6" "cli usage rc"

# --- summary latency with a big log (incremental cache)
python3 -I - "$EV/big" <<'PYEOF'
import json, os, sys, time
st = sys.argv[1]; os.makedirs(os.path.join(st, "events"))
now = time.time()
with open(os.path.join(st, "events", time.strftime("%Y-%m-%d") + ".jsonl"), "w") as f:
    for i in range(30000):
        f.write(json.dumps({"ts": now - 30000 + i, "v": 1, "event": "PostToolUse", "session_id": "s%d" % (i % 40), "project": "p", "tokens_in": 0, "tokens_out": 0}) + "\n")
PYEOF
TF_STATE="$EV/big" python3 -I "$LIB" line >/dev/null 2>&1
python3 -I - "$LIB" "$EV/big" > "$EV/lat2" <<'PYEOF'
import os, subprocess, sys, time
env = dict(os.environ, TF_STATE=sys.argv[2])
ts = []
for i in range(5):
    a = time.perf_counter(); subprocess.run([sys.executable, "-I", sys.argv[1], "line"], env=env, stdout=subprocess.PIPE); ts.append((time.perf_counter() - a) * 1000)
print("%.0f" % (sorted(ts)[2]))
PYEOF
read -r med < "$EV/lat2"
python3 -I -c 'import sys; sys.exit(0 if float(sys.argv[1]) < 200 else 1)' "$med" && ok || { echo "FAIL: status line median $med ms >= 200 on a 30000-line log"; exit 1; }
[ -n "${EV_STANDALONE-}" ] && echo "v110-events: status line median ${med} ms on 30000 events"

# --- scrub: no home paths, hosts or ids in the new files
for f in "$P" "$LIB"; do
  if grep -En '/Users/|/home/[a-z]|\.ts\.net|trig_|[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+' "$f" >/dev/null 2>&1; then echo "FAIL: $f has a path, host or ip"; grep -En '/Users/|/home/[a-z]|\.ts\.net|trig_' "$f"; exit 1; fi
  ok
done

chmod -R u+rwx "$EV/ro" 2>/dev/null
rm -rf "$EV"
if [ -n "$EV_OLD_STATE" ]; then export TF_STATE="$EV_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$EV_OLD_HOME" ]; then export HOME="$EV_OLD_HOME"; else unset HOME; fi
if [ -n "$EV_OLD_TEST" ]; then export TF_TEST="$EV_OLD_TEST"; else unset TF_TEST; fi
if [ -n "$EV_OLD_COORD" ]; then export TF_COORD_DIR="$EV_OLD_COORD"; else unset TF_COORD_DIR; fi
unset EV_LIB EV_OLD_COORD
if [ -n "${EV_STANDALONE-}" ]; then echo "v110-events: $n checks passed"; fi
