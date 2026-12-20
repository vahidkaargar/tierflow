# TierFlow 1.9 T4 checks: tf-doctor index / arch, _plan link in tf-cloud worktrees, scout no-index fallback.
# Runs standalone (bash tests/v19-index.sh) or sourced by tests/v19.sh. No network; fake HOME, fake tool stubs.
if ! declare -F ok >/dev/null; then
  set -euo pipefail; n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  XSTANDALONE=1
fi
declare -F no >/dev/null || no(){ case "$1" in *"$2"*) echo "FAIL: $3: [$1] has [$2]"; exit 1;; *) ok;; esac; }
D="${D:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
XDOC="$D/plugins/tierflow/bin/tf-doctor"; XCLOUD="$D/plugins/tierflow/bin/tf-cloud"
XP="$(cd "$(mktemp -d)" && pwd -P)"; [ -z "${XSTANDALONE:-}" ] || trap 'rm -rf "$XP"' EXIT
XH="$XP/home"; XS="$XP/state"; XR="$XP/repo"; XPY="$(command -v python3)"
mkdir -p "$XH" "$XS" "$XR" "$XP/bin"
for t in codebase-memory-mcp graphify; do printf '#!/bin/sh\nexit 0\n' > "$XP/bin/$t"; chmod +x "$XP/bin/$t"; done
XG(){ git -C "$XR" -c user.name=t -c user.email=t@example.invalid "$@"; }
XD(){ (cd "$XR" && HOME="$XH" TF_STATE="$XS" PATH="$XP/bin:/usr/bin:/bin" "$XPY" -I "$XDOC" "$@" 2>&1); }

XG init -q .
echo 'print(1)' > "$XR/a.py"; echo 'print(2)' > "$XR/b.py"; echo 'let x = 1' > "$XR/c.ts"
XG add a.py b.py c.ts; XG commit -q -m one
HEAD1="$(XG rev-parse HEAD)"

# nothing registered, nothing indexed: both problems, with fixes, rc 4
rc=0; O="$(XD index)" || rc=$?; eq "$rc" "4" "index rc with nothing set up"
has "$O" "codebase-memory-mcp not registered as an MCP server" "cbm unregistered line"
has "$O" "claude mcp add graphify" "graphify register fix"
has "$O" "graphify has no index for $XR: run graphify update $XR" "graphify no-index fix"
has "$O" "codebase-memory-mcp cli index_repository --repo-path $XR" "cbm index fix"

# not installed: stub dir off PATH
rc=0; O="$(cd "$XR" && HOME="$XH" TF_STATE="$XS" PATH="/usr/bin:/bin" "$XPY" -I "$XDOC" index)" || rc=$?
has "$O" "graphify not installed: pipx install graphifyy" "not installed line"

# registration found in each place: ~/.claude.json project block, repo .mcp.json, plugin .mcp.json and plugin.json
printf '{"projects":{"%s":{"mcpServers":{"codebase-memory-mcp":{"command":"x"}}}}}' "$XR" > "$XH/.claude.json"
O="$(XD index || true)"; no "$O" "codebase-memory-mcp not registered" "registered via projects[repo]"; has "$O" "graphify not registered" "graphify still unregistered"
printf '{"mcpServers":{"graphify":{"command":"x"}}}' > "$XR/.mcp.json"
O="$(XD index || true)"; no "$O" "graphify not registered" "registered via repo .mcp.json"
rm "$XR/.mcp.json"
mkdir -p "$XH/.claude/plugins" "$XP/pl1" "$XP/pl2/.claude-plugin"
printf '{"graphify":{"command":"x"}}' > "$XP/pl1/.mcp.json"
printf '{"plugins":{"a@m":[{"installPath":"%s"}]}}' "$XP/pl1" > "$XH/.claude/plugins/installed_plugins.json"
O="$(XD index || true)"; no "$O" "graphify not registered" "registered via plugin .mcp.json (flat)"
rm "$XP/pl1/.mcp.json"; printf '{"name":"b","mcpServers":{"graphify":{"command":"x"}}}' > "$XP/pl2/.claude-plugin/plugin.json"
printf '{"a@m":[{"installPath":"%s"}]}' "$XP/pl2" > "$XH/.claude/plugins/installed_plugins.json"
O="$(XD index || true)"; no "$O" "graphify not registered" "registered via plugin.json mcpServers (flat installed file)"

# fake cbm DB (index only .ts) and fake graphify-out (only .ts)
XPROJ="$(printf '%s' "$XR" | sed 's#^/##; s#/#-#g')"
mkdir -p "$XH/.cache/codebase-memory-mcp"
mkdb(){ "$XPY" -I - "$XH/.cache/codebase-memory-mcp/$XPROJ.db" "$XPROJ" "$XR" "$1" "$2" <<'PYX'
import sqlite3, sys
db, name, root, sha, files = sys.argv[1:6]
try:
    import os; os.unlink(db)
except OSError:
    pass
c = sqlite3.connect(db)
c.execute("CREATE TABLE projects (name TEXT PRIMARY KEY, indexed_at TEXT NOT NULL, root_path TEXT NOT NULL)")
c.execute("CREATE TABLE file_hashes (project TEXT, rel_path TEXT, sha256 TEXT, mtime_ns INTEGER, size INTEGER)")
c.execute("CREATE TABLE index_checkout (project TEXT PRIMARY KEY, indexed_checkout_sha TEXT NOT NULL)")
c.execute("INSERT INTO projects VALUES (?,?,?)", (name, "2026-12-01T00:00:00Z", root))
if sha:
    c.execute("INSERT INTO index_checkout VALUES (?,?)", (name, sha))
for f in files.split(","):
    c.execute("INSERT INTO file_hashes VALUES (?,?,?,?,?)", (name, f, "x", 0, 0))
c.commit(); c.close()
PYX
}
mkgraph(){ mkdir -p "$XR/graphify-out"
  printf '{"nodes":[],"links":[],"built_at_commit":"%s"}' "$1" > "$XR/graphify-out/graph.json"
  "$XPY" -I -c 'import json,sys; print(json.dumps({f:{"mtime":1} for f in sys.argv[1].split(",")}))' "$2" > "$XR/graphify-out/manifest.json"; }
mkdb "$HEAD1" "c.ts,d.ts"; mkgraph "$HEAD1" "c.ts"
rc=0; O="$(XD index)" || rc=$?; eq "$rc" "4" "missing language is a problem"
has "$O" "codebase-memory-mcp index misses languages in this repo: python" "cbm missing python"
has "$O" "graphify index misses languages in this repo: python" "graphify missing python"
no "$O" "stale" "fresh index is not stale"
no "$O" "typescript (" "typescript is covered"

# full coverage: rc 0
mkdb "$HEAD1" "c.ts,d.ts,a.py"; mkgraph "$HEAD1" "c.ts,a.py"
rc=0; O="$(XD index)" || rc=$?; eq "$rc" "0" "covered index rc"; has "$O" "index ok" "ok line"
J="$(XD index --json)"
eq "$("$XPY" -I -c 'import json,sys; d=json.loads(sys.argv[1]); i=d["tools"]["codebase-memory-mcp"]["index"]; print(i["languages"], i["stale"], i["missing_langs"], i["commit"]==d["head"])' "$J")" "['typescript', 'python'] False [] True" "json coverage fields"
has "$J" '"indexed_at": "2026-12-01T00:00:00Z"' "json indexed_at"
has "$J" "\"path\": \"$XR\"" "json cbm path"

# stale: a new commit moves HEAD
echo 'print(3)' > "$XR/e.py"; XG add e.py; XG commit -q -m two
HEAD2="$(XG rev-parse HEAD)"
rc=0; O="$(XD index)" || rc=$?; eq "$rc" "4" "stale rc"
has "$O" "codebase-memory-mcp index stale (${HEAD1:0:7} vs ${HEAD2:0:7}): run codebase-memory-mcp cli index_repository" "cbm stale line"
has "$O" "graphify index stale (${HEAD1:0:7} vs ${HEAD2:0:7}): run graphify update" "graphify stale line"
# stale without a recorded commit: falls back to indexed_at older than HEAD
mkdb "" "c.ts,a.py"; O="$(XD index || true)"; has "$O" "codebase-memory-mcp index stale (unknown vs ${HEAD2:0:7})" "stale by time when commit unknown"

# --save: atomic file under index-status, no temp left
mkdb "$HEAD2" "c.ts,a.py"; mkgraph "$HEAD2" "c.ts,a.py"
XD index --save >/dev/null || true
XF="$(ls "$XS/index-status")"; case "$XF" in *.json) ok;; *) echo "FAIL: saved file [$XF]"; exit 1;; esac
"$XPY" -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$XS/index-status/$XF" && ok || { echo "FAIL: saved index not JSON"; exit 1; }
# read-only: the DB is not modified, no -wal/-journal files appear
no "$(ls "$XH/.cache/codebase-memory-mcp")" "-wal" "no wal file from reading"
# usage and probe field
rc=0; O="$(XD index --repo "$XP/nope")" || rc=$?; eq "$rc" "6" "usage rc for a missing repo"
has "$(XD probe --json)" '"index": {"codebase-memory-mcp": "ok", "graphify": "ok"}' "probe carries the index summary"
# speed
s0=$("$XPY" -c 'import time;print(time.time())'); XD index >/dev/null || true; s1=$("$XPY" -c 'import time;print(time.time())')
"$XPY" -c 'import sys; sys.exit(0 if float(sys.argv[2])-float(sys.argv[1])<2.0 else 1)' "$s0" "$s1" && ok || { echo "FAIL: index took 2s or more"; exit 1; }

# arch: bounded, has the sections, stdout without --write
mkdir -p "$XR/bin" "$XR/tests"
printf '#!/bin/sh\n' > "$XR/bin/mytool"; printf 'test:\n\techo hi\nbuild:\n\techo b\n' > "$XR/Makefile"
printf '{"name":"x","bin":{"xb":"bin/xb"},"scripts":{"test":"node t.js","lint":"x"}}' > "$XR/package.json"
printf '[project.scripts]\ncli = "m:main"\n' > "$XR/pyproject.toml"; echo 'x' > "$XR/tests/test_a.py"
for i in $(seq 1 80); do mkdir -p "$XR/dir$i"; echo "x = $i" > "$XR/dir$i/m.py"; done
XG add . ; XG commit -q -m three
A="$(XD arch)"
[ "$(printf '%s\n' "$A" | wc -l | tr -d ' ')" -le 60 ] && ok || { echo "FAIL: arch over 60 lines"; exit 1; }
for w in "## Top-level layout" "## Entry points" "## Tests" "## Code index" "package.json bin: xb" "pyproject scripts: cli" "Makefile targets: test, build" "bin/: mytool" "make test" "npm test" "pytest" "codebase-memory-mcp:" "more top-level entries"; do has "$A" "$w" "arch has $w"; done
[ ! -e "$XR/.tierflow/ARCHITECTURE.md" ] && ok || { echo "FAIL: arch wrote a file without --write"; exit 1; }
O="$(XD arch --write)"; has "$O" "wrote .tierflow/ARCHITECTURE.md" "arch --write message"
[ -f "$XR/.tierflow/ARCHITECTURE.md" ] && ok || { echo "FAIL: ARCHITECTURE.md missing"; exit 1; }
has "$(cat "$XR/.tierflow/.gitignore")" "!ARCHITECTURE.md" "whitelist has ARCHITECTURE.md"
eq "$(XG check-ignore .tierflow/ARCHITECTURE.md || echo notignored)" "notignored" "ARCHITECTURE.md can be committed"
# an existing old-form whitelist gains the line, once
printf '*\n!.gitignore\n!capabilities.json\n' > "$XR/.tierflow/.gitignore"; XD arch --write >/dev/null; XD arch --write >/dev/null
eq "$(grep -c '^!ARCHITECTURE.md$' "$XR/.tierflow/.gitignore")" "1" "whitelist line added once"
eq "$(ls "$XR/.tierflow" | grep -c tmp || true)" "0" "no temp left"

# G5: _plan link in a worktree (tf-cloud link_plan)
XL(){ (cd "$XR" && "$XPY" -I -c 'import importlib.machinery as m, importlib.util as u, sys
l = m.SourceFileLoader("tfc", sys.argv[1]); s = u.spec_from_loader("tfc", l); mod = u.module_from_spec(s); l.exec_module(mod)
print(mod.link_plan(sys.argv[2]))' "$XCLOUD" "$1"); }
mkdir -p "$XR/_plan"; echo spec > "$XR/_plan/spec.md"; echo '/_plan/' >> "$XR/.git/info/exclude"  # dir-only pattern: does not hide a symlink
XW="$XP/wt1"; XG worktree add -q --detach "$XW" HEAD
eq "$(XL "$XW")" "True" "link_plan links an untracked _plan"
[ -L "$XW/_plan" ] && ok || { echo "FAIL: _plan is not a symlink"; exit 1; }
eq "$(readlink "$XW/_plan")" "$XR/_plan" "symlink target is the absolute main _plan"
eq "$(cat "$XW/_plan/spec.md")" "spec" "worktree reads the spec through the link"
eq "$(git -C "$XW" status --porcelain)" "" "worktree git ignores _plan"
eq "$(git -C "$XW" check-ignore _plan || echo no)" "_plan" "check-ignore sees _plan"
eq "$(ls "$XR/_plan")" "spec.md" "nothing written inside _plan"
eq "$(XL "$XW")" "False" "second call changes nothing"
# a fresh main without an exclude entry: the link adds one
sed -i.bak '/_plan/d' "$XR/.git/info/exclude"; rm -f "$XR/.git/info/exclude.bak"
XW2="$XP/wt2"; XG worktree add -q --detach "$XW2" HEAD; XL "$XW2" >/dev/null
eq "$(git -C "$XW2" status --porcelain)" "" "link adds /_plan to the exclude file"
eq "$(grep -c '^/_plan$' "$XR/.git/info/exclude")" "1" "exclude line added once"
# removing the worktree leaves the plan alone
XG worktree remove --force "$XW"; eq "$(cat "$XR/_plan/spec.md")" "spec" "worktree removal keeps the plan"
XG worktree remove --force "$XW2"
# tracked _plan: no link
XG add -f _plan/spec.md; XG commit -q -m plan
XW3="$XP/wt3"; XG worktree add -q --detach "$XW3" HEAD
eq "$(XL "$XW3")" "False" "tracked _plan is not linked"; [ ! -L "$XW3/_plan" ] && ok || { echo "FAIL: tracked _plan got linked"; exit 1; }
XG worktree remove --force "$XW3"
# no _plan at all
XG rm -q -r --cached _plan; XG commit -q -m noplan; rm -rf "$XR/_plan"
XW4="$XP/wt4"; XG worktree add -q --detach "$XW4" HEAD; eq "$(XL "$XW4")" "False" "no _plan, no link"; XG worktree remove --force "$XW4"
has "$(cat "$XCLOUD")" "link_plan(wt)" "tf-cloud calls link_plan"
eq "$(grep -c '^ *link_plan(wt)$' "$XCLOUD")" "2" "stage and train both link the plan"

# G6: scout and builder fall back to bounded grep across all languages; receipt carries CONFIDENCE
SC="$(cat "$D/plugins/tierflow/agents/scout.md")"
has "$SC" "CONFIDENCE: high|low (reason)" "scout receipt key"
has "$SC" "low (no index)" "scout must say low (no index)"
has "$SC" "bounded Grep" "scout bounded grep fallback"
has "$SC" "Never conclude \"missing\"" "scout never concludes missing from one language"
has "$SC" "Glob first to list every language" "scout lists languages first"
has "$(cat "$D/plugins/tierflow/agents/builder.md")" "grep all languages present" "builder fallback line"
has "$(cat "$D/plugins/tierflow/skills/run/receipts.md")" "CONFIDENCE: high|low (reason)" "receipts scout keys"
has "$(cat "$D/plugins/tierflow/skills/run/roles.md")" "CONFIDENCE: low (no index)" "roles mention"
has "$(sed -n 1,30p "$D/plugins/tierflow/bin/tf-doctor")" "tf-doctor index" "tf-doctor usage lists index"

# ---- G1 at session start: tf-hook.py session-start index line
XHK="$D/plugins/tierflow/hooks/tf-hook.py"; XIS="$XS/index-status"; mkdir -p "$XIS"
: > "$XS/.tf-test-marker"  # the TF_HOOK_INDEX_CMD seam is gated on this marker
XREAL="$(cd "$XR" && pwd -P)"; XSL="$(printf '%s' "${XREAL#/}" | sed 's/[^A-Za-z0-9._-][^A-Za-z0-9._-]*/_/g')"; XF1="$XIS/$XSL.json"
XIN='{"session_id":"sI","cwd":"'"$XR"'/"}'
XH1(){ printf '%s' "${2:-$XIN}" | HOME="$XH" TF_TEST=1 TF_STATE="$XS" PATH="$XP/bin:/usr/bin:/bin" "$XPY" -I "$XHK" session-start 2>/dev/null; }
printf '{"repo":"x","problems":["first problem: run fix-one","second","third"]}' > "$XF1"
O="$(XH1 x)"
has "$O" '"hookEventName": "SessionStart"' "G1 hook event name"
has "$O" "tierflow: code index problem: first problem: run fix-one (+2 more: tf-doctor index)" "G1 fresh file: first problem + count"
eq "$(printf '%s' "$O" | "$XPY" -I -c 'import json,sys; print(len(json.loads(sys.stdin.read())["hookSpecificOutput"]["additionalContext"].splitlines()))')" "1" "G1 one line"
printf '{"repo":"x","problems":["only one: run fix"]}' > "$XF1"
O="$(XH1 x)"; has "$O" "problem: only one: run fix\"" "G1 single problem has no +N"; no "$O" "more:" "G1 single problem no more"
printf '{"repo":"x","problems":[]}' > "$XF1"
eq "$(XH1 x)" "" "G1 ok index is silent"
eq "$(XH1 x '{"session_id":"sI"}')" "" "G1 no cwd is silent"
eq "$(XH1 x '{"session_id":"sI","cwd":"'"$XP"'"}')" "" "G1 not a git repo is silent"
# older than 6 h: the hook runs tf-doctor index --save itself and shows the fresh result
"$XPY" -I -c 'import os,sys,time; t=time.time()-7*3600; os.utime(sys.argv[1],(t,t))' "$XF1"
O="$(XH1 x)"; has "$O" "tierflow: code index problem:" "G1 stale file refreshed by the doctor"
"$XPY" -I -c 'import os,sys,time; sys.exit(0 if time.time()-os.stat(sys.argv[1]).st_mtime < 60 else 1)' "$XF1" && ok || { echo "FAIL: G1 status file not refreshed"; exit 1; }
# slow doctor: gives up after 2 s and stays silent
printf '{"repo":"x","problems":["old problem"]}' > "$XF1"
"$XPY" -I -c 'import os,sys,time; t=time.time()-7*3600; os.utime(sys.argv[1],(t,t))' "$XF1"
XT0="$("$XPY" -I -c 'import time; print(time.time())')"
O="$(printf '%s' "$XIN" | HOME="$XH" TF_TEST=1 TF_HOOK_INDEX_CMD="sleep 6" TF_STATE="$XS" PATH="/usr/bin:/bin" "$XPY" -I "$XHK" session-start 2>/dev/null)"
XT1="$("$XPY" -I -c 'import time; print(time.time())')"
eq "$("$XPY" -I -c 'import sys; print(1 if float(sys.argv[2])-float(sys.argv[1]) < 4 else 0)' "$XT0" "$XT1")" "1" "G1 gives up near 2 s"
eq "$O" "" "G1 timeout: silent, old problem not shown"

if [ -n "${XSTANDALONE:-}" ]; then echo "v19-index: $n checks passed"; else rm -rf "$XP"; fi
