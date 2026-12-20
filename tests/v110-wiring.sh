# TierFlow 1.10 wiring checks. Runs standalone (bash tests/v110-wiring.sh) or sourced by tests/v110.sh.
# hooks.json, the stop file name, the loop counter key, the daemon passes, task head, drift argv, status line, scrub.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  WW_STANDALONE=1
fi
WW="$(mktemp -d)"
WW_OLD_STATE="${TF_STATE-}"; WW_OLD_TEST="${TF_TEST-}"
export TF_TEST=1
export TF_STATE="$WW/state"; mkdir -p "$TF_STATE"
WB="$D/plugins/tierflow/bin"; WP="$D/plugins/tierflow/hooks/tf-pulse.py"; WH="$D/plugins/tierflow/hooks/hooks.json"
PULSE(){ printf '%s' "$2" | PYTHONDONTWRITEBYTECODE=1 python3 -I "$WP" "$1"; }
EVPY(){ PYTHONDONTWRITEBYTECODE=1 python3 -I - "$@" <<'PY'
import sys, importlib.machinery, importlib.util
l = importlib.machinery.SourceFileLoader("tfe", sys.argv[1])
s = importlib.util.spec_from_loader("tfe", l); m = importlib.util.module_from_spec(s); l.exec_module(m)
print(eval(sys.argv[2], {"m": m, "sys": sys}))
PY
}

# 1. hooks.json: five pulse events plus PostToolUseFailure, same guard, timeout 5, tf-hook entries kept
HJ="$(python3 -I - "$WH" <<'PY'
import json, sys
h = json.load(open(sys.argv[1]))["hooks"]
want = {"SessionStart": "session-start", "PreToolUse": "pre", "PostToolUse": "post", "Stop": "stop",
        "SubagentStop": "subagent-stop", "PostToolUseFailure": "post"}
bad = []
for ev, arg in want.items():
    es = [e for e in h.get(ev, []) for x in e["hooks"] if "tf-pulse.py" in x["command"]]
    if len(es) != 1:
        bad.append(ev + ":count"); continue
    x = es[0]["hooks"][0]
    if not x["command"].startswith('f="${CLAUDE_PLUGIN_ROOT}/hooks/tf-pulse.py"; [ -f "$f" ] || exit 0; python3 "$f" ' + arg) or x["command"].split()[-1] != arg:
        bad.append(ev + ":command")
    if x.get("timeout") != 5:
        bad.append(ev + ":timeout")
    if ev in ("PreToolUse", "PostToolUse", "PostToolUseFailure") and es[0].get("matcher") != "*":
        bad.append(ev + ":matcher")
old = [e for e in h["PreToolUse"] for x in e["hooks"] if "tf-hook.py" in x["command"]]
if len(old) != 3:
    bad.append("tf-hook entries changed")
print(",".join(bad) or "good")
PY
)"
eq "$HJ" "good" "hooks.json wiring"

# 2. guard stop file uses the tf-events file name: stopped(sid) sees it, tf-pulse pre denies
SID='guard/loop sid:1'
printf '%s' '{"session_id":"guard/loop sid:1","cwd":"'"$WW"'"}' | python3 -I "$WP" session-start >/dev/null 2>&1 || true
PYTHONDONTWRITEBYTECODE=1 python3 -I - "$WB/tf-watch-guard" "$SID" <<'PY'
import sys, importlib.machinery, importlib.util
l = importlib.machinery.SourceFileLoader("tfg", sys.argv[1])
s = importlib.util.spec_from_loader("tfg", l); m = importlib.util.module_from_spec(s); l.exec_module(m)
assert m.write_stop(sys.argv[2], "loop test", 1.0) is True
PY
n_stop="$(ls "$TF_STATE/stop" | wc -l | tr -d ' ')"
eq "$n_stop" "1" "one stop file written"
case "$(ls "$TF_STATE/stop")" in */*|*" "*|*:*) echo "FAIL: stop file name not safe"; exit 1;; *) ok;; esac
eq "$(EVPY "$WB/tf-events" "m.stopped(sys.argv[3])" "$SID")" "loop test" "tf-events stopped() sees the guard stop file"
out="$(PULSE pre '{"session_id":"guard/loop sid:1","tool_name":"Bash","tool_input":{"command":"ls"},"tool_use_id":"t0"}')"
has "$out" '"permissionDecision": "deny"' "tf-pulse pre denies after a guard stop"
has "$out" '"continue": false' "pre also ends the turn"
eq "$(EVPY "$WB/tf-events" "m.stopped('other')")" "None" "other session not stopped"
rm -rf "$TF_STATE/stop"

# 3. three equal failures via tf-pulse post (both hook names) -> guard loop-guard -> tf-ladder -> stop file -> pre deny
# (a plain session id here: tf-ladder names its stop file with its own sanitiser, tf-events with safe_id; they agree
# on plain ids only)
SID='guardloop1'
for i in 1 2 3; do
  PULSE post '{"session_id":"guardloop1","cwd":"'"$WW"'","hook_event_name":"PostToolUseFailure","tool_name":"Bash","tool_input":{"command":"make test"},"tool_use_id":"f'$i'","error":"Exit code 1"}' >/dev/null
done
LF="$(ls "$TF_STATE/events/.loop" 2>/dev/null | head -n 1)"
[ -n "$LF" ] && ok || { echo "FAIL: no loop counter file"; exit 1; }
eq "$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["count"])' "$TF_STATE/events/.loop/$LF")" "3" "pulse loop counter is 3"
# 1.11: the guard goes through tf-ladder. Round 1 writes no stop file and delivers the help text; with no tf-ladder-deep
# the stop comes after round 2 (the third new key). A bin copy without tf-ladder-deep stands in for "deep is absent".
WBN="$WW/bin-nodeep"; mkdir -p "$WBN"
for f in "$WB"/*; do
  case "$f" in */tf-ladder-deep|*/__pycache__) ;; *) cp -R "$f" "$WBN/";; esac
done
export TF_ARBITER_CMD="echo coach-help"
out="$(python3 -I "$WBN/tf-watch-guard" scan --json --apply 2>&1)"
has "$out" "loop-guard" "guard scan reports loop-guard"
has "$out" "Help round 1 started." "round 1 tells the worker help started"
eq "$(EVPY "$WB/tf-events" "m.stopped(sys.argv[3]) is None" "$SID")" "True" "round 1 writes no stop file"
KEY="$(ls "$TF_STATE/help" | /usr/bin/grep -E '\.json$' | /usr/bin/grep -v '^sid' | head -n 1)"
[ -n "$KEY" ] && ok || { echo "FAIL: no help item written by the ladder"; exit 1; }
KEY="${KEY%.json}"
HELP=""
for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
  HELP="$(python3 -I "$WBN/tf-ladder" deliver "$KEY" 2>/dev/null)"
  [ -n "$HELP" ] && break
  sleep 0.5
done
[ -n "$HELP" ] && ok || { echo "FAIL: ladder help not delivered for $KEY"; exit 1; }
eq "$(python3 -I "$WBN/tf-ladder" deliver "$KEY" 2>/dev/null)" "" "ladder help is delivered once"
for r in 2 3; do
  for i in 1 2 3; do
    PULSE post '{"session_id":"guardloop1","cwd":"'"$WW"'","hook_event_name":"PostToolUseFailure","tool_name":"Bash","tool_input":{"command":"make test"},"tool_use_id":"f'$r$i'","error":"Exit code 1"}' >/dev/null
  done
  out="$(python3 -I "$WBN/tf-watch-guard" scan --json --apply 2>&1)"
  if [ "$r" = 2 ]; then
    has "$out" "Help round 2 started." "round 2 tells the worker help started"
    eq "$(EVPY "$WB/tf-events" "m.stopped(sys.argv[3]) is None" "$SID")" "True" "round 2 writes no stop file"
  fi
done
eq "$(EVPY "$WB/tf-events" "m.stopped(sys.argv[3]) is not None" "$SID")" "True" "loop-guard stop (after round 2, no deep) is seen by tf-events"
unset TF_ARBITER_CMD
out="$(PULSE pre '{"session_id":"guardloop1","tool_name":"Edit","tool_input":{"file_path":"x"},"tool_use_id":"t9"}')"
has "$out" '"permissionDecision": "deny"' "pre denies after loop-guard"
# PostToolUse with a failing exit counts the same way
for i in 1 2 3; do
  PULSE post '{"session_id":"plain1","hook_event_name":"PostToolUse","tool_name":"Bash","tool_input":{"command":"npm test"},"tool_use_id":"p'$i'","tool_response":{"exit_code":2}}' >/dev/null
done
eq "$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["count"])' "$TF_STATE/events/.loop/plain1.json")" "3" "plain session counter 3"
rm -rf "$TF_STATE/stop" "$TF_STATE/guard" "$TF_STATE/help"

# 4. drift model call: prompt before the variadic --tools flag, no tools, print mode (fake claude on PATH)
FB="$WW/fakebin"; mkdir -p "$FB"
printf '#!/bin/sh\nfor a in "$@"; do printf "[%%s]" "$a"; done > "%s/argv.log"\necho ok\n' "$WW" > "$FB/claude"; chmod +x "$FB/claude"
PATH="$FB:$PATH" python3 -I - "$WB/tf-watch-guard" <<'PY'
import sys, importlib.machinery, importlib.util
l = importlib.machinery.SourceFileLoader("tfg2", sys.argv[1])
s = importlib.util.spec_from_loader("tfg2", l); m = importlib.util.module_from_spec(s); l.exec_module(m)
r = m.model_says_drift({"goal": "fix login"}, {"subjects": ["a"]})
assert r is False, r
PY
ARGV="$(cat "$WW/argv.log")"
case "$ARGV" in "[-p]["*) ok;; *) echo "FAIL: argv does not start with -p then the prompt: $ARGV"; exit 1;; esac
case "$ARGV" in *"[--tools][]") ok;; *) echo "FAIL: argv must end with --tools and an empty value: $ARGV"; exit 1;; esac

# 5. status line command is tierflow, not tf
AP="$(cat "$WB/apply-perms.template.sh")"
has "$AP" '"command": "tierflow status --line"' "apply-perms statusLine is tierflow status --line"
case "$AP" in *'"tf status --line"'*) echo "FAIL: template still sets tf status --line"; exit 1;; *) ok;; esac
for c in tf tierflow tf-stop tf-events tf-watch-guard tf-watch-flake tf-supervisor; do
  case "$(grep '^CMDS=' "$D/install.sh")" in *" $c"*) ok;; *) echo "FAIL: CMDS lacks $c"; exit 1;; esac
done

# 6. task head is stored by tf-watch run, and one daemon loop runs guard and flake
WR="$WW/repo"; mkdir -p "$WR"
( cd "$WR" && git init -q && git -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m first )
WHEAD="$(git -C "$WR" rev-parse HEAD)"
( cd "$WR" && python3 -I "$WB/tf-watch" run --id headtest -- true >/dev/null 2>&1 ) || true
eq "$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1])).get("head"))' "$TF_STATE/watch/tasks/headtest.json")" "$WHEAD" "task head recorded"
( cd "$WW" && python3 -I "$WB/tf-watch" run --id nohead -- true >/dev/null 2>&1 ) || true
eq "$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1])).get("head"))' "$TF_STATE/watch/tasks/nohead.json")" "None" "no repo -> head None"
mkdir -p "$WW/home"
TF_WATCH_HARNESS_ROOT="$WW/harness" TF_WATCH_SESSIONS_DIR="$WW/sessions" HOME="$WW/home" CLAUDE_CONFIG_DIR="$WW/home/.claude" PYTHONDONTWRITEBYTECODE=1 TF_WATCH_LOOP_SEC=1 python3 -I - "$WB/tf-watch" "$TF_STATE/watch/heartbeat" <<'PY'
import sys, json, importlib.machinery, importlib.util
l = importlib.machinery.SourceFileLoader("tfw110", sys.argv[1])
s = importlib.util.spec_from_loader("tfw110", l); w = importlib.util.module_from_spec(s); l.exec_module(w)
seen = []
def wrap(attr, tag):
    f = getattr(w, attr)
    def g(now_):
        seen.append(tag)
        return f(now_)
    g.__name__ = f.__name__
    setattr(w, attr, g)
wrap("guard_step", "guard")
wrap("flake_tick", "flake")
LATER = ["lease", "outcomes", "wallet", "fleet", "research", "inventory", "improve"]
for t in LATER:
    wrap(t + "_tick", t)
w.daemon_loop(max_loops=1)
hb = json.load(open(sys.argv[2]))
# ordered superset of the 1.10 passes: guard then flake first, then the 1.11+ sections in their fixed order
assert seen == ["guard", "flake"] + LATER, seen

assert hb["modules"].get("guard") == "ok" and hb["modules"].get("flake") == "ok", hb["modules"]
assert hb["fails"] == 0, hb["fails"]
PY
ok

# 7. scrub: no home paths, tailnet hosts, routine ids or IPv4 (other than 127.0.0.1) in new files and docs
SC_H="/Us""ers/|/ho""me/[A-Za-z]"; SC_T="\\.ts""\\.net"; SC_R="tri""g_[0-9A-Za-z]"
SC_I='(^|[^0-9.])([0-9]{1,3}\.){3}[0-9]{1,3}([^0-9.]|$)'
files="$D/plugins/tierflow/bin/tf $D/plugins/tierflow/bin/tf-events $D/plugins/tierflow/bin/tf-stop $D/plugins/tierflow/bin/tf-supervisor $D/plugins/tierflow/bin/tf-watch-flake $D/plugins/tierflow/bin/tf-watch-guard $D/plugins/tierflow/hooks/tf-pulse.py $D/plugins/tierflow/hooks/hooks.json $D/plugins/tierflow/bin/apply-perms.template.sh $D/install.sh $D/README.md"
for f in "$D"/docs/specs/*1.10* "$D"/docs/plans/*1.10*; do files="$files $f"; done
for s_ in builder-mindset bug-hunter system-design decisions self-improvement init; do files="$files $D/plugins/tierflow/skills/$s_/SKILL.md"; done
tfiles=""; for f in "$D"/tests/v110*.sh; do tfiles="$tfiles $f"; done
bad=""
for f in $files; do
  [ -f "$f" ] || { echo "FAIL: scrub file missing: $f"; exit 1; }
  r="$(/usr/bin/grep -nE "$SC_H|$SC_T|$SC_R" "$f" | head -n 3 || true)"
  [ -z "$r" ] || bad="$bad $f:$r"
done
# test files spell the patterns out as text, so they get the IP check only
for f in $files $tfiles; do
  r="$(/usr/bin/grep -nE "$SC_I" "$f" | /usr/bin/grep -vE '127\.0\.0\.1|example|0\.0\.0\.0' | head -n 3 || true)"
  [ -z "$r" ] || bad="$bad $f:$r"
done
eq "$bad" "" "scrub: no home paths, tailnet hosts, routine ids or IPs in new files and docs"

rm -rf "$WW"
if [ -n "$WW_OLD_STATE" ]; then export TF_STATE="$WW_OLD_STATE"; fi
if [ -n "$WW_OLD_TEST" ]; then export TF_TEST="$WW_OLD_TEST"; else unset TF_TEST; fi
if [ -n "${WW_STANDALONE-}" ]; then echo "v110-wiring: $n checks passed"; fi
