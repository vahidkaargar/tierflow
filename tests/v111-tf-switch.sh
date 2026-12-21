# TierFlow 1.11 tf-switch CLI checks. Runs standalone (bash tests/v111-tf-switch.sh) or sourced by tests/v111.sh.
# Temp state, no network, no claude CLI. Pass with an empty HOME and CI=1. Owner steps run on a real pty.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  SWC_STANDALONE=1
fi
SWC="$(mktemp -d)"
SWC_OLD_STATE="${TF_STATE-}"; SWC_OLD_HOME="${HOME-}"; SWC_OLD_TEST="${TF_TEST-}"; SWC_OLD_PROC="${TF_SWITCH_PROC-}"
export TF_TEST=1 TF_STATE="$SWC/state" HOME="$SWC/home" TF_SWITCH_PROC=bash
unset CLAUDECODE
mkdir -p "$TF_STATE" "$HOME"
: > "$TF_STATE/.tf-test-marker"
CLI="$D/plugins/tierflow/bin/tf-switch"
HOOK="$D/plugins/tierflow/hooks/tf-switch.py"
SW(){ python3 "$CLI" "$@"; }
[ -f "$CLI" ] && ok || { echo "FAIL: tf-switch missing"; exit 1; }
cat > "$SWC/ptyrun.py" <<'PYEOF'
import os, pty, subprocess, sys, time
word = sys.argv[1]
cmd = sys.argv[2:]
if os.environ.get("PTY_FIXED_NONCE", "1") == "1":
    os.environ["TF_OWNER_NONCE"] = "right-code" if (word in ("wrong", "nope") or (len(cmd) > 2 and cmd[-2] == "preset" and word != cmd[-1])) else word
import select
m, s = pty.openpty()
p = subprocess.Popen(cmd, stdin=s, stdout=s, stderr=s, close_fds=True)
# keep the slave end open here: macOS drops the child's output (and fails writes with EIO) once every slave fd is closed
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
PTY(){ python3 "$SWC/ptyrun.py" "$@"; }
cat > "$SWC/q.py" <<'PYEOF'
import importlib.machinery, importlib.util, json, os, sys
p = os.environ["SWC_HOOK"]
ld = importlib.machinery.SourceFileLoader("h", p); sp = importlib.util.spec_from_loader("h", ld)
h = importlib.util.module_from_spec(sp); ld.exec_module(h)
what = sys.argv[1]
if what == "state":
    st = h.load_state(); print(json.dumps({"sw": st["switches"], "problem": st["problem"], "cap": st.get("spend_cap")}, sort_keys=True))
elif what == "ledger":
    recs, prob = h.read_ledger(); print(len(recs), prob)
elif what == "pend":
    it = {"switch": sys.argv[2], "repo": "/r", "remote_url": "/b.git", "ref": "refs/heads/main", "sha": sys.argv[3]}
    print(h.write_pending(it, "git push origin main", "s1"))
elif what == "permit":
    it = {"switch": "merge-main", "repo": "/r", "remote_url": "/b.git", "ref": "refs/heads/main", "sha": sys.argv[2]}
    print(h.permit_ok(it))
elif what == "use":
    it = {"switch": "merge-main", "repo": "/r", "remote_url": "/b.git", "ref": "refs/heads/main", "sha": sys.argv[2]}
    pth = os.path.join(h.sw_dir(), "permits", h.item_key(it) + ".json")
    d = json.load(open(pth)); d["used"] = True; json.dump(d, open(pth, "w"))
PYEOF
export SWC_HOOK="$HOOK"
Q(){ python3 "$SWC/q.py" "$@"; }
SHA_A=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa; SHA_B=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb

# 1 reads on empty state
out="$(SW show)"; has "$out" "merge-main" "show lists switches"; has "$out" "spend" "show lists spend"
eq "$(printf '%s\n' "$out" | grep -c ' on$')" "7" "show: all seven on at start"
eq "$(SW show --json | python3 -c 'import json,sys;d=json.load(sys.stdin);print(sum(1 for v in d["switches"].values() if v=="on"))')" "7" "show --json all on"
out="$(SW log)"; has "$out" "No changes" "log empty"
out="$(SW pending)"; has "$out" "Nothing is waiting" "pending empty"
[ ! -e "$TF_STATE/switches/ledger.jsonl" ] && ok || { echo "FAIL: reads wrote a ledger"; exit 1; }

# 2 agent routes refused: no tty, CLAUDECODE, fake claude ancestor, wrong word
rc=0; out="$(SW merge-main off </dev/null 2>&1)" || rc=$?
eq "$rc" "6" "no tty refused"; has "$out" "terminal" "no tty says why"
rc=0; out="$(CLAUDECODE=1 PTY off python3 "$CLI" merge-main off 2>&1)" || rc=$?
eq "$rc" "6" "CLAUDECODE refused on a pty"; has "$out" "CLAUDECODE" "CLAUDECODE says why"
rc=0; out="$(TF_SWITCH_PROC="node claude bash" PTY off python3 "$CLI" merge-main off 2>&1)" || rc=$?
eq "$rc" "6" "claude ancestor refused on a pty"; has "$out" "claude" "ancestor says why"
rc=0; out="$(PTY wrong python3 "$CLI" merge-main off 2>&1)" || rc=$?
eq "$rc" "6" "wrong word refused"
rc=0; out="$(SW check-owner </dev/null 2>&1)" || rc=$?
eq "$rc" "6" "check-owner no tty rc 6"; has "$out" "no" "check-owner prints why"
rc=0; out="$(PTY x python3 "$CLI" check-owner 2>&1)" || rc=$?
eq "$rc" "0" "check-owner ok on a pty"
[ ! -e "$TF_STATE/switches/ledger.jsonl" ] && ok || { echo "FAIL: refused calls wrote a ledger"; exit 1; }

# 3 owner change: one ledger line, state follows, chain verifies
rc=0; out="$(PTY off python3 "$CLI" merge-main off 2>&1)" || rc=$?
eq "$rc" "0" "owner merge-main off rc"
eq "$(Q ledger)" "1 None" "one ledger line, chain ok"
eq "$(Q state | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["sw"]["merge-main"],d["problem"])')" "off None" "state shows off, no problem"
eq "$(wc -l < "$TF_STATE/switches/ledger.jsonl" | tr -d ' ')" "1" "ledger has one line"
has "$(SW log)" "merge-main on -> off by owner" "log shows the change"
eq "$(SW log --json | python3 -c 'import json,sys;print(len(json.load(sys.stdin)["records"]))')" "1" "log --json one record"
out="$(SW merge-main off </dev/null)"; has "$out" "already off" "no-op says already"
eq "$(Q ledger)" "1 None" "no-op wrote no line"

# 4 spend off, floor, unknown, bad value
rc=0; out="$(PTY off python3 "$CLI" spend off 2>&1)" || rc=$?
eq "$rc" "6" "spend off refused"; has "$out" "spend has no safe off yet" "spend refusal text"
rc=0; out="$(PTY off python3 "$CLI" money off 2>&1)" || rc=$?
eq "$rc" "6" "floor name refused"; has "$out" "floor" "floor text"
rc=0; out="$(PTY off python3 "$CLI" nothing off 2>&1)" || rc=$?
eq "$rc" "6" "unknown switch refused"
rc=0; out="$(PTY off python3 "$CLI" delete maybe 2>&1)" || rc=$?
eq "$rc" "6" "bad value refused"
eq "$(Q ledger)" "1 None" "refusals wrote nothing"

# 5 presets: one line per changed switch, preset.json, careful/normal all on, autopilot only merge-integration off
rc=0; out="$(PTY autopilot python3 "$CLI" preset autopilot 2>&1)" || rc=$?
eq "$rc" "0" "preset autopilot rc"
eq "$(Q ledger)" "3 None" "autopilot: merge-main back on + merge-integration off = 2 more lines"
eq "$(Q state | python3 -c 'import json,sys;d=json.load(sys.stdin)["sw"];print(" ".join(k for k in sorted(d) if d[k]=="off"))')" "merge-integration" "autopilot: only merge-integration off"
eq "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["preset"])' "$TF_STATE/preset.json")" "autopilot" "preset.json written"
rc=0; out="$(PTY careful python3 "$CLI" preset autopilot 2>&1)" || rc=$?
eq "$rc" "6" "preset wrong word refused"
rc=0; out="$(SW preset careful </dev/null 2>&1)" || rc=$?
eq "$rc" "6" "preset no tty refused"
rc=0; out="$(CLAUDECODE=1 PTY careful python3 "$CLI" preset careful 2>&1)" || rc=$?
eq "$rc" "6" "preset CLAUDECODE refused"
rc=0; out="$(PTY bogus python3 "$CLI" preset bogus 2>&1)" || rc=$?
eq "$rc" "6" "unknown preset refused"
eq "$(Q ledger)" "3 None" "refused presets wrote nothing"
rc=0; out="$(PTY careful python3 "$CLI" preset careful 2>&1)" || rc=$?
eq "$rc" "0" "preset careful rc"
eq "$(Q ledger)" "4 None" "careful: one change line"
eq "$(Q state | python3 -c 'import json,sys;d=json.load(sys.stdin)["sw"];print(sum(1 for v in d.values() if v=="on"))')" "7" "careful: all seven on"
rc=0; out="$(PTY normal python3 "$CLI" preset normal 2>&1)" || rc=$?
eq "$rc" "0" "preset normal rc"
eq "$(Q ledger)" "4 None" "normal: nothing to change, no lines"
eq "$(python3 -c 'import json,sys;print(json.load(open(sys.argv[1]))["preset"])' "$TF_STATE/preset.json")" "normal" "preset.json normal"
has "$(SW show)" "preset: normal" "show names the preset"

# 6 hand-edited state.json reads all on with a problem
SWT="$TF_STATE/switches"
cp "$SWT/state.json" "$SWC/state.keep"
python3 - "$SWT/state.json" <<'PYEOF'
import json, sys
d = json.load(open(sys.argv[1])); d["switches"]["delete"] = "off"; json.dump(d, open(sys.argv[1], "w"))
PYEOF
out="$(SW show)"; has "$out" "PROBLEM" "show reports hand-edited state"
eq "$(printf '%s\n' "$out" | grep -c ' on$')" "7" "hand-edited state reads all on"
eq "$(SW show --json | python3 -c 'import json,sys;d=json.load(sys.stdin);print(bool(d["problem"]))')" "True" "show --json carries the problem"
rc=0; out="$(PTY off python3 "$CLI" delete off 2>&1)" || rc=$?
eq "$rc" "6" "change on damaged state refused"
eq "$(Q ledger)" "4 None" "damaged state: no new line"
cp "$SWC/state.keep" "$SWT/state.json"
eq "$(Q state | python3 -c 'import json,sys;print(json.load(sys.stdin)["problem"])')" "None" "restored state is clean"

# 7 spend cap
rc=0; out="$(SW cap spend 5 </dev/null 2>&1)" || rc=$?
eq "$rc" "6" "cap no tty refused"
rc=0; out="$(PTY cap python3 "$CLI" cap spend abc 2>&1)" || rc=$?
eq "$rc" "6" "cap non number refused"
rc=0; out="$(PTY cap python3 "$CLI" cap spend 5 2>&1)" || rc=$?
eq "$rc" "0" "cap set rc"
eq "$(Q state | python3 -c 'import json,sys;d=json.load(sys.stdin);print(d["cap"],d["problem"])')" "5 None" "cap in state, state still clean"
eq "$(Q ledger)" "5 None" "cap wrote one ledger line"
has "$(SW log)" "spend-cap 0 -> 5 by owner" "log shows the cap"
eq "$(Q state | python3 -c 'import json,sys;print(json.load(sys.stdin)["sw"]["spend"])')" "on" "spend still on after cap"

# 8 pending and allow-once
ID="$(Q pend merge-main $SHA_A)"
eq "${#ID}" "12" "pending id is 12 chars"
has "$(SW pending)" "$ID" "pending lists the item"
eq "$(SW pending --json | python3 -c 'import json,sys;print(len(json.load(sys.stdin)))')" "1" "pending --json one item"
rc=0; out="$(SW allow-once "$ID" </dev/null 2>&1)" || rc=$?
eq "$rc" "6" "allow-once no tty refused"
rc=0; out="$(CLAUDECODE=1 PTY "$ID" python3 "$CLI" allow-once "$ID" 2>&1)" || rc=$?
eq "$rc" "6" "allow-once CLAUDECODE refused"
rc=0; out="$(TF_SWITCH_PROC=claude PTY "$ID" python3 "$CLI" allow-once "$ID" 2>&1)" || rc=$?
eq "$rc" "6" "allow-once claude ancestor refused"
rc=0; out="$(PTY nope python3 "$CLI" allow-once "$ID" 2>&1)" || rc=$?
eq "$rc" "6" "allow-once wrong word refused"
eq "$(Q permit $SHA_A)" "False" "no permit before the owner answers"
rc=0; out="$(PTY x python3 "$CLI" allow-once zzzz 2>&1)" || rc=$?
eq "$rc" "6" "allow-once bad id refused"
rc=0; out="$(PTY x python3 "$CLI" allow-once 000000000000 2>&1)" || rc=$?
eq "$rc" "6" "allow-once unknown id refused"
rc=0; out="$(PTY "$ID" python3 "$CLI" allow-once "$ID" 2>&1)" || rc=$?
eq "$rc" "0" "allow-once owner rc"
eq "$(Q permit $SHA_A)" "True" "permit fits the exact item"
eq "$(Q permit $SHA_B)" "False" "permit for sha A does not fit sha B"
has "$(SW pending)" "PERMITTED" "pending shows the permit"
Q use $SHA_A
eq "$(Q permit $SHA_A)" "False" "used permit refused"
eq "$(Q ledger)" "5 None" "permit is not a switch change"
IDS="$(Q pend spend $SHA_A)"
rc=0; out="$(PTY "$IDS" python3 "$CLI" allow-once "$IDS" 2>&1)" || rc=$?
eq "$rc" "6" "allow-once spend refused"; has "$out" "spend has no safe off yet" "spend permit text"
IDU="$(Q pend merge-main unknown)"
rc=0; out="$(PTY "$IDU" python3 "$CLI" allow-once "$IDU" 2>&1)" || rc=$?
eq "$rc" "6" "allow-once unpinned item refused"

# 8b allow-once of a plugin-code edit (permit-only item): owner only, one use
cat > "$SWC/hk.py" <<'PYEOF'
import json, os, subprocess, sys
cmd = sys.argv[2]
p = subprocess.run([sys.executable, sys.argv[1]], input=json.dumps({"session_id": "s", "cwd": os.environ["SWC"], "hook_event_name": "PreToolUse",
                   "tool_name": "Bash", "tool_input": {"command": cmd}}), capture_output=True, text=True, timeout=30)
if p.returncode != 0:
    print("bad rc %d" % p.returncode); sys.exit(0)
if not p.stdout.strip():
    print("pass"); sys.exit(0)
h = json.loads(p.stdout)["hookSpecificOutput"]
print(("deny " + h.get("permissionDecisionReason", "")) if h.get("permissionDecision") == "deny" else "warn " + h.get("additionalContext", ""))
PYEOF
export SWC
PCMD="echo x > $D/plugins/tierflow/hooks/hooks.json"
HK(){ python3 "$SWC/hk.py" "$HOOK" "$PCMD"; }
out="$(HK)"
case "$out" in deny*) ok;; *) echo "FAIL: plugin-code edit is HARD first (gate integrity): [$out]"; exit 1;; esac
has "$out" "allow-once" "plugin-code warning names allow-once"
IDP="$(printf '%s' "$out" | sed -n 's/.*allow-once \([0-9a-f]\{12\}\).*/\1/p' | head -n 1)"
eq "${#IDP}" "12" "plugin-code pending id found in the deny text"
rc=0; out="$(SW allow-once "$IDP" </dev/null 2>&1)" || rc=$?
eq "$rc" "6" "plugin-code allow-once: no tty (non-owner) refused"
rc=0; out="$(PTY nope python3 "$CLI" allow-once "$IDP" 2>&1)" || rc=$?
eq "$rc" "6" "plugin-code allow-once: wrong word (non-owner) refused"
rc=0; out="$(TF_SWITCH_PROC=claude PTY "$IDP" python3 "$CLI" allow-once "$IDP" 2>&1)" || rc=$?
eq "$rc" "6" "plugin-code allow-once: claude ancestor refused"
case "$(HK)" in deny*) ok;; *) echo "FAIL: refused owner steps must not open the edit"; exit 1;; esac
rc=0; out="$(PTY "$IDP" python3 "$CLI" allow-once "$IDP" 2>&1)" || rc=$?
eq "$rc" "0" "plugin-code allow-once: owner rc 0"; has "$out" "Allowed once" "plugin-code allow-once says allowed"
eq "$(HK)" "pass" "plugin-code edit passes once with the owner permit"
case "$(HK)" in deny*) ok;; *) echo "FAIL: plugin-code permit must be single use"; exit 1;; esac

# 9 damaged ledger refuses changes
echo '{"junk":1}' >> "$SWT/ledger.jsonl"
rc=0; out="$(PTY off python3 "$CLI" delete off 2>&1)" || rc=$?
eq "$rc" "6" "damaged ledger refuses a change"
has "$(SW show)" "PROBLEM" "damaged ledger shows a problem"

# 10 usage
rc=0; out="$(SW 2>&1)" || rc=$?
eq "$rc" "6" "no args rc 6"
rc=0; out="$(SW show extra 2>&1)" || rc=$?
eq "$rc" "6" "show with junk rc 6"
rc=0; out="$(SW merge-main on --json 2>&1)" || rc=$?
eq "$rc" "6" "--json on a change refused"

# 11 1.15 lock: NOT installed path is labelled "not locked"; installed path (temp root, test mode) reads through the lock reader
PUSHJ='{"tool_name":"Bash","tool_input":{"command":"npm publish"},"cwd":"/tmp"}'
unset TF_LOCK_ROOT TF_LOCK_LIBEXEC TF_LOCKCTL
has "$(SW show)" "NOT LOCKED" "show says NOT LOCKED without the lock"
has "$(SW show --json)" '"locked": false' "show --json locked false" || true
out="$(printf '%s' "$PUSHJ" | python3 "$HOOK" pre 2>&1)"
has "$out" "not locked" "hook deny text says not locked"
LKR="$SWC/lockroot"; mkdir -p "$LKR/permits" "$LKR/tokens"; : > "$LKR/.tf-lock-test"
chmod 0755 "$LKR" "$LKR/permits" "$LKR/tokens"
: > "$LKR/used.log"; : > "$LKR/count.log"; chmod 0644 "$LKR/used.log" "$LKR/count.log"
python3 - "$D/lock" "$LKR" <<'PYEOF'
import importlib.util, os, sys
sp = importlib.util.spec_from_file_location("tll", os.path.join(sys.argv[1], "tf_lock_ledger.py"))
m = importlib.util.module_from_spec(sp); sp.loader.exec_module(m)
m.init_state(sys.argv[2], "owner")
PYEOF
cat > "$SWC/fakelockctl" <<'SHEOF'
#!/bin/sh
echo "$@" > "$FAKE_LOG"
exit "${FAKE_RC:-0}"
SHEOF
chmod +x "$SWC/fakelockctl"
export TF_LOCK_ROOT="$LKR" TF_LOCK_LIBEXEC="$D/lock" TF_LOCKCTL="$SWC/fakelockctl" FAKE_LOG="$SWC/fake.log"
has "$(SW show)" "lock: installed" "show says installed with a test lock root"
has "$(SW show --json)" '"delete": "on"' "installed show reads the root state through the reader"
out="$(printf '%s' "$PUSHJ" | python3 "$HOOK" pre 2>&1)"; rc=$?
eq "$rc" "0" "installed: plugin hook shim exits 0"; eq "$out" "" "installed: plugin hook shim prints nothing"
rc=0; out="$(SW delete off 2>&1)" || rc=$?
eq "$rc" "0" "installed: owner verb goes to the lock writer"; eq "$(cat "$FAKE_LOG")" "set delete off" "installed: writer got 'set delete off'"
export FAKE_RC=4; rc=0; out="$(SW preset autopilot 2>&1)" || rc=$?; unset FAKE_RC
eq "$rc" "6" "installed: writer refusal (exit 4) refused"; eq "$(cat "$FAKE_LOG")" "preset autopilot" "installed: writer got preset"
rc=0; out="$(SW cap spend 5 2>&1)" || rc=$?
eq "$(cat "$FAKE_LOG")" "cap 5" "installed: writer got 'cap 5'"
# the library cannot write with the lock installed
out="$(python3 -c 'import importlib.machinery as m,importlib.util as u,sys
l=m.SourceFileLoader("h",sys.argv[1]);s=u.spec_from_loader("h",l);h=u.module_from_spec(s);l.exec_module(h)
try:
    h.set_switch("delete","off")
except ValueError as e:
    print("refused",e)' "$HOOK")"
has "$out" "refused" "installed: set_switch refused by the library"
# owner token (guard rail): valid token for stop-resume works once; wrong action and a used token do not
python3 - "$LKR" <<'PYEOF'
import json, os, sys, time
r = sys.argv[1]
json.dump({"nonce": "aa11", "action": "stop-resume", "exp": time.time() + 60, "by": "owner"}, open(os.path.join(r, "tokens", "aa11.json"), "w"))
os.chmod(os.path.join(r, "tokens", "aa11.json"), 0o644)
PYEOF
GT='import importlib.machinery as m,importlib.util as u,sys
l=m.SourceFileLoader("g",sys.argv[1]);s=u.spec_from_loader("g",l);g=u.module_from_spec(s);l.exec_module(g)
print(g.owner_ok(sys.argv[2], "x"))'
out="$(python3 -c "$GT" "$D/plugins/tierflow/bin/tf_gate.py" "tf-stop --resume")"
eq "$out" "None" "installed: valid prove token accepted"
has "$(cat "$LKR/used.log")" "token aa11 stop-resume" "installed: token use recorded in used.log"
out="$(python3 -c "$GT" "$D/plugins/tierflow/bin/tf_gate.py" "tf-stop --resume")"
has "$out" "owner token" "installed: a used token is refused"
out="$(python3 -c "$GT" "$D/plugins/tierflow/bin/tf_gate.py" "tf-fable leader")"
has "$out" "owner token" "installed: no token for fable-leader refused"
# fable-clear and takeover-other: locked mode must not dead-end `tf-fable leader clear` and the other tf-takeover modes
python3 - "$LKR" <<'PYEOF'
import json, os, sys, time
r = sys.argv[1]
for nonce, act in (("bb22", "fable-clear"), ("cc33", "takeover-other")):
    p = os.path.join(r, "tokens", nonce + ".json")
    json.dump({"nonce": nonce, "action": act, "exp": time.time() + 60, "by": "owner"}, open(p, "w"))
    os.chmod(p, 0o644)
PYEOF
out="$(python3 -c "$GT" "$D/plugins/tierflow/bin/tf_gate.py" "tf-takeover restore")"
has "$out" "owner token" "installed: a takeover-other token does not open takeover-restore"
out="$(python3 -c "$GT" "$D/plugins/tierflow/bin/tf_gate.py" "tf-fable clear")"
eq "$out" "None" "installed: fable-clear token accepted for tf-fable clear"
has "$(cat "$LKR/used.log")" "token bb22 fable-clear" "installed: fable-clear use recorded in used.log"
out="$(python3 -c "$GT" "$D/plugins/tierflow/bin/tf_gate.py" "tf-fable clear")"
has "$out" "owner token" "installed: a used fable-clear token is refused"
out="$(python3 -c "$GT" "$D/plugins/tierflow/bin/tf_gate.py" "tf-takeover remove")"
eq "$out" "None" "installed: takeover-other token accepted for tf-takeover remove"
has "$(cat "$LKR/used.log")" "token cc33 takeover-other" "installed: takeover-other use recorded in used.log"
# improve-enable and units-rollback: the two other owner-gated tools must not dead-end either
python3 - "$LKR" <<'PYEOF'
import json, os, sys, time
r = sys.argv[1]
for nonce, act in (("dd44", "improve-enable"), ("ee55", "units-rollback")):
    p = os.path.join(r, "tokens", nonce + ".json")
    json.dump({"nonce": nonce, "action": act, "exp": time.time() + 60, "by": "owner"}, open(p, "w"))
    os.chmod(p, 0o644)
PYEOF
out="$(python3 -c "$GT" "$D/plugins/tierflow/bin/tf_gate.py" "tf-units rollback")"
eq "$out" "None" "installed: units-rollback token accepted for tf-units rollback"
has "$(cat "$LKR/used.log")" "token ee55 units-rollback" "installed: units-rollback use recorded in used.log"
out="$(python3 -c "$GT" "$D/plugins/tierflow/bin/tf_gate.py" "tf-improve enable")"
eq "$out" "None" "installed: improve-enable token accepted for tf-improve enable"
has "$(cat "$LKR/used.log")" "token dd44 improve-enable" "installed: improve-enable use recorded in used.log"
out="$(python3 -c "$GT" "$D/plugins/tierflow/bin/tf_gate.py" "tf-improve enable")"
has "$out" "owner token" "installed: a used improve-enable token is refused"
# the tools ask the gate with exactly the action names that TOKEN_ACTIONS maps (no unit name appended)
has "$(grep -c 'owner_ok("tf-units rollback",' "$D/plugins/tierflow/bin/tf-units")" "1" "tf-units asks the gate for the fixed action tf-units rollback"
has "$(grep -c '_owner("tf-improve enable",' "$D/plugins/tierflow/bin/tf-improve")" "1" "tf-improve asks the gate for tf-improve enable"
# Fable count comes from count.log
DAY="$(date +%F)"; printf 'fable %s s1\nfable %s -\n' "$DAY" "$DAY" >> "$LKR/count.log"
has "$(python3 "$D/plugins/tierflow/bin/tf-fable" status 2>&1)" "calls today: 2 of 3" "installed: Fable count read from count.log"
unset TF_LOCK_ROOT TF_LOCK_LIBEXEC TF_LOCKCTL FAKE_LOG

if [ -n "${SWC_STANDALONE-}" ]; then
  export TF_STATE="$SWC_OLD_STATE" HOME="$SWC_OLD_HOME" TF_TEST="$SWC_OLD_TEST" TF_SWITCH_PROC="$SWC_OLD_PROC"
  rm -rf "$SWC"
  echo "v111-tf-switch: $n checks passed"
fi
