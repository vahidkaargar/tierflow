# TierFlow 1.8 probe checks (P1). Standalone (bash tests/v18-probe.sh) or sourced by tests/v18.sh / tests/run.sh.
# No network, no claude CLI. Fixture HOME and state live in a temp dir.
if ! declare -F ok >/dev/null; then
  set -euo pipefail; n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  STANDALONE=1
fi
declare -F no >/dev/null || no(){ case "$1" in *"$2"*) echo "FAIL: $3: [$1] has [$2]"; exit 1;; *) ok;; esac; }
D="${D:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
DOC="$D/plugins/tierflow/bin/tf-doctor"; HK="$D/plugins/tierflow/hooks/tf-hook.py"
P="$(cd "$(mktemp -d)" && pwd -P)"; [ -z "${STANDALONE:-}" ] || trap 'chmod -R u+rwx "$P" 2>/dev/null; rm -rf "$P"' EXIT
FH="$P/home"; FS="$P/state"; mkdir -p "$FH/.claude/plugins" "$FS" "$P/work"
PR(){ (cd "$P/work" && HOME="$FH" TF_STATE="$FS" python3 -I "$DOC" "$@" 2>&1); }

# fixture ~/.claude.json: two top-level names, one project block; secret-looking values
cat > "$FH/.claude.json" <<JSON
{"mcpServers":{"zeta":{"command":"npx","args":["srv","token=abc123"],"env":{"API_KEY":"abc123"}},
               "alpha":{"type":"http","url":"https://secret.example.invalid/mcp?token=abc123"}},
 "projects":{"$P/work":{"mcpServers":{"projsrv":{"url":"https://proj.example.invalid/x"}}},
             "/some/other/project":{"mcpServers":{"othersrv":{"command":"x"}}}}}
JSON
echo '{"version":2,"plugins":{"beta@mk":[{"v":1}],"alpha@mk":[{"v":1}]}}' > "$FH/.claude/plugins/installed_plugins.json"
J="$(PR probe --json --save)"
for want in '"mcp"' '"plugins"' '"tools"' '"alpha"' '"zeta"' '"projsrv"' '"alpha@mk"' '"beta@mk"'; do has "$J" "$want" "probe --json has $want"; done
no "$J" "othersrv" "other project's MCP names are not listed"
no "$J" "abc123" "json has no secret"; no "$J" "example.invalid" "json has no URL"; no "$J" "$P/work" "json has no project path"
eq "$(python3 -I -c 'import json,sys; d=json.loads(sys.argv[1]); print(d["mcp"], d["plugins"])' "$J")" "['alpha', 'projsrv', 'zeta'] ['alpha@mk', 'beta@mk']" "names sorted"
SAVED="$(cat "$FS/env-probe.json")"
has "$SAVED" '"mcp"' "saved probe has mcp"; no "$SAVED" "abc123" "saved probe has no secret"; no "$SAVED" "example.invalid" "saved probe has no URL"
T="$(PR probe)"
has "$T" "mcp=alpha,projsrv,zeta" "text output lists mcp"; has "$T" "plugins=alpha@mk,beta@mk" "text output lists plugins"; has "$T" "tools=" "text output has tools"
no "$T" "abc123" "text has no secret"; no "$T" "example.invalid" "text has no URL"

# flat plugin file form
echo '{"solo@mk":[{}]}' > "$FH/.claude/plugins/installed_plugins.json"
has "$(PR probe --json)" '"solo@mk"' "flat installed_plugins.json keys"

# missing and broken files: empty lists, rc 0
rm -rf "$FH/.claude" "$FH/.claude.json"
rc=0; J="$(PR probe --json)" || rc=$?; eq "$rc" "0" "missing files rc"; has "$J" '"mcp": []' "missing .claude.json -> empty mcp"; has "$J" '"plugins": []' "missing plugins -> empty"
mkdir -p "$FH/.claude/plugins"; echo '{broken' > "$FH/.claude.json"; echo '[1,2' > "$FH/.claude/plugins/installed_plugins.json"
rc=0; J="$(PR probe --json)" || rc=$?; eq "$rc" "0" "broken files rc"; has "$J" '"mcp": []' "broken -> empty mcp"; has "$J" '"plugins": []' "broken -> empty plugins"
echo '[1]' > "$FH/.claude.json"; echo '"x"' > "$FH/.claude/plugins/installed_plugins.json"
rc=0; J="$(PR probe --json)" || rc=$?; eq "$rc" "0" "wrong-shape files rc"

# tools via PATH lookups only (fake PATH dir with a jev stub); nothing executed
mkdir -p "$P/bin1" "$P/bin2"; printf '#!/bin/sh\ntouch "%s/jev-ran"\n' "$P" > "$P/bin1/jev"; chmod +x "$P/bin1/jev"
PY="$(command -v python3)"
tj(){ (cd "$P/work" && HOME="$FH" TF_STATE="$FS" PATH="$1" "$PY" -I "$DOC" probe --json 2>&1); }
has "$(tj "$P/bin1:/usr/bin:/bin")" '"jev": true' "jev stub -> true"
has "$(tj "$P/bin2:/usr/bin:/bin")" '"jev": false' "no jev -> false"
[ ! -e "$P/jev-ran" ] && ok || { echo "FAIL: probe executed jev"; exit 1; }

# unreadable skill directory: rc unchanged, never opened
mkdir -p "$FH/.claude/skills/hidden"; chmod 000 "$FH/.claude/skills/hidden"
rc=0; J="$(PR probe --json)" || rc=$?; eq "$rc" "0" "unreadable skills dir rc"; no "$J" "hidden" "skill dir name not in probe"
chmod 755 "$FH/.claude/skills/hidden"
SO="$(cd "$P/work" && HOME="$FH" TF_STATE="$FS" python3 -I -c 'import sys,builtins;o=builtins.open;L=[]
def f(p,*a,**k): L.append(str(p)); return o(p,*a,**k)
builtins.open=f
import importlib.machinery as m, importlib.util as u
l=m.SourceFileLoader("x",sys.argv[1]); s=u.spec_from_loader("x",l); mod=u.module_from_spec(s); l.exec_module(mod); mod.probe()
print("\n".join(L))' "$DOC")"
no "$SO" "skills" "probe opens nothing under skills"
has "$SO" ".claude.json" "probe reads .claude.json"

# parity ignores the new keys: identical probes -> rc 0 with the new keys present
mkdir -p "$P/work/.tierflow" "$FS/cloud-probes"
PJ="$(PR probe --json)"
(cd "$P/work" && git init -q . 2>/dev/null || true)
echo "{\"env\": $PJ}" | python3 -I -c 'import json,sys; d=json.load(sys.stdin); e=d["env"]; d["env"]={k:v for k,v in e.items() if isinstance(v,(str,int,float)) and not isinstance(v,bool)}; print(json.dumps(d))' > "$FS/cloud-probes/c.json"
rc=0; O="$(PR parity)" || rc=$?; eq "$rc" "0" "parity on identical probes rc"; no "$O" "drift" "parity reports no drift"
has "$(PR probe --json)" '"tools"' "new keys present during parity"
printf '{"env": {"tierflow": "%s", "python": "%s", "mcp": "other", "plugins": "other", "tools": "other"}}' \
  "$(python3 -c 'import json,sys;print(json.loads(sys.argv[1])["tierflow"])' "$PJ")" "$(python3 -c 'import json,sys;print(json.loads(sys.argv[1])["python"])' "$PJ")" > "$FS/cloud-probes/c.json"
rc=0; O="$(PR parity)" || rc=$?; eq "$rc" "0" "differing new keys are not drift"; no "$O" "mcp" "parity does not mention mcp"

# hook: stale stamp starts the detached command (seam unchanged); default chain runs probe --save first
HS="$P/hstate"; mkdir -p "$HS/tuning"
: > "$HS/.tf-test-marker"  # the TF_TUNE_CMD seam is gated on this marker
t0=$(python3 -c 'import time;print(time.time())')
printf '{"session_id":"sx"}' | TF_STATE="$HS" TF_TUNE_CMD="touch $P/tuned" python3 -I "$HK" session-start >/dev/null
sleep 1; [ -e "$P/tuned" ] && ok || { echo "FAIL: TF_TUNE_CMD not run"; exit 1; }
# stub plugin tree: hooks/tf-hook.py copy + bin stubs that log their name and args
SP="$P/stubplugin"; mkdir -p "$SP/hooks" "$SP/bin"; cp "$HK" "$SP/hooks/tf-hook.py"
for t in tf-doctor tf-metrics tf-tune; do printf '#!/usr/bin/env python3\nimport sys\nopen("%s/chain.log","a").write("%s "+" ".join(sys.argv[1:])+"\\n")\n' "$P" "$t" > "$SP/bin/$t"; done
HS2="$P/hstate2"; mkdir -p "$HS2"
s0=$(python3 -c 'import time;print(time.time())')
printf '{"session_id":"sy"}' | env -u TF_TUNE_CMD TF_STATE="$HS2" python3 -I "$SP/hooks/tf-hook.py" session-start >/dev/null
s1=$(python3 -c 'import time;print(time.time())')
python3 -c 'import sys; sys.exit(0 if float(sys.argv[2])-float(sys.argv[1])<1.0 else 1)' "$s0" "$s1" && ok || { echo "FAIL: hook took 1s or more"; exit 1; }
for i in 1 2 3 4 5 6 7 8 9 10; do [ "$(grep -c . "$P/chain.log" 2>/dev/null || echo 0)" -ge 3 ] && break; sleep 0.5; done
CL="$(cat "$P/chain.log")"
eq "$(printf '%s\n' "$CL" | sed -n 1p)" "tf-doctor probe --save" "chain starts with tf-doctor probe --save"
eq "$(printf '%s\n' "$CL" | sed -n 2p | cut -d' ' -f1)" "tf-metrics" "ingest-watch follows the probe"
# a failing probe link does not stop ingest-watch and tick (joined with ';')
printf '#!/usr/bin/env python3\nimport sys\nopen("%s/chain.log","a").write("tf-doctor "+" ".join(sys.argv[1:])+"\\n")\nsys.exit(3)\n' "$P" > "$SP/bin/tf-doctor"
HS3="$P/hstate3"; mkdir -p "$HS3"; rm -f "$P/chain.log"
printf '{"session_id":"sz"}' | env -u TF_TUNE_CMD TF_STATE="$HS3" python3 -I "$SP/hooks/tf-hook.py" session-start >/dev/null
for i in 1 2 3 4 5 6 7 8 9 10; do [ "$(grep -c . "$P/chain.log" 2>/dev/null || echo 0)" -ge 3 ] && break; sleep 0.5; done
CL3="$(cat "$P/chain.log")"
has "$CL3" "tf-metrics ingest-watch" "ingest-watch runs after a failed probe"; has "$CL3" "tf-tune tick --quiet" "tick runs after a failed probe"
# probe --save is atomic: valid JSON, no temp file left, written by rename
AS="$P/atomic"; mkdir -p "$AS"; (cd "$P/work" && HOME="$FH" TF_STATE="$AS" python3 -I "$DOC" probe --save >/dev/null)
python3 -I -c 'import json,sys;json.load(open(sys.argv[1]))' "$AS/env-probe.json" && ok || { echo "FAIL: saved probe is not JSON"; exit 1; }
eq "$(ls "$AS")" "env-probe.json" "no temp file left after probe --save"
has "$(cat "$DOC")" "os.replace(tmp, dest)" "tf-doctor saves by rename"
# fresh stamp: nothing runs again
rm -f "$P/chain.log"; printf '{"session_id":"sy"}' | env -u TF_TUNE_CMD TF_STATE="$HS2" python3 -I "$SP/hooks/tf-hook.py" session-start >/dev/null
sleep 1; [ ! -e "$P/chain.log" ] && ok || { echo "FAIL: chain ran with a fresh stamp"; exit 1; }

if [ -z "${STANDALONE:-}" ]; then chmod -R u+rwx "$P" 2>/dev/null; rm -rf "$P"; else echo "v18-probe: $n checks passed"; fi
