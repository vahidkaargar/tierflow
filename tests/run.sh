#!/usr/bin/env bash
# tierflow tests. No network, no claude CLI. Everything runs in a temp folder.
# Run: /bin/bash tests/run.sh
set -euo pipefail
D="$(cd "$(dirname "$0")/.." && pwd)"; export TF_STATE="$(mktemp -d)"; H="$D/plugins/tierflow/hooks/tf-hook.py"; n=0
export CLAUDE_CODE_SESSION_ID=s1 CLAUDE_PID=$$ PYTHONDONTWRITEBYTECODE=1
ok(){ n=$((n+1)); }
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
denied "H3 verifier write" pre-tool "$verifier_rm"

M new "mission" --path B >/dev/null
# the session that owns the mission
denied "H1 generic" pre-agent "$(pre_ s1 Agent "$generic")"
denied "H1 combo model" pre-agent "$(pre_ s1 Agent "$combo")"
allowed "H1 alias ok" pre-agent "$(pre_ s1 Agent "$alias_ok")"
denied "H5 named" pre-workflow "$(pre_ s1 Workflow "$named")"
allowed "H5 plugin workflow ok" pre-workflow "$(pre_ s1 Workflow "$plugin_wf")"
allowed "H5 script ok" pre-workflow "$(pre_ s1 Workflow "$script_wf")"
denied "H6 main edit" pre-tool "$(edit s1 /x/a.py)"
j="$(edit s1 /x/a.py)"; out="$(hk pre-tool "$j")"
has "$out" "tf-mission status DONE --project " "H6 says how to unlock"
denied "H6 main bash write" pre-tool "$(bash_ "sed -i s/a/b/ f.py")"
denied "H6 git push" pre-tool "$(bash_ "git push origin x")"
denied "H6 git checkout" pre-tool "$(bash_ "git checkout -- a.py")"
denied "H6 tf command then rm" pre-tool "$(bash_ "tf-mission log x; rm -rf y")"
denied "H6 tf command with escaped quotes" pre-tool "$(bash_ "tf-mission log \\\\'; rm -rf y; \\\\'")"
denied "H6 escape from temp" pre-tool "$(bash_ "echo x > /tmp/../etc/hosts")"
denied "H6 main thread of an --agent session" pre-tool "$agent_main"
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
denied "adopted session locked" pre-tool "$(edit s3 /x/a.py)"
allowed "old session released" pre-tool "$(edit s1 /x/a.py)"
CLAUDE_CODE_SESSION_ID=s3 M status DONE >/dev/null
allowed "H6 off after DONE" pre-tool "$(edit s3 /x/a.py)"

# two sessions in one folder: each closes its own mission; a damaged file does not stop it
p="$(CLAUDE_CODE_SESSION_ID=s4 M new "first")"; sleep 1
CLAUDE_CODE_SESSION_ID=s5 M new "second" >/dev/null
printf 'junk' > "$(dirname "$p")/99999999-999999.json"
CLAUDE_CODE_SESSION_ID=s4 M status DONE >/dev/null
allowed "own mission closed" pre-tool "$(edit s4 /x/a.py)"
denied "other session stays locked" pre-tool "$(edit s5 /x/a.py)"
CLAUDE_CODE_SESSION_ID=s5 M status DONE >/dev/null
allowed "second mission closed too" pre-tool "$(edit s5 /x/a.py)"
allowed "H2 never blocks" subagent-stop "$receipt"

# a second window must not take over or change the first window's mission.
# CLAUDE_PID is the Claude Code process: same pid = same window (after /clear), another live pid = second window.
sleep 120 & live=$!; trap 'kill "$live" 2>/dev/null || true' EXIT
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
  eq "$rc" "0" "missing hook file is not a block"
done < "$TF_STATE/cmds"

# workers: no Opus by default, all read your rules, graph and docs tools present
A="$D/plugins/tierflow/agents"
if grep -l '^model: opus' "$A"/*.md >/dev/null; then echo "FAIL: an agent still defaults to opus"; exit 1; fi; ok
if grep -l '^omitClaudeMd: true' "$A"/*.md >/dev/null; then echo "FAIL: an agent still skips CLAUDE.md"; exit 1; fi; ok
for r in scout leader builder; do has "$(grep '^tools:' "$A/$r.md")" "mcp__codebase-memory-mcp__search_graph" "$r has the code graph"; done
has "$(grep '^tools:' "$A/builder.md")" "mcp__context7__query-docs" "builder has Context7"
echo "all $n checks passed"
