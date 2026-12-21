# TierFlow 1.21 coordinator pause/resume and allow-once for HARD denies. Runs standalone (bash tests/v118-coord.sh) or sourced by tests/run.sh.
# Temp state, no network, no real jev (a stub through TF_JADE_CMD), no sudo: commands are only classified, never run.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  C18_STANDALONE=1
fi
C18="$(mktemp -d)"
C18_OLD_STATE="${TF_STATE-}"; C18_OLD_HOME="${HOME-}"; C18_OLD_TEST="${TF_TEST-}"; C18_OLD_PROC="${TF_SWITCH_PROC-}"; C18_OLD_JADE="${TF_JADE_CMD-}"; C18_OLD_COORD="${TF_COORD_DIR-}"
export TF_TEST=1 TF_STATE="$C18/state" HOME="$C18/home" TF_SWITCH_PROC=bash TF_COORD_DIR="$C18/coord"
unset CLAUDECODE
mkdir -p "$TF_STATE" "$HOME" "$C18/w"
: > "$TF_STATE/.tf-test-marker"
PL="$D/plugins/tierflow"
COORD="$PL/bin/tf-coord"; SWB="$PL/bin/tf-switch"; HOOK="$PL/hooks/tf-switch.py"; PULSE="$PL/hooks/tf-pulse.py"
CO(){ python3 -I "$COORD" "$@" 2>&1; }
STOPD="$TF_STATE/stop"
mkdir -p "$STOPD"
STUB="$C18/stub.sh"
cat > "$STUB" <<'STUBEOF'
#!/bin/bash
echo "$*" >> "$C18_REC"
echo '{"stub": true}'
exit "${STUB_RC:-0}"
STUBEOF
chmod +x "$STUB"
export C18_REC="$C18/rec"

# ---- coord pause / resume with a JADE stub
export TF_JADE_CMD="$STUB"
rc=0; out="$(CO pause --reason "budget low, hold the fleet")" || rc=$?
eq "$rc" "0" "pause rc"
has "$out" "paused everything" "pause says what it did"
has "$out" "jade=rc0" "pause ran JADE verify through the stub"
has "$(cat "$C18_REC")" "verify" "stub got a verify call"
eq "$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["by"])' "$STOPD/ALL")" "coord" "stop file says coord set it"
has "$(cat "$TF_STATE"/events/*.jsonl)" '"rule":"coord-pause"' "pause logged as a tf.decision"
rc=0; out="$(CO resume --reason "budget refilled")" || rc=$?
eq "$rc" "0" "resume rc"
has "$out" "resumed 1 stop" "resume cleared the coord stop"
has "$out" "jade=rc0" "resume ran JADE verify"
[ ! -e "$STOPD/ALL" ] && ok || { echo "FAIL: stop file still there after resume"; exit 1; }
has "$(cat "$TF_STATE"/events/*.jsonl)" '"rule":"coord-resume"' "resume logged as a tf.decision"
# a JADE reject is logged and never waited on
rc=0; out="$(STUB_RC=4 CO pause --reason "x")" || rc=$?
eq "$rc" "0" "pause with JADE reject still rc 0 (advisory)"
has "$out" "jade=rc4" "JADE reject is shown"
CO resume --reason "x" >/dev/null
# no --reason is refused
rc=0; out="$(CO pause)" || rc=$?
eq "$rc" "2" "pause without --reason refused"

# ---- without JADE
export TF_JADE_CMD=/nonexistent
rc=0; out="$(CO pause --reason "no jade here")" || rc=$?
eq "$rc" "0" "pause without JADE rc"
has "$out" "jade=unavailable" "no JADE is said plainly"
[ -e "$STOPD/ALL" ] && ok || { echo "FAIL: pause without JADE wrote no stop file"; exit 1; }
rc=0; out="$(CO resume --reason "no jade here")" || rc=$?
eq "$rc" "0" "resume without JADE rc"
[ ! -e "$STOPD/ALL" ] && ok || { echo "FAIL: resume without JADE left the stop file"; exit 1; }

# ---- who may be resumed: guard/budget yes, owner no
printf '{"ts":1,"reason":"loop","by":"guard"}' > "$STOPD/s-guard"
printf '{"ts":1,"reason":"owner said stop","by":"owner"}' > "$STOPD/ALL"
out="$(CO resume --reason "guard stop is stale")"
has "$out" "resumed 1 stop" "guard stop resumed"
has "$out" "left 1 owner stop" "owner stop kept"
[ -e "$STOPD/ALL" ] && [ ! -e "$STOPD/s-guard" ] && ok || { echo "FAIL: wrong stop files after resume"; exit 1; }
printf '{"ts":1,"reason":"loop","by":"loop-guard"}' > "$STOPD/s-loop"
printf '{"ts":1,"reason":"loop","by":"ladder"}' > "$STOPD/s-ladder"
printf '{"ts":1,"reason":"owner said stop","by":"owner"}' > "$STOPD/ALL"
out="$(CO resume --reason "loop stops are stale")"
has "$out" "resumed 2 stops" "loop-guard and ladder stops resumed"
[ -e "$STOPD/ALL" ] && [ ! -e "$STOPD/s-loop" ] && [ ! -e "$STOPD/s-ladder" ] && ok || { echo "FAIL: wrong stop files after loop resume"; exit 1; }
# tf-stop --resume stays owner only (no tty -> rc 6)
rc=0; out="$(python3 -I "$PL/bin/tf-stop" --resume </dev/null 2>&1)" || rc=$?
eq "$rc" "6" "tf-stop --resume without a terminal refused"
rm -f "$STOPD/ALL"

# ---- a stop never traps the coordinator: pulse lets exactly one plain tf-coord resume through
PUL(){ python3 -c 'import json,sys;print(json.dumps({"session_id":"s-c","cwd":sys.argv[2],"tool_name":"Bash","tool_use_id":"t1","tool_input":{"command":sys.argv[1]}}))' "$1" "$C18/w" | PATH="${PUL_PATH:-$PL/bin:$PATH}" python3 -I "$PULSE" pre 2>&1; }
printf '{"ts":1,"reason":"budget","by":"guard"}' > "$STOPD/ALL"
has "$(PUL "ls")" "permissionDecision" "stopped: a normal call is denied"
eq "$(PUL 'tf-coord resume --reason "budget refilled"' | grep -c permissionDecision)" "0" "stopped: tf-coord resume passes"
has "$(PUL 'tf-coord resume --reason x; ls')" "permissionDecision" "stopped: chained resume denied"
has "$(PUL './tf-coord resume --reason x')" "permissionDecision" "stopped: ./tf-coord is no exemption (R1 H2)"
has "$(PUL '/tmp/x/tf-coord resume --reason x')" "permissionDecision" "stopped: path-prefixed tf-coord is no exemption (R1 H2)"
mkdir -p "$C18/fakebin"; printf '#!/bin/sh\nexit 0\n' > "$C18/fakebin/tf-coord"; chmod +x "$C18/fakebin/tf-coord"
has "$(PUL_PATH="$C18/fakebin:$PL/bin:$PATH" PUL 'tf-coord resume --reason x')" "permissionDecision" "stopped: a planted tf-coord earlier on PATH is no exemption (R1 H2)"
has "$(PUL 'tf-coord resume --reason "$(id)"')" "permissionDecision" "stopped: substitution in resume denied"
rm -f "$STOPD/ALL"

# ---- the token-budget finding never blocks Bash: the guard writes no stop file for it
has "$(grep -n 'key == "tokens"' "$PL/bin/tf-watch-guard")" "SOFT" "token budget is a soft guard finding"

# ---- allow-once for HARD denies
git -C "$C18/w" init -q -b main 2>/dev/null
HK(){ python3 -c 'import json,sys;print(json.dumps({"session_id":"s-h","cwd":sys.argv[2],"hook_event_name":"PreToolUse","tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$1" "$C18/w" | python3 -I "$HOOK" 2>&1; }
cat > "$C18/ptyrun.py" <<'PYEOF'
import os, pty, subprocess, sys, time, select
word = sys.argv[1]
cmd = sys.argv[2:]
os.environ["TF_OWNER_NONCE"] = "right-code" if word in ("wrong", "nope") else word
m, s = pty.openpty()
p = subprocess.Popen(cmd, stdin=s, stdout=s, stderr=s, close_fds=True)
time.sleep(0.8)
try:
    os.write(m, (word + "\n").encode())
except OSError:
    pass
out = b""
end = time.time() + 15
while time.time() < end:
    r, _, _ = select.select([m], [], [], 0.2)
    if r:
        try:
            d = os.read(m, 4096)
        except OSError:
            break
        if not d: break
        out += d
    elif p.poll() is not None:
        break
os.close(s)
p.wait()
sys.stdout.write(out.decode("utf-8", "replace"))
sys.exit(p.returncode)
PYEOF
PTY(){ python3 "$C18/ptyrun.py" "$@"; }
idof(){ printf '%s' "$1" | python3 -c 'import re,sys;m=re.findall(r"allow-once ([0-9a-f]{12})",sys.stdin.read());print(m[-1] if m else "")'; }
for cmd in "sudo ls" "rm -rf /var/lib/real-data" "./deploy.sh"; do
  out="$(HK "$cmd")"
  has "$out" '"permissionDecision": "deny"' "HARD $cmd denied"
  ID="$(idof "$out")"
  eq "${#ID}" "12" "deny for [$cmd] prints a 12 char id"
  has "$(python3 -I "$SWB" pending)" "$ID" "pending lists the id for [$cmd]"
  # an agent cannot run allow-once: no terminal, CLAUDECODE set, or a claude ancestor
  rc=0; out2="$(python3 -I "$SWB" allow-once "$ID" </dev/null 2>&1)" || rc=$?
  eq "$rc" "6" "agent allow-once without a terminal refused [$cmd]"
  rc=0; out2="$(CLAUDECODE=1 PTY "$ID" python3 -I "$SWB" allow-once "$ID" 2>&1)" || rc=$?
  eq "$rc" "6" "allow-once with CLAUDECODE refused [$cmd]"
  rc=0; out2="$(TF_SWITCH_PROC=claude PTY "$ID" python3 -I "$SWB" allow-once "$ID" 2>&1)" || rc=$?
  eq "$rc" "6" "allow-once with a claude ancestor refused [$cmd]"
  has "$(HK "$cmd")" '"permissionDecision": "deny"' "still denied before the owner answers [$cmd]"
  rc=0; out2="$(PTY "$ID" python3 -I "$SWB" allow-once "$ID" 2>&1)" || rc=$?
  eq "$rc" "0" "owner allow-once rc [$cmd]"
  eq "$(HK "$cmd")" "" "the exact call passes after allow-once [$cmd]"
  has "$(HK "$cmd")" '"permissionDecision": "deny"' "a permit is single use [$cmd]"
done
has "$(HK "sudo ls -l")" '"permissionDecision": "deny"' "a permit fits one exact call only"
# the agent also cannot run allow-once through the hook
has "$(HK "tf-switch allow-once abcdef012345")" '"permissionDecision": "deny"' "hook denies an agent tf-switch allow-once"

export TF_JADE_CMD="$C18_OLD_JADE"; [ -n "$C18_OLD_JADE" ] || unset TF_JADE_CMD
export TF_STATE="$C18_OLD_STATE" HOME="$C18_OLD_HOME" TF_TEST="$C18_OLD_TEST" TF_SWITCH_PROC="$C18_OLD_PROC" TF_COORD_DIR="$C18_OLD_COORD"
[ -n "$C18_OLD_STATE" ] || unset TF_STATE; [ -n "$C18_OLD_TEST" ] || unset TF_TEST; [ -n "$C18_OLD_PROC" ] || unset TF_SWITCH_PROC; [ -n "$C18_OLD_COORD" ] || unset TF_COORD_DIR
rm -rf "$C18"
[ -n "${C18_STANDALONE-}" ] && echo "v118-coord: all ok ($n checks)"
true
