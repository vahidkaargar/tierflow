# TierFlow 1.9 A3 checks: tf-hook.py watch delivery (UserPromptSubmit, PostToolUse), hand-off, inbox, down line.
# Runs standalone (bash tests/v19-watch-hook.sh) or sourced by tests/run.sh. No network; state in a temp dir.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  W3_STANDALONE=1
fi
W3="$(mktemp -d)"
W3_OLD_STATE="${TF_STATE-}"; W3_OLD_TEST="${TF_TEST-}"
export TF_TEST=1
export TF_STATE="$W3/state"; mkdir -p "$TF_STATE/watch"
: > "$TF_STATE/.tf-test-marker"  # the TF_TUNE_CMD seam is gated on this marker
WK="$TF_STATE/watch"
HK="$D/plugins/tierflow/hooks/tf-hook.py"
# W3H <event> <json>: run the hook, print stdout
W3H(){ printf '%s' "$2" | python3 -I "$HK" "$1" 2>/dev/null; }
# jf <json> <python expr over m>: evaluate on parsed json
jf(){ printf '%s' "$1" | python3 -I -c 'import json,sys; m=json.loads(sys.stdin.read()); print(eval(sys.argv[1]))' "$2"; }
# seed <file> <json-line>...
seed(){ local f="$1"; shift; local l; for l in "$@"; do printf '%s\n' "$l" >> "$f"; done; }
nowts(){ python3 -I -c 'import time; print(int(time.time()))'; }
age(){ python3 -I -c 'import os,sys,time; t=time.time()-int(sys.argv[2]); os.utime(sys.argv[1],(t,t))' "$1" "$2"; }

UP='{"session_id":"sA","cwd":"/x","hook_event_name":"UserPromptSubmit","prompt":"hi"}'
PT='{"session_id":"sA","cwd":"/x","hook_event_name":"PostToolUse","tool_name":"Read","tool_input":{},"tool_response":{}}'

# 1. nothing on disk: silent, nothing created
eq "$(W3H user-prompt "$UP")" "" "silent without files"
[ ! -e "$WK/cursors" ] && ok || { echo "FAIL: cursors created with no files"; exit 1; }

# 2. one new notice for own sid: one line, valid JSON, right event name
T=$(nowts)
seed "$WK/notices.jsonl" "{\"seq\":1,\"ts\":$T,\"id\":\"bld-3\",\"sid\":\"sA\",\"state\":\"stuck\",\"rc\":null,\"reason\":\"silent 12m\"}"
out="$(W3H user-prompt "$UP")"
eq "$(jf "$out" 'm["hookSpecificOutput"]["hookEventName"]')" "UserPromptSubmit" "event name"
ctx="$(jf "$out" 'm["hookSpecificOutput"]["additionalContext"]')"
has "$ctx" "tf-watch: bld-3 stuck (silent 12m)" "notice line"
eq "$(printf '%s' "$ctx" | wc -l | tr -d ' ')" "0" "one line only"
# 3. second call: silent (cursor advanced); PostToolUse silent too
eq "$(W3H user-prompt "$UP")" "" "second prompt silent"
eq "$(W3H post-tool "$PT")" "" "post-tool silent after delivery"

# 4. PostToolUse delivers news, event name PostToolUse
seed "$WK/notices.jsonl" "{\"seq\":2,\"ts\":$T,\"id\":\"t9\",\"sid\":\"sA\",\"state\":\"done\",\"rc\":0,\"reason\":\"\"}"
out="$(W3H post-tool "$PT")"
eq "$(jf "$out" 'm["hookSpecificOutput"]["hookEventName"]')" "PostToolUse" "post-tool event name"
has "$(jf "$out" 'm["hookSpecificOutput"]["additionalContext"]')" "t9 done rc0" "done line"

# 5. per-session cursors; other sid's notice not shown; sid-less shown once to each session
seed "$WK/notices.jsonl" "{\"seq\":3,\"ts\":$T,\"id\":\"o1\",\"sid\":\"sB\",\"state\":\"failed\",\"rc\":1,\"reason\":\"\"}" \
  "{\"seq\":4,\"ts\":$T,\"id\":\"n1\",\"sid\":null,\"state\":\"lost\",\"rc\":null,\"reason\":\"session ended\"}"
out="$(W3H user-prompt "$UP")"
ctx="$(jf "$out" 'm["hookSpecificOutput"]["additionalContext"]')"
has "$ctx" "n1 lost" "sid-less shown to sA"
case "$ctx" in *o1*) echo "FAIL: sA saw sB notice: $ctx"; exit 1;; *) ok;; esac
UB='{"session_id":"sB","cwd":"/x","hook_event_name":"UserPromptSubmit","prompt":"hi"}'
ctx="$(jf "$(W3H user-prompt "$UB")" 'm["hookSpecificOutput"]["additionalContext"]')"
has "$ctx" "o1 failed rc1" "sB sees own"
has "$ctx" "n1 lost" "sid-less shown to sB"
eq "$(W3H user-prompt "$UB")" "" "sB then silent"
eq "$(W3H user-prompt "$UP")" "" "sA then silent"

# 6. subagent input: nothing delivered, cursor unchanged
seed "$WK/notices.jsonl" "{\"seq\":5,\"ts\":$T,\"id\":\"s5\",\"sid\":\"sA\",\"state\":\"stuck\",\"rc\":null,\"reason\":\"x\"}"
SUB='{"session_id":"sA","agent_id":"ag1","agent_type":"tierflow:builder","hook_event_name":"PostToolUse","tool_name":"Read","tool_input":{},"tool_response":{}}'
c0="$(cat "$WK/cursors/sA")"
eq "$(W3H post-tool "$SUB")" "" "subagent silent"
eq "$(cat "$WK/cursors/sA")" "$c0" "subagent leaves cursor"
has "$(jf "$(W3H user-prompt "$UP")" 'm["hookSpecificOutput"]["additionalContext"]')" "s5 stuck" "main still gets it"

# 7. severity order and cap: findings first when more severe, one line <= 240, "+N more"
python3 -I - "$WK" "$T" <<'PYEOF'
import json, sys
wk, t = sys.argv[1], int(sys.argv[2])
with open(wk + "/notices.jsonl", "a") as f:
    for i in range(6, 16):
        f.write(json.dumps({"seq": i, "ts": t, "id": "job-%02d" % i, "sid": "sA", "state": "done", "rc": 0, "reason": "x" * 40}) + "\n")
with open(wk + "/findings.jsonl", "a") as f:
    f.write(json.dumps({"seq": 1, "ts": t, "id": "mon-1", "sid": "sA", "pattern": "monitor-churn", "severity": 3,
                        "line": "mon-1 monitor-churn: tail -F loop, use tf-watch wait"}) + "\n")
PYEOF
out="$(W3H user-prompt "$UP")"
ctx="$(jf "$out" 'm["hookSpecificOutput"]["additionalContext"]')"
eq "$(printf '%s' "$ctx" | wc -c | tr -d ' ' | python3 -I -c 'print(1 if int(input())<=240 else 0)')" "1" "line <= 240"
case "$ctx" in "tf-watch: mon-1 monitor-churn"*) ok;; *) echo "FAIL: severe first: $ctx"; exit 1;; esac
has "$ctx" "more: tf-watch advise" "+N more suffix"
eq "$(W3H user-prompt "$UP")" "" "all consumed after one line"

# 8. down line: needs installed marker AND stale heartbeat; once per hour per session
rm -f "$WK/notices.jsonl" "$WK/findings.jsonl"
D1='{"session_id":"sD","cwd":"/x","hook_event_name":"UserPromptSubmit","prompt":"hi"}'
printf '{"ts":1,"pid":1,"interval":60}' > "$WK/heartbeat"; age "$WK/heartbeat" 3600
eq "$(W3H user-prompt "$D1")" "" "stale heartbeat but no installed marker: silent"
: > "$WK/installed"
has "$(jf "$(W3H user-prompt "$D1")" 'm["hookSpecificOutput"]["additionalContext"]')" "tf-watchd is down: tf-watch check" "down line"
eq "$(W3H user-prompt "$D1")" "" "down line once"
eq "$(W3H post-tool "${D1/UserPromptSubmit/PostToolUse}")" "" "down line once for post-tool too"
D2='{"session_id":"sE","cwd":"/x","hook_event_name":"UserPromptSubmit","prompt":"hi"}'
has "$(jf "$(W3H user-prompt "$D2")" 'm["hookSpecificOutput"]["additionalContext"]')" "tf-watchd is down" "down line per session"
age "$WK/cursors/sD.down" 7200
has "$(jf "$(W3H user-prompt "$D1")" 'm["hookSpecificOutput"]["additionalContext"]')" "tf-watchd is down" "down line again after an hour"
printf '{"ts":1,"pid":1,"interval":60}' > "$WK/heartbeat"
age "$WK/cursors/sD.down" 7200
eq "$(W3H user-prompt "$D1")" "" "fresh heartbeat: no down line"

# 9. inbox: Bash/Monitor PostToolUse, masked command, backgroundTaskId, only with a fresh heartbeat
rm -rf "$WK/inbox"
BG='{"session_id":"sA","cwd":"/x","hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"curl -H \"Authorization: Bearer abcdef0123456789abcdef0123456789\" https://x && npm test","run_in_background":true},"tool_response":{"backgroundTaskId":"bq12abcd"}}'
W3H post-tool "$BG" >/dev/null
f="$(ls "$WK/inbox"/sA-*.json | head -1)"
eq "$(jf "$(cat "$f")" 'm["backgroundTaskId"]')" "bq12abcd" "inbox task id"
eq "$(jf "$(cat "$f")" 'm["run_in_background"]')" "True" "inbox bg flag"
eq "$(jf "$(cat "$f")" 'm["tool"]')" "Bash" "inbox tool"
case "$(cat "$f")" in *abcdef0123456789abcdef0123456789*) echo "FAIL: secret in inbox"; exit 1;; *) ok;; esac
has "$(jf "$(cat "$f")" 'm["cmd"]')" "npm test" "inbox cmd kept"
MON='{"session_id":"sA","cwd":"/x","hook_event_name":"PostToolUse","tool_name":"Monitor","tool_input":{"command":"tail -F x.log"},"tool_response":"started task bmon56789"}'
W3H post-tool "$MON" >/dev/null
eq "$(ls "$WK/inbox" | wc -l | tr -d ' ')" "2" "monitor gets an inbox record"
eq "$(jf "$(cat "$(ls "$WK"/inbox/sA-*.json | tail -1)")" 'm["backgroundTaskId"]')" "bmon56789" "task id from text response"
LONGC='{"session_id":"sA","cwd":"/x","hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"echo '"$(python3 -I -c 'print("a"*500)')"'"},"tool_response":{}}'
W3H post-tool "$LONGC" >/dev/null
mx="$(for g in "$WK"/inbox/*.json; do python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["cmd"]))' "$g"; done | sort -n | tail -1)"
eq "$(python3 -I -c "print(1 if $mx<=200 else 0)")" "1" "cmd capped at 200"
W3H post-tool "$SUB" >/dev/null
rm -rf "$WK/inbox"; age "$WK/heartbeat" 3600
W3H post-tool "$BG" >/dev/null
[ ! -e "$WK/inbox" ] && ok || { echo "FAIL: inbox written with stale heartbeat"; exit 1; }
printf '{"ts":1,"pid":1,"interval":60}' > "$WK/heartbeat"
W3H post-tool '{"session_id":"sA","cwd":"/x","tool_name":"Read","tool_input":{},"tool_response":{}}' >/dev/null
[ ! -e "$WK/inbox" ] && ok || { echo "FAIL: inbox written for Read"; exit 1; }

# 10. hand-off: session-start line once, renamed to .seen
mkdir -p "$WK/handoff"
printf '# hand-off\nWork finished while no session was watching: bld-3 done rc0, t9 failed rc1.\n' > "$WK/handoff/proj1.md"
out="$(W3H session-start '{"session_id":"sH","cwd":"/work/proj1"}')"
eq "$(jf "$out" 'm["hookSpecificOutput"]["hookEventName"]')" "SessionStart" "handoff event name"
has "$(jf "$out" 'm["hookSpecificOutput"]["additionalContext"]')" "bld-3 done rc0" "handoff summary"
[ -e "$WK/handoff/proj1.md.seen" ] && [ ! -e "$WK/handoff/proj1.md" ] && ok || { echo "FAIL: handoff not renamed"; exit 1; }
eq "$(W3H session-start '{"session_id":"sH2","cwd":"/work/proj1"}')" "" "handoff only once"
eq "$(W3H session-start '{"session_id":"sH3","cwd":"/work/other"}')" "" "other project silent"

# 11. tune_in_background only when heartbeat stale or absent (TF_TUNE_CMD touches a marker)
rm -rf "$W3/tn"; mkdir -p "$W3/tn"
rm -f "$TF_STATE/tuning/last-run.txt"
printf '{"ts":1,"pid":1,"interval":60}' > "$WK/heartbeat"
printf '{"session_id":"sT"}' | TF_TUNE_CMD="touch $W3/tn/fresh" python3 -I "$HK" session-start >/dev/null 2>&1; sleep 1
[ ! -e "$W3/tn/fresh" ] && ok || { echo "FAIL: tuner ran with fresh heartbeat"; exit 1; }
age "$WK/heartbeat" 3600; rm -f "$TF_STATE/tuning/last-run.txt"
printf '{"session_id":"sT"}' | TF_TUNE_CMD="touch $W3/tn/stale" python3 -I "$HK" session-start >/dev/null 2>&1; sleep 1
[ -e "$W3/tn/stale" ] && ok || { echo "FAIL: tuner did not run with stale heartbeat"; exit 1; }
rm -f "$WK/heartbeat" "$TF_STATE/tuning/last-run.txt"
printf '{"session_id":"sT"}' | TF_TUNE_CMD="touch $W3/tn/none" python3 -I "$HK" session-start >/dev/null 2>&1; sleep 1
[ -e "$W3/tn/none" ] && ok || { echo "FAIL: tuner did not run without heartbeat"; exit 1; }

# 12. rotation / truncation: cursor beyond file size restarts at 0, no crash, new record shown
rm -rf "$WK/notices.jsonl" "$WK/findings.jsonl" "$WK/cursors"
seed "$WK/notices.jsonl" "{\"seq\":1,\"ts\":$T,\"id\":\"r1\",\"sid\":\"sA\",\"state\":\"done\",\"rc\":0,\"reason\":\"\"}" \
  "{\"seq\":2,\"ts\":$T,\"id\":\"r2\",\"sid\":\"sA\",\"state\":\"done\",\"rc\":0,\"reason\":\"\"}"
W3H user-prompt "$UP" >/dev/null
: > "$WK/notices.jsonl"
seed "$WK/notices.jsonl" "{\"seq\":1,\"ts\":$T,\"id\":\"r3\",\"sid\":\"sA\",\"state\":\"failed\",\"rc\":2,\"reason\":\"\"}"
has "$(jf "$(W3H user-prompt "$UP")" 'm["hookSpecificOutput"]["additionalContext"]')" "r3 failed rc2" "restart after truncation"
printf 'not json\n{broken\n' >> "$WK/notices.jsonl"
eq "$(W3H user-prompt "$UP")" "" "garbage lines ignored"
printf '{"seq":2,"ts":%s,"id":"r4","sid":"sA","state":"done","rc":0,"reason":""}\n' "$T" >> "$WK/notices.jsonl"
has "$(jf "$(W3H user-prompt "$UP")" 'm["hookSpecificOutput"]["additionalContext"]')" "r4 done" "valid line after garbage"

# 13. bad input never crashes: rc 0, no output
printf 'not json' | python3 -I "$HK" user-prompt >/dev/null 2>&1; eq "$?" "0" "garbage stdin rc 0"
printf '{"cwd":"/x"}' | python3 -I "$HK" post-tool >/dev/null 2>&1; eq "$?" "0" "no session id rc 0"
eq "$(W3H user-prompt '{"session_id":"../../etc","cwd":"/x"}')" "" "unsafe sid ignored"
[ ! -e "$WK/cursors/../../etc" ] && ok

# 14. timing: 10k-line notices file, unchanged -> fast path, and first read bounded
rm -rf "$WK/notices.jsonl" "$WK/findings.jsonl" "$WK/cursors" "$WK/installed" "$WK/heartbeat"
python3 -I - "$WK" "$T" <<'PYEOF'
import json, sys
wk, t = sys.argv[1], int(sys.argv[2])
with open(wk + "/notices.jsonl", "w") as f:
    for i in range(1, 10001):
        f.write(json.dumps({"seq": i, "ts": t - 86400, "id": "j%d" % i, "sid": "sZ", "state": "done", "rc": 0, "reason": "ok"}) + "\n")
PYEOF
UZ='{"session_id":"sA","cwd":"/x","hook_event_name":"UserPromptSubmit","prompt":"hi"}'
t0=$(python3 -I -c 'import time; print(time.time())')
W3H user-prompt "$UZ" >/dev/null
t1=$(python3 -I -c 'import time; print(time.time())')
W3H user-prompt "$UZ" >/dev/null
t2=$(python3 -I -c 'import time; print(time.time())')
echo "v19-watch-hook timing: first $(python3 -I -c "print(int(($t1-$t0)*1000))") ms, unchanged $(python3 -I -c "print(int(($t2-$t1)*1000))") ms (10k lines)"
eq "$(python3 -I -c "print(1 if $t2-$t1 < 0.15 else 0)")" "1" "unchanged call under 150 ms"
eq "$(python3 -I -c "print(1 if $t1-$t0 < 0.5 else 0)")" "1" "first call on 10k lines under 500 ms"

# 16. review fixes: F10 cursor moves only after the line was composed and printed; rotation by inode or first line
cat > "$W3/f10.py" <<'PYEOF'
import importlib.machinery, importlib.util, json, os, sys, time
bad = []
def chk(name, got, want):
    if got != want:
        bad.append("%s: got %r want %r" % (name, got, want))
l = importlib.machinery.SourceFileLoader("tfhook", sys.argv[1]); s = importlib.util.spec_from_loader("tfhook", l)
m = importlib.util.module_from_spec(s); l.exec_module(m)
WK = os.path.join(os.environ["TF_STATE"], "watch")
os.makedirs(WK, exist_ok=True)
T = int(time.time())
def line(seq, i):
    return json.dumps({"seq": seq, "ts": T, "id": i, "sid": "sF", "state": "stuck", "rc": None, "reason": "x"}) + "\n"
open(os.path.join(WK, "notices.jsonl"), "w").write(line(1, "idA"))
inp = {"session_id": "sF", "cwd": "/x", "hook_event_name": "UserPromptSubmit", "prompt": "hi"}
# a compose failure must not eat the news
real = m._compose
def boom(items): raise RuntimeError("compose boom")
m._compose = boom
try:
    m.watch_hook(inp, "UserPromptSubmit")
except RuntimeError:
    pass
m._compose = real
cur = os.path.join(WK, "cursors", "sF")
chk("cursor not written by a failed compose", os.path.exists(cur), False)
# a failed print must not eat the news either
def bad_emit(o): raise OSError("stdout closed")
try:
    m.watch_hook(inp, "UserPromptSubmit", emit=bad_emit)
except OSError:
    pass
except TypeError as e:
    chk("watch_hook takes an emit callback (%s)" % e, True, False)
chk("cursor not written by a failed print", os.path.exists(cur), False)
got = []
m.watch_hook(inp, "UserPromptSubmit", emit=got.append) if "emit" in m.watch_hook.__code__.co_varnames else None
chk("news delivered through emit after the failed attempts", [("idA" in g["hookSpecificOutput"]["additionalContext"]) for g in got], [True])
chk("cursor written after the print", os.path.exists(cur), True)
chk("nothing twice", m.watch_hook(inp, "UserPromptSubmit"), None)
# rotation: the file is replaced by another of the SAME size (same line lengths); old cursor sits at its end
p = os.path.join(WK, "notices.jsonl")
open(p, "w").write(line(1, "idA") + line(2, "idB") + line(3, "idC"))
m.watch_hook(inp, "UserPromptSubmit")  # consume idB and idC: cursor is now at the end of the file
os.rename(p, p + ".old")
open(p, "w").write(line(4, "idD") + line(5, "idE") + line(6, "idF"))  # same size, new inode
out = m.watch_hook(inp, "UserPromptSubmit")
txt = out["hookSpecificOutput"]["additionalContext"] if out else ""
chk("rotated file (same size, new inode) is read from the start", all(x in txt for x in ("idD", "idE", "idF")), True)
print("PASS" if not bad else "FAIL: " + "; ".join(bad))
PYEOF
rm -rf "$WK/cursors" "$WK/notices.jsonl" "$WK/findings.jsonl"
out="$(python3 -I "$W3/f10.py" "$HK" 2>&1 | tail -3)"
eq "$out" "PASS" "F10 cursor after delivery, rotation by identity"
# 17. F6: a daemon that reports failStreak >= 3 counts as down for the hook
rm -f "$WK/notices.jsonl" "$WK/findings.jsonl"; rm -rf "$WK/cursors"
: > "$WK/installed"
printf '{"ts":1,"pid":1,"interval":60,"fails":1,"failStreak":3}' > "$WK/heartbeat"
D6='{"session_id":"sG","cwd":"/x","hook_event_name":"UserPromptSubmit","prompt":"hi"}'
has "$(jf "$(W3H user-prompt "$D6")" 'm["hookSpecificOutput"]["additionalContext"]')" "tf-watchd is down" "F6 failStreak 3 is down"
printf '{"ts":1,"pid":1,"interval":60,"fails":1,"failStreak":2}' > "$WK/heartbeat"; rm -rf "$WK/cursors"
eq "$(W3H user-prompt "$D6")" "" "F6 failStreak 2 is still up"
# 17b. F6 gap: taskFails >= 3 shows a short warning (not "down") while the heartbeat is fresh
rm -rf "$WK/cursors"
printf '{"ts":%s,"pid":1,"interval":60,"fails":0,"failStreak":0,"taskFails":{"t1":3}}' "$(nowts)" > "$WK/heartbeat"
o="$(jf "$(W3H user-prompt "$D6")" 'm["hookSpecificOutput"]["additionalContext"]')"
has "$o" "watch: task scan failing" "taskFails 3 warns"
case "$o" in *down*) echo "FAIL: taskFails line says down: $o"; exit 1;; *) ok;; esac
eq "$(W3H user-prompt "$D6")" "" "taskFails warning repeats not at once"
printf '{"ts":%s,"pid":1,"interval":60,"fails":0,"failStreak":0,"taskFails":{"t1":2}}' "$(nowts)" > "$WK/heartbeat"; rm -rf "$WK/cursors"
eq "$(W3H user-prompt "$D6")" "" "taskFails 2 is silent"
rm -f "$WK/installed" "$WK/heartbeat"

# 15. existing events unchanged: pre-tool still denies settings edits
eq "$(jf "$(W3H pre-tool '{"session_id":"sA","tool_name":"Edit","tool_input":{"file_path":"/h/.claude/settings.json"}}')" 'm["hookSpecificOutput"]["permissionDecision"]')" "deny" "H4 unchanged"

export TF_STATE="$W3_OLD_STATE"; [ -z "$W3_OLD_STATE" ] && unset TF_STATE
[ -n "$W3_OLD_TEST" ] && export TF_TEST="$W3_OLD_TEST" || unset TF_TEST
rm -rf "$W3"
[ -n "${W3_STANDALONE:-}" ] && echo "v19-watch-hook: all $n checks passed"
true
