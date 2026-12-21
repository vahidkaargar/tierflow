#!/usr/bin/env bash
# tierflow tests. No network, no claude CLI. Everything runs in a temp folder.
# Run: /bin/bash tests/run.sh
set -euo pipefail
D="$(cd "$(dirname "$0")/.." && pwd)"
# one private temp root for the whole run: every mktemp -d in a test lands under it and one EXIT trap removes it (TFT_EXTRA: dirs a test had to put elsewhere)
TFT="$(mktemp -d "${TMPDIR:-/tmp}/tft.XXXXXX")"; export TMPDIR="$TFT"; TFT_EXTRA=""
tf_cleanup(){ [ -z "${live-}" ] || kill "$live" 2>/dev/null || true; [ -z "${_tf_o-}" ] || [ ! -s "$_tf_o" ] || cat "$_tf_o"; rm -rf "$TFT"; for _x in ${TFT_EXTRA-}; do rm -rf "$_x"; done; }
_tf_o=""
trap tf_cleanup EXIT
export TF_STATE="$(mktemp -d)"; : > "$TF_STATE/.tf-test-marker"; H="$D/plugins/tierflow/hooks/tf-hook.py"; n=0
export CLAUDE_CODE_SESSION_ID=s1 CLAUDE_PID=$$ PYTHONDONTWRITEBYTECODE=1 TF_TUNE_CMD=true TF_TEST=1  # no detached tuner during tests; TF_TEST=1 plus the marker above opens the gated seams (TF_FAKE, TF_TUNE_CMD)
ok(){ n=$((n+1)); }
# tf_pre/tf_post wrap every sourced test file: it must parse (bash -n, catches 3.2 "bad substitution") and must run at least one check, else the run fails loudly
tf_pre(){ local e; e="$("$BASH" -n "$1" 2>&1)" || { echo "FAIL: $1 does not parse under bash $BASH_VERSION: $e"; exit 1; }
  case "$e" in *"bad substitution"*) echo "FAIL: $1: bad substitution: $e"; exit 1;; esac; _tf_n0=$n; _tf_o="$TFT/out.$n.$RANDOM"; : > "$_tf_o"; }
tf_post(){ local c=$((n-_tf_n0)) s; cat "$_tf_o"
  case "$(cat "$_tf_o")" in *"bad substitution"*) echo "FAIL: $1 printed bad substitution"; exit 1;; esac
  # a file that counts its own checks (no ok calls) prints "N checks passed" or "N checks ok"
  s="$(LC_ALL=C sed -n -E 's/.*[^0-9]([0-9]+) checks (passed|ok).*/\1/p' "$_tf_o" | tail -1)"; c=$((c+${s:-0})); rm -f "$_tf_o"; _tf_o=""
  echo "FILECOUNT $(basename "$1") $c"; [ "$c" -gt 0 ] || { echo "FAIL: $1 reported 0 checks (n=$n n0=$_tf_n0 s=[${s-}] PATH=$PATH sed=$(command -v sed))"; exit 1; }; }
eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
R(){ python3 -I "$D/plugins/tierflow/bin/tf-route" "$@" 2>&1; }

# routing (profile claude, rules only)
has "$(R 'summarize foo.py')" "role=tierflow:scout" "read-only->scout"
has "$(R 'rename FOO to BAR')" "role=tierflow:sprinter" "mechanical->sprinter"
has "$(R 'fix login bug')" "role=tierflow:builder" "default->builder"
has "$(R 'security review of auth')" "role=tierflow:scout" "hard read-only question->scout"
has "$(R 'security review of auth')" "effort=high" "hard question effort high"
has "$(R 'hard question: main risk of hooks block mode')" "role=tierflow:scout" "risk question->scout"
has "$(R 'draft a plan to migrate auth')" "role=tierflow:leader" "plan->leader"
has "$(R 'fix the race condition in cache')" "role=tierflow:leader" "hard fix->leader"
has "$(R 'check the screenshot')" "role=session" "vision->session"
has "$(R --mission 'migrate auth design across repos')" "path=A" "mission path A"
has "$(R --check || true)" "profile=claude" "check claude"
# router: fake JSON honoured; prose falls back to rules; rules win for read-only
printf '{"choices":[{"message":{"content":"{\\"routes\\":[{\\"i\\":1,\\"tier\\":\\"deep\\",\\"effort\\":\\"high\\",\\"reason\\":\\"x\\"}]}"}}]}' > "$TF_STATE/f.json"
has "$(TF_FAKE=$TF_STATE/f.json R 'redesign the cache layer')" "src=router" "router used"
has "$(TF_FAKE=$TF_STATE/f.json R 'summarize foo.py')" "role=tierflow:scout" "rules win read-only"
printf '{"choices":[{"message":{"content":"{\\"routes\\":[{\\"i\\":1,\\"tier\\":\\"main\\",\\"effort\\":\\"medium\\",\\"reason\\":\\"x\\"}]}"}}]}' > "$TF_STATE/m.json"
has "$(TF_FAKE=$TF_STATE/m.json R 'draft a plan to migrate auth')" "role=tierflow:leader" "plan rule beats router"
printf '{"choices":[{"message":{"content":"sorry"}}]}' > "$TF_STATE/p.json"
has "$(TF_FAKE=$TF_STATE/p.json R 'fix login bug')" "src=rules" "prose falls back"
has "$(R --dry-run 'token=abc123 mail a@b.co')" "[redacted]" "redact token"

# routing: ordinary words must not call the planner
has "$(R 'add a plan field to the user model')" "role=tierflow:builder" "plan as a noun->builder"
has "$(R 'update the design of the home page')" "role=tierflow:builder" "design as a noun->builder"
has "$(R 'fix the strategy class')" "role=tierflow:builder" "strategy as a noun->builder"
has "$(R 'add a risk column to the report')" "role=tierflow:builder" "risk column->builder"
has "$(R 'fix typo in the auth page title')" "role=tierflow:sprinter" "typo near auth->sprinter"
has "$(R --mission 'fix typo in the auth page title')" "path=B" "typo goal skips the planner"
has "$(R 'fix the auth bypass in auth.py and add a regression test')" "role=tierflow:leader" "auth fix->leader"
has "$(R --mission 'fix the security hole in the authentication check in auth.py and add a test for it')" "path=A" "security goal takes the planner path"
has "$(cat "$D/plugins/tierflow/skills/run/SKILL.md")" 'tf-route --mission "<goal>"' "orchestrator is told to ask for the path"
has "$(cat "$D/plugins/tierflow/skills/doctor/SKILL.md")" 'warn mode still denies' "doctor knows warn mode still denies"
has "$(R 'fix the date format bug')" "role=tierflow:builder" "format bug->builder"
has "$(R 'design a rate limiter')" "role=tierflow:leader" "design a->leader"
has "$(R 'fix the SQL injection vulnerability')" "role=tierflow:leader" "vulnerability->leader"
has "$(R 'fix the authentication loop')" "role=tierflow:leader" "authentication->leader"
has "$(R --check || true)" "deep=sonnet" "no opus by default"

# setup
S(){ python3 -I "$D/plugins/tierflow/bin/tf-setup" "$@"; }
S gateway --base https://x.invalid/v1 --fast a --main b --deep c >/dev/null
has "$(S env)" 'ANTHROPIC_DEFAULT_SONNET_MODEL="b"' "env map"
S claude >/dev/null
has "$(S show 2>/dev/null)" '"claude"' "back to claude"

# gateway detection
if ANTHROPIC_BASE_URL=https://gw.example ANTHROPIC_DEFAULT_HAIKU_MODEL= python3 -I "$D/plugins/tierflow/bin/tf-setup" detect >/dev/null 2>&1; then echo "FAIL: detect should rc=1"; exit 1; fi; ok
has "$(ANTHROPIC_BASE_URL=https://gw.example ANTHROPIC_DEFAULT_HAIKU_MODEL= python3 -I "$D/plugins/tierflow/bin/tf-setup" detect 2>&1 || true)" "tf-setup gateway --base https://gw.example/v1" "detect hint"
has "$(ANTHROPIC_BASE_URL=https://api.anthropic.com python3 -I "$D/plugins/tierflow/bin/tf-setup" detect 2>&1)" "ok:" "anthropic ok"
has "$(env ANTHROPIC_BASE_URL=https://gw.example ANTHROPIC_DEFAULT_HAIKU_MODEL=q ANTHROPIC_DEFAULT_SONNET_MODEL=a ANTHROPIC_DEFAULT_OPUS_MODEL=t python3 -I "$D/plugins/tierflow/bin/tf-setup" detect)" "ok:" "mapped ok"

# perms
has "$(S perms)" "Bash(tf-route:*)" "perms rules"
# Claude Code reads "/x" in a Read rule as relative to the settings file; absolute paths need "//x"
has "$(TF_HOME=/opt/kit S perms)" '"Read(//opt/kit/**)"' "perms read rule is absolute"

# launch + dotenv
S gateway --base https://x.invalid/v1 --fast a --main b --deep c >/dev/null
out="$(env -u ANTHROPIC_BASE_URL -u ANTHROPIC_DEFAULT_HAIKU_MODEL -u ANTHROPIC_AUTH_TOKEN TF_KEY=k123 python3 -I "$D/plugins/tierflow/bin/tf-launch" --print)"
has "$out" "ANTHROPIC_BASE_URL=https://x.invalid" "launch base"
has "$out" "ANTHROPIC_DEFAULT_HAIKU_MODEL=a" "launch alias"
has "$out" "ANTHROPIC_AUTH_TOKEN=<redacted>" "launch token redacted"
case "$out" in *k123*) echo "FAIL: key leaked"; exit 1;; *) ok;; esac
has "$(S dotenv)" ".env" "dotenv path"
case "$(cat "$TF_STATE/.env")" in *k123*|*TOKEN=*) echo "FAIL: key in .env"; exit 1;; *) ok;; esac
has "$(S perms)" "apply-perms.sh" "perms script"
[ -x "$TF_STATE/apply-perms.sh" ] && ok || { echo "FAIL: apply-perms.sh not written"; exit 1; }
S claude >/dev/null

# ping on a dead endpoint reports failure, not a crash
S gateway --base http://127.0.0.1:9/v1 --fast a --main b --deep c >/dev/null
if TF_KEY=k S ping >/dev/null 2>&1; then echo "FAIL: ping should rc=1"; exit 1; fi; ok
has "$(TF_KEY=k S ping 2>&1 || true)" "fast=a -> 0" "ping reports unreachable"
S claude >/dev/null
has "$(S ping)" "nothing to ping" "ping on claude profile"

# mission
M(){ python3 -I "$D/plugins/tierflow/bin/tf-mission" "$@"; }
M new "goal" --path A >/dev/null; M step S1 pass --agent tierflow:builder >/dev/null
M backlog "later" --owner me --prio P2 --next "x" >/dev/null
has "$(M show)" "B1 | Owner: me | P2" "backlog row"
M status DONE >/dev/null
if M show >/dev/null 2>&1; then echo "FAIL: show after DONE should exit 2"; exit 1; fi; ok
# a BLOCKED mission can be opened again; a DONE one stays closed
sleep 1; M new "stuck" >/dev/null; M status BLOCKED >/dev/null
out="$(M status IN_PROGRESS 2>&1 || true)"; eq "$out" "ok" "blocked mission reopens"
has "$(M show)" "Mission: stuck" "reopened mission is the active one"
M status DONE >/dev/null
if M status IN_PROGRESS >/dev/null 2>&1; then echo "FAIL: a DONE mission must not reopen"; exit 1; fi; ok
# with another session's mission running, a session reopens its own blocked one
sleep 1; CLAUDE_CODE_SESSION_ID=s7 M new "mine" >/dev/null; CLAUDE_CODE_SESSION_ID=s7 M status BLOCKED >/dev/null
sleep 1; CLAUDE_CODE_SESSION_ID=s8 M new "theirs" >/dev/null
CLAUDE_CODE_SESSION_ID=s7 M status IN_PROGRESS >/dev/null
has "$(CLAUDE_CODE_SESSION_ID=s7 M show)" "Mission: mine" "own blocked mission reopens first"
CLAUDE_CODE_SESSION_ID=s7 M status DONE >/dev/null; CLAUDE_CODE_SESSION_ID=s8 M status DONE >/dev/null

# hooks (block mode). JSON goes in plain variables: old macOS bash breaks braces written inside "$(...)".
echo block > "$TF_STATE/hooks-mode"
hk(){ printf '%s' "$2" | python3 -I "$H" "$1" 2>&1; }
denied(){ local out; out="$(hk "$2" "$3")"; has "$out" '"deny"' "$1"; }
allowed(){ local out; out="$(hk "$2" "$3")"; eq "$out" "" "$1"; }
# 1.21 soft gate: one warning line (additionalContext), never a deny and never an approve
warned(){ local out; out="$(hk "$2" "$3")"; has "$out" '"additionalContext"' "$1"; case "$out" in *permissionDecision*) echo "FAIL: $1: soft gate must not set permissionDecision: $out"; exit 1;; esac; ok; }
pre_(){ printf '{"session_id":"%s","cwd":"/x/proj","tool_name":"%s","tool_input":%s}' "$1" "$2" "$3"; }
edit(){ local j="{\"file_path\":\"$2\"}"; pre_ "$1" Edit "$j"; }
bash_(){ local j="{\"command\":\"$1\"}"; pre_ s1 Bash "$j"; }

generic='{"subagent_type":"general-purpose"}'
combo='{"subagent_type":"tierflow:scout","model":"quick"}'
alias_ok='{"subagent_type":"tierflow:scout","model":"haiku"}'
named='{"name":"deep-research"}'
plugin_wf='{"name":"claude-security:scan"}'
script_wf='{"script":"agent(1,{agentType:\"tierflow:scout\"})"}'
verifier_rm='{"tool_name":"Bash","agent_id":"a1","agent_type":"tierflow:verifier","tool_input":{"command":"rm -rf x"}}'
agent_main='{"session_id":"s1","agent_type":"my-agent","tool_name":"Edit","tool_input":{"file_path":"/x/a.py"}}'
subagent_edit='{"session_id":"s1","agent_id":"a1","agent_type":"tierflow:builder","tool_name":"Edit","tool_input":{"file_path":"/x/a.py"}}'
receipt='{"agent_type":"tierflow:scout","last_assistant_message":"prose only"}'
tmp="${TMPDIR:-/tmp}"; tmp="${tmp%/}"
SET="/home/u/.claude/sett""ings.json"

# no mission: tierflow stays out of the way
allowed "H1 quiet without mission" pre-agent "$(pre_ s1 Agent "$generic")"
allowed "H5 quiet without mission" pre-workflow "$(pre_ s1 Workflow "$named")"
allowed "H6 quiet without mission" pre-tool "$(edit s1 /x/a.py)"

# H4 guards the settings file always, in warn mode too
denied "H4 settings edit" pre-tool "$(edit s1 "$SET")"
denied "H4 settings redirect" pre-tool "$(bash_ "echo x > $SET")"
denied "H4 write to scratchpad, then copy onto settings" pre-tool "$(bash_ "jq . x > /private/tmp/n.json && cp /private/tmp/n.json $SET")"
for c in "cp /tmp/n.json $SET" "/bin/cp -f /tmp/n.json $SET" "true && cp /tmp/n.json $SET" "true\\ncp /tmp/n.json $SET" \
         "sudo cp /tmp/n.json $SET" "install -m 600 /tmp/n.json $SET" "ln -sf /tmp/n.json $SET" "rsync /tmp/n.json $SET" \
         "truncate -s 0 $SET" "dd if=/tmp/n.json of=$SET"; do
  denied "H4 copy tool: $c" pre-tool "$(bash_ "$c")"
done
allowed "H4 reading settings stays allowed" pre-tool "$(bash_ "cat $SET")"
allowed "H4 the word install as an argument" pre-tool "$(bash_ "grep install $SET")"
allowed "H4 copy of other files" pre-tool "$(bash_ "cp a.py b.py")"
echo warn > "$TF_STATE/hooks-mode"
denied "H4 settings edit in warn mode" pre-tool "$(edit s1 "$SET")"
echo block > "$TF_STATE/hooks-mode"
warned "H3 verifier write" pre-tool "$verifier_rm"

M new "mission" --path B >/dev/null
# the session that owns the mission
warned "H1 generic" pre-agent "$(pre_ s1 Agent "$generic")"
warned "H1 combo model" pre-agent "$(pre_ s1 Agent "$combo")"
allowed "H1 alias ok" pre-agent "$(pre_ s1 Agent "$alias_ok")"
warned "H5 named" pre-workflow "$(pre_ s1 Workflow "$named")"
allowed "H5 plugin workflow ok" pre-workflow "$(pre_ s1 Workflow "$plugin_wf")"
allowed "H5 script ok" pre-workflow "$(pre_ s1 Workflow "$script_wf")"
warned "H6 main edit" pre-tool "$(edit s1 /x/a.py)"
j="$(edit s1 /x/a.py)"; out="$(hk pre-tool "$j")"
has "$out" "tf-mission status DONE --project " "H6 says how to unlock"
warned "H6 main bash write" pre-tool "$(bash_ "sed -i s/a/b/ f.py")"
warned "H6 git push" pre-tool "$(bash_ "git push origin x")"
warned "H6 git checkout" pre-tool "$(bash_ "git checkout -- a.py")"
warned "H6 tf command then rm" pre-tool "$(bash_ "tf-mission log x; rm -rf y")"
warned "H6 tf command with escaped quotes" pre-tool "$(bash_ "tf-mission log \\\\'; rm -rf y; \\\\'")"
warned "H6 escape from temp" pre-tool "$(bash_ "echo x > /tmp/../etc/hosts")"
warned "H6 main thread of an --agent session" pre-tool "$agent_main"
allowed "H6 read-only bash" pre-tool "$(bash_ "python3 -m unittest")"
allowed "H6 subagent edit" pre-tool "$subagent_edit"
allowed "H6 git add" pre-tool "$(bash_ "git add a.py")"
allowed "H6 git commit" pre-tool "$(bash_ "git commit -m fix")"
allowed "H6 memory note" pre-tool "$(edit s1 "$HOME/.claude/projects/-x/memory/note.md")"
allowed "H6 skill observation" pre-tool "$(edit s1 "$HOME/.claude/skill-observations/observation-log/1.md")"
allowed "H6 scratchpad file" pre-tool "$(edit s1 /private/tmp/claude-501/s/1/scratchpad/e.txt)"
allowed "H6 scratchpad redirect" pre-tool "$(bash_ "ls > /private/tmp/claude-501/e.txt")"
allowed "H6 TMPDIR redirect" pre-tool "$(bash_ "ls > $tmp/e.txt")"
allowed "H6 tf command quoting git push" pre-tool "$(bash_ "tf-mission backlog 'ship' --next 'git push the branch'")"

# every other session, even in the same folder, is left alone
allowed "other session edit" pre-tool "$(edit s2 /x/a.py)"
allowed "other session agent" pre-agent "$(pre_ s2 Agent "$generic")"
allowed "other session workflow" pre-workflow "$(pre_ s2 Workflow "$named")"

# after /clear the session id changes: adopt moves the mission
CLAUDE_CODE_SESSION_ID=s3 M adopt >/dev/null
warned "adopted session locked" pre-tool "$(edit s3 /x/a.py)"
allowed "old session released" pre-tool "$(edit s1 /x/a.py)"
CLAUDE_CODE_SESSION_ID=s3 M status DONE >/dev/null
allowed "H6 off after DONE" pre-tool "$(edit s3 /x/a.py)"

# two sessions in one folder: each closes its own mission; a damaged file does not stop it
p="$(CLAUDE_CODE_SESSION_ID=s4 M new "first")"; sleep 1
CLAUDE_CODE_SESSION_ID=s5 M new "second" >/dev/null
printf 'junk' > "$(dirname "$p")/99999999-999999.json"
CLAUDE_CODE_SESSION_ID=s4 M status DONE >/dev/null
allowed "own mission closed" pre-tool "$(edit s4 /x/a.py)"
warned "other session stays locked" pre-tool "$(edit s5 /x/a.py)"
CLAUDE_CODE_SESSION_ID=s5 M status DONE >/dev/null
allowed "second mission closed too" pre-tool "$(edit s5 /x/a.py)"
allowed "H2 never blocks" subagent-stop "$receipt"

# a second window must not take over or change the first window's mission.
# CLAUDE_PID is the Claude Code process: same pid = same window (after /clear), another live pid = second window.
sleep 120 & live=$!; 
true & dead=$!; wait "$dead"
as(){ local sid="$1" pid="$2"; shift 2; CLAUDE_CODE_SESSION_ID="$sid" CLAUDE_PID="$pid" M "$@"; }
refused(){ local label="$1" rc=0; shift; out="$(as "$@" 2>&1)" || rc=$?; eq "$rc" "2" "$label"; }
p="$(as w1 "$live" new "window one")"
before="$(cat "$p")"
refused "second window cannot adopt" w2 $$ adopt
has "$out" "another running session" "refusal says why"
case "$out" in *adopt*) echo "FAIL: refusal must not show a way around: $out"; exit 1;; *) ok;; esac
refused "second window cannot close it" w2 $$ status DONE
refused "second window cannot block it" w2 $$ status BLOCKED
refused "second window cannot log to it" w2 $$ log "x"
refused "second window cannot set a step" w2 $$ step S1 pass
refused "second window cannot add backlog" w2 $$ backlog "x" --owner me --prio P2 --next "y"
eq "$(cat "$p")" "$before" "first window's mission is untouched"
has "$(as w2 $$ show)" "another running session" "show names the owner"
case "$(as w1 "$live" show)" in *"another running session"*) echo "FAIL: owner sees a foreign-owner note"; exit 1;; *) ok;; esac
as w1 "$live" status BLOCKED >/dev/null
refused "second window cannot reopen it" w2 $$ status IN_PROGRESS
eq "$(as w1 "$live" status IN_PROGRESS)" "ok" "owner reopens it"
sleep 1; as w2 $$ new "window two" >/dev/null
as w2 $$ status DONE >/dev/null
has "$(cat "$p")" '"status": "IN_PROGRESS"' "closing own mission leaves the other open"
as w1 "$live" status DONE >/dev/null
# the owner's window is closed: another session may resume, but must say so with adopt
sleep 1; q="$(as w3 "$dead" new "closed window")"
sleep 1; r="$(as w1 "$live" new "still open")"
has "$(as w2 $$ show)" "closed window" "show offers the one that can be resumed"
refused "ended owner: no write before adopt" w2 $$ status DONE
has "$out" "tf-mission adopt" "ended owner: says how to resume"
eq "$(as w2 $$ adopt)" "ok" "ended owner: adopt works"
has "$(cat "$q")" '"session": "w2"' "adopt takes the ended one, not a newer running one"
has "$(cat "$r")" '"session": "w1"' "running one keeps its owner"
as w2 $$ status DONE >/dev/null; as w1 "$live" status DONE >/dev/null
# after /clear (same window) a session prefers its own earlier mission over a newer ended one
sleep 1; q="$(as w4 $$ new "before clear")"
sleep 1; r="$(as w3 "$dead" new "someone else, ended")"
as w5 $$ adopt >/dev/null
has "$(cat "$q")" '"session": "w5"' "adopt after /clear takes this window's mission"
has "$(cat "$r")" '"session": "w3"' "the ended one is left"
as w5 $$ status DONE >/dev/null; as w5 $$ adopt >/dev/null; as w5 $$ status DONE >/dev/null
# a resumed session has a new process: its next write records it
sleep 1; as w6 "$dead" new "resumed" >/dev/null
as w6 "$live" log "back" >/dev/null
refused "resumed owner is protected again" w2 $$ adopt
as w6 "$live" status DONE >/dev/null
# ... and the SessionStart hook records it before the session runs any tf-mission command
sleep 1; as w9 "$dead" new "just resumed" >/dev/null
j='{"session_id":"w9","source":"resume"}'
out="$(printf '%s' "$j" | CLAUDE_PID="$live" python3 -I "$H" session-start 2>&1)"
eq "$out" "" "session-start hook is silent"
refused "resumed session is protected at once" w2 $$ adopt
as w9 "$live" status DONE >/dev/null
# owner process unknown (older mission, or no CLAUDE_PID): refuse rather than guess
sleep 1; as w7 "" new "no pid" >/dev/null
refused "unknown owner process: no adopt" w2 $$ adopt
# a person in a plain terminal (no session id) can always close or reopen it, and the owner stays
eq "$(as "" "" status DONE)" "ok" "plain terminal can close any mission"
sleep 1; q="$(as w8 "$live" new "terminal reopen")"
as w8 "$live" status BLOCKED >/dev/null
eq "$(as "" "" status IN_PROGRESS)" "ok" "plain terminal can reopen"
has "$(cat "$q")" '"session": "w8"' "reopen in a terminal keeps the owner"
as w8 "$live" status DONE >/dev/null
# adopt from a terminal would leave no owner, so it is refused
sleep 1; q="$(as y1 "$live" new "terminal adopt")"
rc=0; as "" "" adopt >/dev/null 2>&1 || rc=$?
eq "$rc" "6" "adopt needs a Claude session"
has "$(cat "$q")" '"session": "y1"' "owner stays"
as y1 "$live" status DONE >/dev/null
# two sessions that start in the same second get two files
a1="$(as x1 "$live" new "one")"; a2="$(as x2 "$live" new "two")"
if [ "$a1" = "$a2" ]; then echo "FAIL: same-second missions share a file"; exit 1; fi; ok
as x1 "$live" status DONE >/dev/null; as x2 "$live" status DONE >/dev/null
has "$(cat "$D/plugins/tierflow/skills/run/SKILL.md")" 'another running session' "orchestrator is told to leave other sessions' missions"

# a missing hook file must not block tools (open sessions during re-install or uninstall)
python3 -I -c 'import json,sys
for groups in json.load(open(sys.argv[1]))["hooks"].values():
    for g in groups:
        for h in g["hooks"]: print(h["command"])' "$D/plugins/tierflow/hooks/hooks.json" > "$TF_STATE/cmds"
while IFS= read -r c; do
  rc=0; printf '' | CLAUDE_PLUGIN_ROOT=/nonexistent /bin/sh -c "$c" >/dev/null 2>&1 || rc=$?
  case "$c" in
    *tf-switch.py*) eq "$rc" "2" "missing tf-switch.py hook file blocks (fail closed)";;
    *) eq "$rc" "0" "missing hook file is not a block";;
  esac
done < "$TF_STATE/cmds"

# workers: no Opus by default, all read your rules, graph and docs tools present
A="$D/plugins/tierflow/agents"
if grep -l '^model: opus' "$A"/*.md >/dev/null; then echo "FAIL: an agent still defaults to opus"; exit 1; fi; ok
if grep -l '^omitClaudeMd: true' "$A"/*.md >/dev/null; then echo "FAIL: an agent still skips CLAUDE.md"; exit 1; fi; ok
for r in scout leader builder; do has "$(grep '^tools:' "$A/$r.md")" "mcp__codebase-memory-mcp__search_graph" "$r has the code graph"; done
has "$(grep '^tools:' "$A/builder.md")" "mcp__context7__query-docs" "builder has Context7"
# cloud split: a local "GitHub" (bare repo behind a github.com URL), a fake cloud launcher and a fake gh
C(){ python3 -I "$D/plugins/tierflow/bin/tf-cloud" "$@" 2>&1; }
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t GIT_CONFIG_GLOBAL="$TF_STATE/gitconfig"
CL="$TF_STATE/cl"; mkdir -p "$CL"; B="$CL/bare.git"; W="$CL/app"
git config --global url."$B".insteadOf https://github.com/acme/app.git
git config --global init.defaultBranch main
git init -q --bare "$B"; git init -q "$W"
( cd "$W" && mkdir -p src tests && echo a > src/a.py && echo b > src/b.py && echo t > tests/t.py && printf '_plan/\n' > .gitignore \
  && git add -A && git commit -qm init && git remote add origin https://github.com/acme/app.git && git push -qu origin main )
printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s/launch-args"\necho "Created cloud session."\necho "Session ID: session_01FAKE"\necho "View: https://claude.ai/code/session_01FAKE?from=cli"\n' "$CL" > "$CL/fake-claude"
printf '#!/bin/sh\nexit 3\n' > "$CL/bad-claude"
# 1.5.2: like claude --cloud, refuses without a terminal; prints ANSI colour
cat > "$CL/tty-claude" <<TTY
#!/bin/sh
if [ ! -t 0 ] || [ ! -t 1 ]; then echo "Error: --cloud requires an interactive terminal." >&2; exit 1; fi
printf '%s\\n' "\$@" > "$CL/launch-args"
printf '\\033[2J\\033[1;32mCreated\\033[0m cloud session\\r\\n'
printf '\\033[36msession_ABC123\\033[0m https://claude.ai/code/session_ABC123\\r\\n'
sleep 30
TTY
printf '#!/bin/sh\necho $$ > "%s/hang-pid"\necho "starting up"\nexec sleep 60\n' "$CL" > "$CL/hang-claude"
printf '#!/bin/sh\necho "boom: not signed in" >&2\nexit 2\n' > "$CL/err-claude"
cat > "$CL/fake-gh" <<'GH'
#!/bin/sh
# fake gh api: PR lookup reads $CL/pr.json; merge merges the branch into main of the bare repo
case "$*" in
  *"/labels"*) echo "$*" > "$CL/label-args"; echo '[]';;
  *"pulls?state=open"*) echo "$*" > "$CL/open-args"; cat "$CL/open.json" 2>/dev/null || echo '[]';;
  *"pulls/41"*) echo '{"number":41,"state":"open","draft":true,"title":"held one","base":{"ref":"main"},"head":{"ref":"v2/X"},"body":"GATE: M3-Z1"}';;
  *"/merge"*) b="$(cat "$CL/pr-branch")"; rm -rf "$CL/m"; git clone -q "$CL/bare.git" "$CL/m" && cd "$CL/m" \
              && git merge -q --no-ff -m merge "origin/$b" && git push -q origin main && echo '{"merged":true}';;
  "pr ready"*) echo "$*" > "$CL/ready-args";;
  *"pulls?head="*) cat "$CL/pr.json" 2>/dev/null || echo '[]';;
  *search/issues*) echo '{"items":[]}';;
  *) echo '{}';;
esac
GH
chmod +x "$CL/fake-claude" "$CL/bad-claude" "$CL/tty-claude" "$CL/hang-claude" "$CL/err-claude" "$CL/fake-gh"
export CL TF_CLOUD_CMD="$CL/fake-claude" TF_GH="$CL/fake-gh"
inW(){ ( cd "$W" && "$@" ); }

# availability
has "$(inW C check)" "cloud=yes mode=auto" "cloud available with a pushed GitHub branch"
has "$(inW C check)" "repo=acme/app base=main" "check names repo and base"
has "$(cd "$TF_STATE" && C check || true)" "not a git repository" "no repo: no cloud"
( cd "$W" && echo x >> src/a.py && git commit -qam local )
has "$(inW C check || true)" "not pushed: push first" "unpushed commits: no cloud"
inW git push -q
has "$(TF_CLOUD_CMD=/nonexistent/claude inW C check || true)" "not found" "no launcher: no cloud"
has "$(CLAUDE_CODE_USE_BEDROCK=1 inW C check || true)" "claude.ai account" "third-party provider: no cloud"
C mode off >/dev/null
has "$(inW C check || true)" "cloud=no mode=off" "mode off"
rc=0; inW C check >/dev/null || rc=$?; eq "$rc" "1" "check rc 1 when off"
C mode auto >/dev/null

# split rules
MW(){ ( cd "$W" && python3 -I "$D/plugins/tierflow/bin/tf-mission" "$@" ); }
mid="$(basename "$(MW new "build the api")" .json)"
MW step S1 todo --agent tierflow:builder --note "api handler" --files src/a.py --accept "python3 -c 1" --detail "use plan section 2: handler returns 201" >/dev/null
MW step S2 todo --agent tierflow:builder --note "b helper" --files src/b.py >/dev/null
MW step S3 todo --agent tierflow:builder --note "e2e" --files tests/ --needs docker >/dev/null
MW step S4 todo --agent tierflow:builder --note "uses api" --files src/c.py --deps S1 >/dev/null
MW step S5 todo --agent tierflow:sprinter --note "typo" --files README.md >/dev/null
MW step S6 todo --agent tierflow:verifier --note "check" >/dev/null
MW step S7 todo --agent tierflow:builder --note "touches a too" --files src/ >/dev/null
MW step S8 todo --agent tierflow:builder --note "plan file" --files _plan/x.md >/dev/null
mkdir -p "$W/_plan"; echo p > "$W/_plan/x.md"
out="$(inW C split)"
has "$out" "ask=once" "auto mode asks once per mission"
has "$out" "S1 local why=cloud not available" "no mission yes: local"
MW cloud on >/dev/null
out="$(inW C split)"
has "$out" "S1 local why=other steps wait on it" "step others wait on stays local"
has "$out" "S2 cloud why=independent" "independent step goes to cloud"
has "$out" "S3 local why=needs docker" "machine needs stay local"
has "$out" "S4 wait why=deps S1" "unmet deps wait"
has "$out" "S5 local why=small step" "sprinter stays local"
has "$out" "S6 local why=read-only or checking role" "verifier stays local"
has "$out" "S7 wait why=files overlap" "overlapping write set waits"
has "$out" "S8 local why=files not in git" "files git lacks stay local"
has "$(TF_CLOUD_MAX=0 inW C split)" "S2 local why=cloud slots full" "cloud full falls back to local"
MW step S3 todo --where cloud >/dev/null
has "$(inW C split)" "S3 cloud" "where=cloud overrides needs"
MW step S3 todo --where local >/dev/null
has "$(inW C split)" "S3 local why=marked local" "where=local"

# brief and dispatch
b="$(inW C brief S1)"
has "$b" "use plan section 2" "brief carries plan detail"
has "$b" "Edit only these paths: src/a.py" "brief names the write set"
has "$b" "Acceptance, run before you push" "brief carries acceptance"
has "$b" "TF-STEP: $mid/S1" "brief carries the step marker"
has "$b" "branch tf/$mid/S1" "brief names the branch"
has "$b" "Never merge it" "brief forbids merge"
case "$b" in *"Verification policy:"*) echo "FAIL: policy section without file"; exit 1;; *) ok;; esac
mkdir -p "$W/.tierflow"; for i in $(seq 1 15); do echo "policy line $i" >> "$W/.tierflow/fast-verify.md"; done
b2="$(inW C brief S1)"
has "$b2" "Verification policy:" "brief carries the policy heading"
has "$b2" "policy line 12" "brief carries the policy text"
case "$b2" in *"policy line 13"*) echo "FAIL: policy not trimmed"; exit 1;; *) ok;; esac
rm -rf "$W/.tierflow"
eq "$(printf '{"fast_verify": true}' > "$TF_STATE/fv.json"; mkdir -p "$TF_STATE/fvh"; cp "$TF_STATE/fv.json" "$TF_STATE/fvh/coord-rules.json"; TF_COORD_DIR="$TF_STATE/fvh" python3 -I "$D/plugins/tierflow/bin/tf-coord" rules show 2>&1 | grep -c 'fast_verify=on')" "1" "rules show fast_verify=on"
eq "$(TF_COORD_DIR="$TF_STATE/nofv" python3 -I "$D/plugins/tierflow/bin/tf-coord" rules show 2>&1 | grep -c 'fast_verify=off')" "1" "rules show fast_verify=off by default"
rc=0; inW C dispatch S1 >/dev/null 2>&1 || rc=$?; eq "$rc" "3" "dispatch refuses a local step"
has "$(inW C dispatch S2 --dry-run)" "fake-claude <brief>" "dry run shows the launcher"
[ ! -f "$CL/launch-args" ] && ok || { echo "FAIL: dry run launched"; exit 1; }
MW cloud off >/dev/null
rc=0; inW C dispatch S2 >/dev/null 2>&1 || rc=$?; eq "$rc" "3" "no dispatch without the user's yes"
MW cloud on >/dev/null
rc=0; TF_CLOUD_CMD="$CL/bad-claude" inW C dispatch S2 >/dev/null 2>&1 || rc=$?; eq "$rc" "4" "failed launch rc 4"
has "$(MW show)" "S2: todo" "failed launch leaves the step to run locally"
# no TTY here (coordinator): dispatch runs the launcher in a pty, strips ANSI, stops the child once the id shows
rc=0; o="$(TF_CLOUD_CMD="$CL/hang-claude" TF_CLOUD_LAUNCH_TIMEOUT=2 inW C dispatch S2)" || rc=$?
eq "$rc" "4" "no id within the timeout: rc 4"
has "$o" "starting up" "timeout failure shows the last output lines"
has "$o" "Run S2 here" "timeout failure keeps the run-here hint"
kill -0 "$(cat "$CL/hang-pid")" 2>/dev/null && { echo "FAIL: hung launcher left behind"; exit 1; } || ok
rc=0; o="$(TF_CLOUD_CMD="$CL/err-claude" inW C dispatch S2)" || rc=$?
eq "$rc" "4" "launcher exits with an error: rc 4"
has "$o" "boom: not signed in" "error output shown"
has "$(MW show)" "S2: todo" "pty failures leave the step to run locally"
o="$(TF_CLOUD_CMD="$CL/tty-claude" inW C dispatch S2)"
has "$o" "S2 cloud session=session_ABC123 url=https://claude.ai/code/session_ABC123" "dispatch through a pty records the session"
case "$o" in *$'\033'*) echo "FAIL: ANSI escapes leaked"; exit 1;; *) ok;; esac
has "$(MW show)" "session_ABC123" "step holds the session"
has "$(cat "$CL/launch-args")" "TF-STEP: $mid/S2" "launcher got the brief"
has "$(MW show)" "S2: doing" "dispatched step is doing"
export TF_COORD_DIR="$CL/coord"
cd2="$(cd "$W" && python3 -I "$D/plugins/tierflow/bin/tf-coord" digest 2>&1)"
has "$cd2" "CLOUD: 1 run, " "digest has the cloud line"
has "$cd2" "S2 doing -" "cloud line names the step"
[ "$(printf '%s\n' "$cd2" | wc -l | tr -d ' ')" -le 5 ] && ok || { echo "FAIL: digest over 5 lines"; exit 1; }
unset TF_COORD_DIR
has "$(MW show)" "where=cloud" "dispatched step is a cloud step"
has "$(inW C split)" "S7 wait why=files overlap work in flight" "cloud step locks its files"

# the cloud session pushes a branch and opens a PR
( rm -rf "$CL/cs" && git clone -q "$B" "$CL/cs" && cd "$CL/cs" && git switch -qc "tf/$mid/S2" && echo b2 > src/b.py \
  && git commit -qam S2 && git push -q origin "tf/$mid/S2" )
has "$(inW C poll)" "S2 cloud running (no PR yet)" "poll before the PR"
printf '[{"number":7,"html_url":"https://github.com/acme/app/pull/7","state":"open","merged_at":null,"head":{"ref":"tf/%s/S2"},"body":"STEP: S2 | RESULT: done"}]' "$mid" > "$CL/pr.json"
echo "tf/$mid/S2" > "$CL/pr-branch"
has "$(inW C poll)" "result=done" "poll reads the PR receipt"
has "$(MW show)" "S2: done" "PR marks the step done"
rc=0; inW C land S2 >/dev/null 2>&1 || rc=$?; eq "$rc" "3" "no landing before a local verify"
has "$(inW C stage S2)" "staged S2" "stage makes a worktree"
eq "$(cat "$TF_STATE/worktrees/$mid-S2/src/b.py")" "b2" "worktree holds the merged result"
MW step S9 done --agent tierflow:builder --branch x >/dev/null
mkdir -p "$TF_STATE/worktrees/$mid-S9"
rc=0; inW C stage S2 >/dev/null 2>&1 || rc=$?; eq "$rc" "3" "one staged step at a time"
rmdir "$TF_STATE/worktrees/$mid-S9"; MW step S9 pass >/dev/null
MW step S2 done --verify pass --note "verifier PASS" >/dev/null
has "$(inW C land S2)" "landed S2" "land merges and pulls"
has "$(cat "$CL/ready-args")" "pr ready 7 --repo acme/app" "land takes the PR out of draft first"
eq "$(cat "$W/src/b.py")" "b2" "this checkout has the cloud change"
has "$(MW show)" "S2: pass" "landed step passes"
[ ! -d "$TF_STATE/worktrees/$mid-S2" ] && ok || { echo "FAIL: worktree left behind"; exit 1; }
MW step S1 pass >/dev/null
has "$(inW C split)" "S4 cloud" "passed dep unlocks the next step"
# a PR closed without merging fails the step, so the split offers it again
MW step S4 doing --where cloud --branch "tf/$mid/S4" --cloud-session session_01OLD --attempt 1 >/dev/null
printf '[{"number":8,"html_url":"https://github.com/acme/app/pull/8","state":"closed","merged_at":null,"head":{"ref":"tf/%s/S4"},"body":""}]' "$mid" > "$CL/pr.json"
inW C poll >/dev/null
has "$(MW show)" "S4: fail" "closed PR fails the step"
has "$(inW C split)" "S4 cloud" "failed step can start again"
inW C dispatch S4 >/dev/null
has "$(MW show)" "branch=tf/$mid/S4-r2" "a retry gets a new branch"
has "$(cat "$CL/launch-args")" "tf/$mid/S4-r2" "the retry brief names the new branch"
case "$(MW show)" in *"pull/8"*) echo "FAIL: retry kept the closed PR"; exit 1;; *) ok;; esac
MW status DONE >/dev/null

# the orchestrator may run tf-cloud during its mission; tf-mission keeps old steps readable
MW new "hook check" >/dev/null
out="$(printf '{"session_id":"s1","cwd":"%s","tool_name":"Bash","tool_input":{"command":"tf-cloud land S2"}}' "$W" | python3 -I "$H" pre-tool 2>&1)"
eq "$out" "" "H6 allows tf-cloud"
out="$(printf '{"session_id":"s1","cwd":"%s","tool_name":"Bash","tool_input":{"command":"tf-cloud land S2; rm -rf x"}}' "$W" | python3 -I "$H" pre-tool 2>&1)"
has "$out" "mission is active" "H6 still warns on a chained write"
MW status DONE >/dev/null
has "$(cat "$D/plugins/tierflow/skills/run/SKILL.md")" "tf-cloud check" "orchestrator checks for cloud"
has "$(S perms)" "Bash(tf-cloud split:*)" "perms allow read-only tf-cloud"
case "$(S perms)" in *"tf-cloud dispatch"*|*"tf-cloud:*"*) echo "FAIL: perms must not pre-allow dispatch/land"; exit 1;; *) ok;; esac

# 1.3.0: lean cloud briefs and the worker-verified marker
MW new "lean" >/dev/null
MW cloud on >/dev/null
MW step L1 todo --agent tierflow:builder --note "lean step" --files src/a.py --accept "python3 -c 1" >/dev/null
b="$(inW C brief L1)"
has "$b" "never the full suite" "lean brief: targeted tests"
has "$b" "tail -n 40" "lean brief: tailed output"
has "$b" "do not watch the PR" "lean brief: no PR watching"
has "$b" "WORKER-VERIFIED: yes|no" "brief asks for the worker-verified key"
case "$(TF_CLOUD_LEAN=0 inW C brief L1)" in *"tail -n 40"*) echo "FAIL: TF_CLOUD_LEAN=0 keeps lean lines"; exit 1;; *) ok;; esac
has "$(TF_CLOUD_LEAN=0 inW C brief L1)" "WORKER-VERIFIED" "marker stays without lean"
lid="$(cd "$W" && python3 -I "$D/plugins/tierflow/bin/tf-mission" show --json | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["id"])')"
MW step L1 doing --where cloud --branch "tf/$lid/L1" --cloud-session session_01L --attempt 1 >/dev/null
printf '[{"number":9,"html_url":"https://github.com/acme/app/pull/9","state":"open","draft":true,"merged_at":null,"head":{"ref":"tf/%s/L1"},"body":"STEP: L1 | RESULT: done\\nWORKER-VERIFIED: yes"}]' "$lid" > "$CL/pr.json"
has "$(inW C poll)" "worker-verified=yes" "poll reads the worker-verified key"
has "$(MW show)" "wverified=yes" "poll records worker-verified on the step"
printf '[{"number":9,"html_url":"https://github.com/acme/app/pull/9","state":"open","merged_at":null,"head":{"ref":"tf/%s/L1"},"labels":[{"name":"tf:verified"}],"body":"RESULT: done"}]' "$lid" > "$CL/pr.json"
has "$(inW C poll)" "worker-verified=yes" "the tf:verified label counts"
has "$(inW C verified '#12')" "PR #12 worker-verified=yes" "verified marks a PR by number"
has "$(cat "$CL/label-args")" "issues/12/labels" "verified adds the label"
has "$(cat "$CL/label-args")" "labels[]=tf:verified" "verified uses the tf:verified label"
has "$(inW C verified L1 no)" "L1 PR #9 worker-verified=no" "verified marks a step and its PR"
has "$(cat "$CL/label-args")" "DELETE" "no removes the label"
has "$(MW show)" "wverified=no" "step records worker-verified=no"
has "$(MW show)" "L1: done" "verified keeps the step state"
rc=0; out="$(cd "$TF_STATE" && C verified '#3' 2>&1)" || rc=$?; eq "$rc" "1" "verified needs a GitHub repo"

# 1.3.0: tf-bridge (read-only status for a remote orchestrator)
BR(){ python3 -I "$D/plugins/tierflow/bin/tf-bridge" "$@" 2>&1; }
MW step L2 done --agent tierflow:builder --where cloud --pr https://github.com/acme/app/pull/10 --verify pass >/dev/null
MW step L3 todo --agent tierflow:builder --files src/b.py --deps L1 >/dev/null
MW step L4 fail --agent tierflow:builder --note "rc=1" >/dev/null
MW step L5 todo --agent tierflow:builder --files src/d.py >/dev/null
printf '%s' '[{"number":10,"html_url":"https://github.com/acme/app/pull/10","state":"open","draft":true,"title":"L2","base":{"ref":"main"},"head":{"ref":"x"},"labels":[{"name":"tf:verified"}],"body":"RESULT: done"},
 {"number":41,"html_url":"https://github.com/acme/app/pull/41","state":"open","draft":true,"title":"held one","base":{"ref":"main"},"head":{"ref":"v2/X"},"body":"STEP: X | RESULT: done\nGATE: M3-Z1,M3-Z2"},
 {"number":42,"html_url":"https://github.com/acme/app/pull/42","state":"open","draft":false,"title":"free one","base":{"ref":"main"},"head":{"ref":"v2/Y"},"labels":[],"body":"WORKER-VERIFIED: yes"},
 {"number":43,"html_url":"https://github.com/acme/app/pull/43","state":"open","draft":true,"title":"held by label","base":{"ref":"main"},"head":{"ref":"v2/Z"},"labels":[{"name":"tf:held"}],"body":null}]' > "$CL/open.json"
r="$(inW BR report)"
lines="$(printf '%s\n' "$r" | wc -l | tr -d ' ')"
[ "$lines" -le 10 ] && ok || { echo "FAIL: report has $lines lines"; exit 1; }
has "$r" "done 2 fail 1" "report counts states"
has "$r" "PR open 4: draft 3, wver 2, held 2" "report counts PRs"
has "$r" "HELD: #41 M3-Z1,M3-Z2, #43 held" "report names held PRs and gates"
has "$r" "READY: L2(#10), #42" "report names merge-ready items"
has "$r" "BLOCK: L4 fail" "report names blocked steps"
has "$r" "DECIDE: merge READY?" "report asks for merge decisions"
has "$r" "FREE: L4 local, L5 cloud" "report names what is free to start"
case "$r" in *"L3 "*"FREE"*|*"FREE"*"L3"*) echo "FAIL: a step with unmet deps shows as free"; exit 1;; *) ok;; esac
while IFS= read -r l; do [ "${#l}" -le 120 ] || { echo "FAIL: report line too long: $l"; exit 1; }; done <<< "$r"; ok
st="$(inW BR status)"
has "$st" "L2 done cloud pr=#10 verify=pass wver=yes gate=-" "status line per task"
has "$st" "L3 todo local pr=- verify=- wver=- gate=L1" "status shows the gate dependency"
has "$st" "L1 done cloud pr=#9 verify=- wver=no" "status shows worker-verified"
has "$st" "#41 draft v2/X->main wver=no gate=M3-Z1,M3-Z2 result=done" "status lists open PRs"
[ -f "$TF_STATE/bridge/app.txt" ] && ok || { echo "FAIL: status file not saved"; exit 1; }
eq "$(cd "$W" && TF_GH=/nonexistent python3 -I "$D/plugins/tierflow/bin/tf-bridge" status --cached)" "$st" "cached status needs no gh"
has "$(inW BR prs --base main)" "#42 open v2/Y->main wver=yes" "prs lists open PRs"
has "$(cat "$CL/open-args")" "base=main" "prs filters by base"
has "$(inW BR pr 41)" "gate=M3-Z1" "pr shows one PR"
has "$(TF_GH=/nonexistent inW BR report)" "PR gh failed" "report says when gh fails"
rc=0; inW BR prs --repo 'bad repo' >/dev/null 2>&1 || rc=$?; eq "$rc" "6" "bad --repo rejected"
rc=0; inW BR prs --base 'x;rm' >/dev/null 2>&1 || rc=$?; eq "$rc" "6" "bad --base rejected"
has "$(inW BR log -n 1)" "merge" "log shows recent commits"
has "$(cd "$TF_STATE" && BR report)" "M none active" "report without a mission"
snap(){ ( cd "$W" && git status --porcelain; cat "$TF_STATE"/missions/app/*.json ); }
before="$(snap)"
inW BR report >/dev/null; inW BR status >/dev/null
after="$(snap)"
eq "$after" "$before" "the bridge changes no mission and no file in the repo"
out="$(printf '{"session_id":"s1","cwd":"%s","tool_name":"Bash","tool_input":{"command":"tf-bridge report"}}' "$W" | python3 -I "$H" pre-tool 2>&1)"
eq "$out" "" "H6 allows tf-bridge"
has "$(S perms)" "Bash(tf-bridge:*)" "perms allow the read-only bridge"
case "$(S perms)" in *"tf-cloud verified"*) echo "FAIL: perms must not pre-allow labels"; exit 1;; *) ok;; esac
BS="$(cat "$D/plugins/tierflow/skills/bridge/SKILL.md")"
has "$BS" "10 lines max" "bridge skill caps replies"
has "$BS" "Never implement" "bridge skill never implements"
has "$BS" "Never open a transcript" "bridge skill reads no transcripts"
has "$BS" "deploy" "bridge skill never deploys"
MW status DONE >/dev/null
unset GIT_CONFIG_GLOBAL TF_CLOUD_CMD TF_GH

# 1.3.0: model tiers (off by default: no model= and no Opus)
case "$(R 'fix login bug')" in *model=*) echo "FAIL: model printed with tiers off"; exit 1;; *) ok;; esac
T(){ TF_TIERS=duet R "$@"; }
has "$(T 'draft a plan to migrate auth')" "model=opus kind=plan" "duet: plan on opus"
has "$(T 'write the spec for the cache API')" "model=opus kind=plan" "duet: spec on opus"
has "$(T 'security review of auth')" "model=opus kind=review" "duet: review on opus"
has "$(T 'fix login bug')" "model=sonnet kind=impl" "duet: implementation on sonnet"
has "$(T 'rename FOO to BAR')" "model=haiku kind=mech" "duet: mechanical on haiku"
has "$(T 'run the tests in tests/api')" "model=haiku kind=mech" "duet: test run on haiku"
has "$(T 'fix the lint errors')" "model=haiku kind=mech" "duet: lint fix on haiku"
has "$(T 'summarize foo.py')" "model=haiku kind=mech" "duet: easy lookup on haiku"
has "$(T 'rename FOO to BAR across the whole repo')" "model=sonnet kind=impl" "duet: wide mechanical change on sonnet"
has "$(T --size l 'rename FOO to BAR')" "model=sonnet" "size hint moves mech up"
has "$(T --fails 1 'fix login bug')" "model=opus" "one failed check: one tier up"
has "$(T --fails 1 'rename FOO to BAR')" "model=sonnet" "mech goes up one tier, not two"
has "$(T --fails 5 'rename FOO to BAR')" "model=opus" "escalation stops at opus"
has "$(T --role verifier 'run pytest tests/test_api.py')" "role=tierflow:verifier effort=medium model=haiku kind=mech" "verifier test run on haiku"
has "$(T --role verifier 'check S3 acceptance')" "model=sonnet kind=verify" "verifier judgement on sonnet"
has "$(T --role verifier 'review the diff of S3')" "model=opus kind=review" "verifier review on opus"
has "$(T --mission 'migrate auth design across repos')" "model=opus" "mission leader on opus"
has "$(T 'check the screenshot')" "role=session" "vision stays in session"
case "$(T 'check the screenshot')" in *model=*) echo "FAIL: session work got a model"; exit 1;; *) ok;; esac
has "$(TF_TIERS=duet R --check)" "model-tiers=on plan=opus" "check shows the tier map"
rc=0; R --size x 'a' >/dev/null 2>&1 || rc=$?; eq "$rc" "6" "bad --size rejected"
rc=0; R --role boss 'a' >/dev/null 2>&1 || rc=$?; eq "$rc" "6" "unknown --role rejected"
has "$(S model-tiers duet)" "plan=opus" "setup turns duet on"
has "$(R 'fix login bug')" "model=sonnet" "saved duet mode used without env"
has "$(TF_TIERS=off R 'fix login bug')" "role=tierflow:builder" "TF_TIERS=off still routes"
case "$(TF_TIERS=off R 'fix login bug')" in *model=*) echo "FAIL: TF_TIERS=off keeps models"; exit 1;; *) ok;; esac
has "$(S model-tiers custom --review sonnet --mech sonnet)" "review=sonnet" "custom map"
has "$(R 'security review of auth')" "model=sonnet kind=review" "custom review model used"
has "$(R 'rename FOO to BAR')" "model=sonnet kind=mech" "custom mech model used"
printf '{"mode":"custom","map":{"plan":"gpt-9","impl":"opus"}}' > "$TF_STATE/models.json"
has "$(R 'draft a plan to migrate auth')" "model=opus kind=plan" "unknown model names are ignored"
has "$(R 'fix login bug')" "model=opus kind=impl" "valid custom value kept"
rc=0; S model-tiers custom --plan gpt >/dev/null 2>&1 || rc=$?; eq "$rc" "2" "setup rejects a non-Claude alias"
has "$(S model-tiers off)" "model-tiers=off" "setup turns tiers off"
case "$(R 'draft a plan to migrate auth')" in *model=*) echo "FAIL: off keeps models"; exit 1;; *) ok;; esac
has "$(cat "$D/plugins/tierflow/skills/run/SKILL.md")" "pass that \`model\`" "orchestrator passes the printed model"
# 1.4.0: coordinator mode (tf-coord): rules, compressed leads, ping cap, dedup, answers, digest, tail
export TF_COORD_DIR="$TF_STATE/coord"
K(){ python3 -I "$D/plugins/tierflow/bin/tf-coord" "$@" 2>&1; }
has "$(K rules init)" "wrote" "rules init writes the rules file"
has "$(K rules)" "self: start,retry,route,merge-order,merge" "default self-decided kinds"
has "$(K rules)" "deploy" "deploy is a lead"
[ -f "$TF_COORD_DIR/.gitignore" ] && ok || { echo "FAIL: .tierflow not git-ignored"; exit 1; }
eq "$(K decide start 'start M4-A3 cloud')" "SELF" "start is routine"
eq "$(K decide merge-order '#240 before #245')" "SELF" "merge order is routine"
rc=0; K decide deploy 'staging' >/dev/null || rc=$?; eq "$rc" "10" "deploy needs the leader (rc 10)"
eq "$(K decide spec 'x' || true)" "LEAD" "spec is a lead"
eq "$(K decide gate-conflict 'x' || true)" "LEAD" "conflicting gates are a lead"
eq "$(K decide teleport 'x' || true)" "LEAD" "unknown kinds are leads"
eq "$(K decide merge 'merge the release branch to production' || true)" "LEAD" "deploy words make a lead"
eq "$(K decide start 'rotate the api secret' || true)" "LEAD" "secret work is a lead"
eq "$(K decide retry 'S3 failed' --attempt 2)" "SELF" "retry within retry_max"
eq "$(K decide retry 'S3 failed' --attempt 3 || true)" "LEAD" "retry past retry_max is a lead"
printf '{"self":["start","deploy","security"],"ping_min":0}' > "$TF_COORD_DIR/coord-rules.json"
eq "$(K decide deploy 'x' || true)" "LEAD" "a rules file cannot make deploy routine"
eq "$(K decide merge 'x' || true)" "LEAD" "kinds left out of self become leads"
rc=0; K decide 'Bad Kind' >/dev/null 2>&1 || rc=$?; eq "$rc" "6" "bad kind rejected"
rm "$TF_COORD_DIR/coord-rules.json"
has "$(K did merge-order '#240 then #245')" "logged" "own decision logged"
has "$(cat "$TF_COORD_DIR/decisions.log")" "merge-order #240 then #245" "decision log line"
l1="$(K lead --kind gate-fail --ctx '#240 acceptance rc=1 after rebase on #239' --opt 'retry on opus' --opt 'hold #240' --opt 'drop #240' --rec 1 --due 23:00 --impact 'M4 blocked' --detail 'long log here token=abc12345')"
eq "$l1" "L1" "lead gets an id"
blk="$(K show L1)"
has "$blk" "L1|gate-fail|due 23:00|M4 blocked" "block header: id, kind, due, impact"
has "$blk" "1) retry on opus* 2) hold #240" "options on one line, recommendation starred"
has "$blk" "ref .tierflow/leads/L1.md" "block gives only a ref to the detail"
case "$blk" in *"long log"*) echo "FAIL: detail leaked into the block"; exit 1;; *) ok;; esac
[ "$(printf '%s\n' "$blk" | wc -l | tr -d ' ')" -le 6 ] && ok || { echo "FAIL: block over 6 lines"; exit 1; }
[ "${#blk}" -le 1600 ] && ok || { echo "FAIL: block over 400 tokens"; exit 1; }
has "$(cat "$TF_COORD_DIR/leads/L1.md")" "token [redacted]" "detail file redacts secrets"
has "$(cat "$TF_COORD_DIR/leads/L1.md")" "retry on opus (recommended)" "detail file keeps the options"
eq "$(K lead --kind gate-fail --ctx '#240 acceptance  rc=1 after rebase on #239' --opt x)" "dup L1" "repeated lead deduplicated"
long="$(python3 -I -c 'print("word " * 400)')"
l2="$(K lead --kind spec --ctx "$long" --opt "$long" --opt b --opt c --opt d --opt e)"
eq "$l2" "L2" "long lead accepted"
b2="$(K show L2)"
[ "${#b2}" -le 1600 ] && ok || { echo "FAIL: long block over cap"; exit 1; }
case "$b2" in *"5) e"*) echo "FAIL: more than 4 options kept"; exit 1;; *) ok;; esac
rc=0; K lead --kind spec --ctx 'x' --opt a --rec 3 >/dev/null 2>&1 || rc=$?; eq "$rc" "6" "rec must be an option"
rc=0; K lead --kind spec --ctx '  ' --opt a >/dev/null 2>&1 || rc=$?; eq "$rc" "6" "empty context rejected"
f="$(K flush)"
has "$f" "LEADS 2 | reply one line each: <id> <pick|ok> [note]" "flush sends one batch"
has "$f" "L1|gate-fail" "batch holds L1"
has "$(cat "$TF_COORD_DIR/outbox.md")" "L2|spec" "batch saved to the outbox for pull"
K lead --kind scope --ctx 'add telemetry to M5?' --opt yes --opt no --rec 2 >/dev/null
rc=0; w="$(K flush)" || rc=$?
has "$w" "WAIT" "ping cap holds the next batch"; eq "$rc" "3" "WAIT exits 3"
has "$(K flush --force)" "L3|scope" "--force sends despite the cap"
K lead --kind security --ctx 'leaked key in #250' --opt 'revoke and rewrite' --urgent >/dev/null
has "$(K flush)" "L4|security" "urgent lead skips the ping cap"
rc=0; K flush >/dev/null || rc=$?; eq "$rc" "3" "nothing due"
has "$(K pull)" "LEADS 4" "pull lists every unanswered lead"
a="$(K answer 'L1 ok; l3 1 not in M5 ; L2 9; L77 1')" || true
has "$a" "OK L1 -> retry on opus" "ok takes the recommendation"
has "$a" "OK L3 -> yes | not in M5" "pick with note, case-insensitive id"
has "$a" "BAD L2: no option 9" "bad pick rejected"
has "$a" "BAD L77" "unknown lead rejected"
has "$(cat "$TF_COORD_DIR/leads/L1.md")" "Leader: 1 (retry on opus)" "answer recorded in the detail file"
has "$(K pull)" "LEADS 2" "answered leads leave the pull list"
eq "$(K lead --kind gate-fail --ctx '#240 acceptance rc=1 after rebase on #239' --opt x)" "dup L1" "answered lead still deduplicated in window"
d="$(cd "$TF_STATE" && TF_GH=/nonexistent K digest)"
[ "$(printf '%s\n' "$d" | wc -l | tr -d ' ')" -le 5 ] && ok || { echo "FAIL: digest over 5 lines"; exit 1; }
has "$d" "LEADS open 2 (unsent 0) | self-decided 1" "digest counts leads and own decisions"
has "$d" "M none active" "digest carries the work state"
tl="$(seq 1 100 | K tail -n 3)"
has "$tl" "100" "tail keeps the end"
has "$tl" "[97 earlier lines cut]" "tail says what it cut"
case "$tl" in *"
50
"*) echo "FAIL: tail kept middle lines"; exit 1;; *) ok;; esac
out="$(printf '{"session_id":"s1","cwd":"%s","tool_name":"Bash","tool_input":{"command":"tf-coord digest"}}' "$W" | python3 -I "$H" pre-tool 2>&1)"
eq "$out" "" "hook allows tf-coord"
has "$(S perms)" "Bash(tf-coord:*)" "perms allow tf-coord"
CS="$(cat "$D/plugins/tierflow/skills/coord/SKILL.md")"
has "$CS" "tf-coord decide" "coord skill checks rules first"
has "$CS" "Never deploy" "coord skill never deploys"
has "$CS" "Never open a transcript" "coord skill reads no transcripts"
has "$CS" ".tierflow/outbox.md" "coord skill documents the pull fallback"
has "$(cat "$D/plugins/tierflow/skills/coord/leader.md")" "<id> <pick|ok> [note]" "leader guide gives the reply format"
has "$(grep '^CMDS=' "$D/install.sh")" "tf-coord" "installer links tf-coord"
unset TF_COORD_DIR

# 1.5.0: session budget policy (tf-budget): reuse, subagent gate, batching, lean start, token log
B(){ python3 -I "$D/plugins/tierflow/bin/tf-budget" "$@" 2>&1; }
has "$(B show)" '"enabled": true' "budget policy is on by default"
has "$(B check session)" "REUSE" "no parallel need reuses a session"
has "$(B check session --parallel --free 1)" "REUSE" "a free session is reused"
rc=0; out="$(B check session --parallel --free 0)" || rc=$?; eq "$rc" "10" "no free session spawns (rc 10)"; has "$out" "SPAWN" "spawn verdict"
has "$(B check subagent --read-heavy --result-lines 20)" "ALLOW model=haiku" "big read, short result: haiku subagent"
rc=0; out="$(B check subagent --result-lines 5)" || rc=$?; eq "$rc" "11" "small step: no subagent (rc 11)"; has "$out" "INLINE" "inline verdict"
rc=0; out="$(B check subagent --read-heavy --result-lines 500)" || rc=$?; eq "$rc" "11" "long result: no subagent"
has "$(B check subagent --read-heavy --result-lines 20 --tier deep)" "model=deep" "a named tier is kept"
bt="$(printf 'api: a\napi: b\napi: c\nui: d\nlone item\n' | B batch --max 2)"
has "$bt" "S1 api: a; b" "batch chains related items"
has "$bt" "S2 api: c" "batch splits at the cap"
has "$bt" "ui: d" "batch keeps groups apart"
has "$bt" "misc: lone item" "batch puts the rest in misc"
FH="$TF_STATE/home"; mkdir -p "$FH/.claude"
args="$(HOME="$FH" B lean --args)"
has "$args" "--strict-mcp-config" "lean drops MCP servers"
has "$args" "--disable-slash-commands" "lean drops skills"
printf '{"enabledPlugins":{"a@x":true,"b@x":true}}' > "$FH/.claude/settings.json"
has "$(HOME="$FH" B lean --keep a@x --args)" '"b@x":false' "lean turns a plugin off"
case "$(HOME="$FH" B lean --keep a@x --args)" in *'"a@x"'*) echo "FAIL: kept plugin switched off"; exit 1;; *) ok;; esac
case "$(HOME="$FH" B lean --keep-mcp --args)" in *strict-mcp*) echo "FAIL: keep-mcp"; exit 1;; *) ok;; esac
has "$(printf '{"usage":{"input_tokens":2,"cache_creation_input_tokens":37139,"cache_read_input_tokens":13763},"total_cost_usd":0.01}' | B record before)" "50904 input tokens" "record sums a start"
printf '{"usage":{"input_tokens":2,"cache_creation_input_tokens":17732,"cache_read_input_tokens":17501}}' | B record after >/dev/null
has "$(B report)" "saved 15669 tokens per start (31%)" "report shows the saving"
rc=0; echo 'nope' | B record x >/dev/null || rc=$?; eq "$rc" "2" "record refuses non-json"
has "$(B off)" "policy=off" "policy can be switched off"
has "$(B check subagent --result-lines 5)" "ALLOW policy=off" "off allows everything"
eq "$(B lean --args)" "" "off gives no lean flags"
B on >/dev/null
has "$(python3 -I "$D/plugins/tierflow/bin/tf-launch" --help)" "tf-launch --lean" "launch documents --lean"
has "$(S perms)" "Bash(tf-budget:*)" "perms allow tf-budget"
out="$(printf '{"session_id":"s1","cwd":"%s","tool_name":"Bash","tool_input":{"command":"tf-budget check session"}}' "$TF_STATE" | python3 -I "$H" pre-tool 2>&1)"
eq "$out" "" "hook allows tf-budget"
has "$(grep '^CMDS=' "$D/install.sh")" "tf-budget" "installer links tf-budget"
for sk in coord bridge run; do has "$(cat "$D/plugins/tierflow/skills/$sk/SKILL.md")" "tf-budget check session" "$sk skill carries the budget policy"; done
has "$(cat "$D/README.md")" "Session budget policy" "README documents the policy"

# 1.6.0: coordinator owns local and cloud: load check, LOCAL line, gates, tick
B(){ python3 -I "$D/plugins/tierflow/bin/tf-budget" "$@" 2>&1; }
has "$(B load --cores 4 --load 2 --avail-mb 9000)" "LAUNCH load=2 cores=4 avail=9000" "load check launches"
rc=0; out="$(B load --cores 4 --load 6 --avail-mb 9000)" || rc=$?; eq "$rc" "10" "load at cores+2 waits"; has "$out" "WAIT load=6 cores=4 avail=9000 reason=load" "wait by load"
has "$(B load --cores 4 --load 5.9 --avail-mb 100)" "LAUNCH" "light work ignores memory"
rc=0; out="$(B load --heavy --cores 4 --load 1 --avail-mb 3499)" || rc=$?; eq "$rc" "10" "heavy waits for memory"; has "$out" "reason=memory" "wait by memory"
has "$(B load --heavy --cores 4 --load 1 --avail-mb 3500)" "LAUNCH" "heavy launches at 3500 MB"
has "$(TF_LOAD=1 TF_CORES=2 TF_AVAIL_MB=4000 B load --heavy)" "LAUNCH load=1 cores=2 avail=4000" "env overrides"
B off >/dev/null; has "$(B load --heavy --cores 1 --load 99 --avail-mb 1)" "LAUNCH" "policy off always launches"; B on >/dev/null
FB="$TF_STATE/fakebin"; mkdir -p "$FB"; printf '#!/bin/sh\necho started > "%s/claude-ran"\n' "$TF_STATE" > "$FB/claude"; chmod +x "$FB/claude"
rc=0; out="$(TF_LOAD=50 TF_CORES=2 PATH="$FB:$PATH" python3 -I "$D/plugins/tierflow/bin/tf-launch" --heavy -p x 2>&1)" || rc=$?
eq "$rc" "10" "tf-launch --heavy waits (rc 10)"; has "$out" "WAIT load=50" "tf-launch prints the WAIT line"
[ ! -e "$TF_STATE/claude-ran" ] && ok || { echo "FAIL: tf-launch --heavy started claude on WAIT"; exit 1; }
TF_LOAD=1 TF_CORES=2 TF_AVAIL_MB=9000 PATH="$FB:$PATH" python3 -I "$D/plugins/tierflow/bin/tf-launch" --heavy -p x >/dev/null 2>&1
[ -e "$TF_STATE/claude-ran" ] && ok || { echo "FAIL: tf-launch --heavy did not start on LAUNCH"; exit 1; }

export GIT_CONFIG_GLOBAL="$TF_STATE/gitconfig" TF_COORD_DIR="$TF_STATE/coord2" TF_PROJECT=tick TF_CLOUD_CMD="$CL/fake-claude" TF_GH="$CL/fake-gh"
K(){ ( cd "$W" && python3 -I "$D/plugins/tierflow/bin/tf-coord" "$@" 2>&1 ); }
export TF_LOAD=1 TF_CORES=4 TF_AVAIL_MB=9000
rm -f "$CL/pr.json" "$CL/open.json"
tm="$(basename "$(MW new "tick mission")" .json)"
MW cloud on >/dev/null
MW step T1 doing --agent tierflow:builder --where cloud --files src/a.py --cloud-session session_01T1 --attempt 1 --started 1000 --note "stuck one" >/dev/null
MW step T2 fail --agent tierflow:builder --where cloud --files src/b.py --cloud-session session_01T2 --attempt 2 --note "failed twice" >/dev/null
MW step T3 todo --agent tierflow:builder --where local --needs heavy --note "build image" >/dev/null
MW step T4 doing --agent tierflow:builder --where local --note "local work" >/dev/null
MW step T5 done --agent tierflow:builder --where local --note "local done" >/dev/null
dg="$(K digest)"
has "$dg" "LOCAL: 1 doing, 1 todo, 1 done, 0 failed | T3 todo; T4 doing; T5 done" "digest LOCAL line"
has "$dg" "CLOUD: 1 run, 1 todo, 0 done | T1 doing -; T2 fail -" "digest CLOUD line next to it"
[ "$(printf '%s\n' "$dg" | wc -l | tr -d ' ')" -le 5 ] && ok || { echo "FAIL: digest over report_lines"; exit 1; }
# gates
eq "$(K gate G1 show)" "G1=unset" "gate unset"
eq "$(K gate G1 pass)" "G1=pass" "gate pass"
K gate G2 fail >/dev/null
eq "$(K gate G2 show)" "G2=fail" "gate fail persists"
has "$(cat "$TF_COORD_DIR/gates.json")" '"G1": "pass"' "gates.json written"
has "$(K rules show)" "gates=G1:pass,G2:fail" "rules show lists gates"
rc=0; K gate 'bad id' pass >/dev/null || rc=$?; eq "$rc" "6" "bad gate id rejected"
# tick without --apply changes nothing
t0="$(K tick)"
has "$t0" "POLL T1 cloud running (no PR yet)" "tick polls the cloud"
has "$t0" "RECLAIM? T1 silent" "silent cloud step found (dry)"
has "$t0" "LEAD L" "step over the retry cap becomes a lead"
has "$t0" "LOCAL-HEAVY: LAUNCH T3" "heavy local step: load allows"
[ "$(printf '%s\n' "$t0" | wc -l | tr -d ' ')" -le 8 ] && ok || { echo "FAIL: tick over 8 lines"; exit 1; }
has "$(MW show)" "T1: doing" "dry tick did not touch T1"
eq "$(grep -c . "$TF_COORD_DIR/decisions.log" 2>/dev/null || echo 0)" "0" "dry tick logged nothing"
nl="$(python3 -I -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["leads"]))' "$TF_COORD_DIR/leads.json")"
eq "$nl" "1" "one lead queued"
K tick >/dev/null
eq "$(python3 -I -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["leads"]))' "$TF_COORD_DIR/leads.json")" "1" "no duplicate lead on the next tick"
# apply (1.7): the silent T1 is taken back to run here; T2 is over the cap, nothing else eligible
t1="$(K tick --apply)"
has "$t1" "RECLAIM T1 -> local" "apply reclaims the silent step"
eq "$(MW show --json | python3 -I -c 'import json,sys;s=json.load(sys.stdin)["steps"]["T1"];print(s["state"],s["where"])')" "fail local" "reclaimed step runs here"
has "$(cat "$TF_COORD_DIR/decisions.log")" "requeue T1 silent cloud worker -> local" "reclaim logged with did"
has "$(K tick)" "LOCAL-RERUN T1" "tick asks for the local rerun"
# free slots: cap 3, no cloud step doing -> 3 free; add eligible steps
MW step T2 done --where cloud --pr https://github.com/acme/app/pull/9 --verify pass >/dev/null
MW step U1 todo --agent tierflow:builder --files src/c1.py --note u1 >/dev/null
MW step U2 todo --agent tierflow:builder --files src/c2.py --note u2 >/dev/null
MW step U3 todo --agent tierflow:builder --files src/c3.py --note u3 >/dev/null
MW step U4 todo --agent tierflow:builder --files src/c4.py --note u4 --kind deploy >/dev/null
( cd "$W" && for f in c1 c2 c3 c4; do echo x > src/$f.py; done && git add -A && git commit -qm c && git push -q origin main )
t2="$(K tick)"
has "$t2" "CLOUD-SLOTS free=3 next=U1,U2,U3" "free slots and next eligible steps"
case "$t2" in *"next="*U4*) echo "FAIL: deploy step offered to cloud"; exit 1;; *) ok;; esac
has "$t2" "deploy" "deploy step goes to a lead"
t3="$(K tick --apply)"
has "$t3" "dispatched=U1,U2,U3" "apply dispatches up to the free count"
eq "$(MW show --json | python3 -I -c 'import json,sys;s=json.load(sys.stdin)["steps"];print(s["U1"]["state"],s["U2"]["state"],s["U3"]["state"],s["U4"]["state"])')" "doing doing doing todo" "only free-count steps started, deploy never"
has "$(cat "$TF_COORD_DIR/leads/L2.md" 2>/dev/null || echo none)" "deploy" "deploy lead has detail file"
# merge train
printf '{"train_gates":["G1","G2"],"train_order":[41,42,43]}' > "$TF_COORD_DIR/coord-rules.json"
has "$(K tick)" "TRAIN: waiting gates G2" "train waits for a failing gate"
K gate G2 pass >/dev/null
printf '[{"number":41,"state":"open","draft":false,"title":"a","base":{"ref":"main"},"head":{"ref":"x"},"body":"","labels":[{"name":"tf:verified"}]},{"number":42,"state":"open","draft":false,"title":"b","base":{"ref":"main"},"head":{"ref":"y"},"body":"","labels":[]},{"number":43,"state":"open","draft":false,"title":"c","base":{"ref":"main"},"head":{"ref":"z"},"body":"WORKER-VERIFIED: yes","labels":[]}]' > "$CL/open.json"
has "$(K tick)" "TRAIN: #41 #43" "train lists worker-verified open PRs in order"
has "$(K rules show)" "train_gates=G1,G2 train_order=41,42,43" "rules show prints train keys"
rm "$TF_COORD_DIR/coord-rules.json" "$CL/open.json"
CS="$(cat "$D/plugins/tierflow/skills/coord/SKILL.md")"
has "$CS" "tf-coord tick --apply" "coord skill runs tick"
has "$CS" "train_gates" "coord skill documents gates and train keys"
has "$(cat "$D/README.md")" "tf-coord tick" "README documents tick"
MW status DONE >/dev/null
unset GIT_CONFIG_GLOBAL TF_COORD_DIR TF_PROJECT TF_LOAD TF_CORES TF_AVAIL_MB TF_CLOUD_CMD TF_GH

. "$D/tests/v17.sh"
. "$D/tests/v18.sh"
. "$D/tests/v19.sh"
. "$D/tests/v110.sh"
# 1.11-1.15 files read a command status with `out="$(cmd)"; eq "$?" N` (no -e); a FAIL line and exit 1 still stop the run
set +e
. "$D/tests/v111.sh"
. "$D/tests/v112.sh"
. "$D/tests/v113.sh"
. "$D/tests/v114.sh"
. "$D/tests/v115.sh"
. "$D/tests/v117-soft.sh"
. "$D/tests/v118-coord.sh"
. "$D/tests/v119-policy-drift.sh"
. "$D/tests/v120-soft-r1.sh"
. "$D/tests/v121-soft-r2.sh"
. "$D/tests/v122-soft-r3.sh"
. "$D/tests/v11x.sh"
set -e

eq "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$D/plugins/tierflow/.claude-plugin/plugin.json")" "1.15.0" "plugin version"
eq "$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["plugins"][0]["version"])' "$D/.claude-plugin/marketplace.json")" "1.15.0" "marketplace version"
has "$(grep '^CMDS=' "$D/install.sh")" "tf-bridge" "installer links tf-bridge"
for _c in tf tierflow tf-stop tf-events tf-watch-guard tf-watch-flake tf-supervisor tf-switch tf-land tf-arbiter tf-arbiter-mcp tf-ladder tf-decisions tf-registry tf-shadow tf-lease tf-undo tf-voice tf-walk tf-units tf-fleet tf-collect tf-page tf-health tf-envelope tf-wallet tf-fable tf-accept tf-inventory tf-classify tf-takeover tf-improve tf-iface; do has "$(sed -n '/^CMDS=(/,/)$/p' "$D/install.sh")" " $_c" "installer links $_c"; done
echo "all $n checks passed"
