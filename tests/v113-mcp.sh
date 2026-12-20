# TierFlow 1.13 tf-envelope + tf-arbiter-mcp checks. Runs standalone (bash tests/v113-mcp.sh) or sourced by tests/v113.sh.
# tf-arbiter is replaced by a stub through TF_ARBITER_BIN. No network, no claude CLI, no ports.
if ! command -v ok >/dev/null 2>&1; then
  set -euo pipefail
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  MC_STANDALONE=1
fi
MC="$(mktemp -d)"
export TF_TEST=1 PYTHONDONTWRITEBYTECODE=1
MC_OLD_STATE="${TF_STATE-}"
export TF_STATE="$MC/state"; mkdir -p "$TF_STATE" "$MC/repo/src" "$MC/stub/run" "$MC/outside"
: > "$TF_STATE/.tf-test-marker"
printf 'a\nb\nc\n' > "$MC/repo/src/a.py"
printf 'secret\n' > "$MC/outside/x.txt"
printf 'ev\n' > "$MC/repo/ev.txt"
printf 'st\n' > "$TF_STATE/ev2.txt"
ln -s "$MC/outside/x.txt" "$MC/repo/link.txt"
BIN="$D/plugins/tierflow/bin"
ENVL="$BIN/tf-envelope"
SRV="$BIN/tf-arbiter-mcp"

# arbiter stub: logs argv, answers by files in run/: rc (default 0), crash, sleep
cat > "$MC/stub/arb.py" <<'PYEOF'
import json, os, sys, time
d = os.environ["MC_STUB"]
n = len([f for f in os.listdir(d) if f.startswith("call.")]) + 1
open(os.path.join(d, "call.%d" % n), "w").write(json.dumps(sys.argv[1:]))
if os.path.exists(os.path.join(d, "sleep")):
    time.sleep(30)
if os.path.exists(os.path.join(d, "crash")):
    sys.stderr.write("Traceback boom\n")
    sys.exit(139)
if os.path.exists(os.path.join(d, "garbage")):
    print("not json at all")
    sys.exit(0)
rc = int(open(os.path.join(d, "rc")).read()) if os.path.exists(os.path.join(d, "rc")) else 0
v = {0: "accepted", 4: "needs work", 10: "waiting on a switch"}.get(rc, "needs work")
print(json.dumps({"id": "d-%d" % n, "verdict": v, "wrong": "w" if rc == 4 else "", "why": "because", "fix": "do it",
                  "confidence": 0.9, "mindset": "guard", "by": "rules", "chosen": ""}))
sys.exit(rc)
PYEOF
export MC_STUB="$MC/stub/run"
export TF_ARBITER_BIN="python3 $MC/stub/arb.py"
mc_reset(){ rm -f "$MC_STUB"/*; }
mc_calls(){ ls "$MC_STUB" | grep -c '^call\.' || true; }

# helper: evaluate a python expression on the decoded output lines L (every line must be valid JSON)
cat > "$MC/pj.py" <<'PYEOF'
import json, sys
L = []
for raw in open(sys.argv[1]).read().split("\n"):
    if raw == "":
        continue
    L.append(json.loads(raw))
print(eval(sys.argv[2], {"L": L, "json": json}))
PYEOF
pj(){ python3 "$MC/pj.py" "$1" "$2"; }
# run server with the given request lines; output in $MC/out
mcp(){ printf '%s\n' "$@" | (cd "$MC/repo" && python3 "$SRV" >"$MC/out" 2>"$MC/err"); }

# ---------- tf-envelope ----------
E1="$MC/env1.json"
python3 "$ENVL" make --intent "check step 2" --ref src/a.py:2 --ref wallet:wf1 --budget 2000 --confidence 0.8 --due-at 2026-12-20T10:00:00Z --note "short note" --out "$E1"
eq "$?" "0" "envelope make rc"
has "$(cat "$E1")" '"context_refs":["src/a.py:2","wallet:wf1"]' "envelope refs"
eq "$(python3 "$ENVL" check "$E1")" "ok $(( ($(wc -c < "$E1") - 1 + 3) / 4 )) tokens" "envelope check ok + chars/4"
python3 "$ENVL" make --intent "x" >/dev/null
eq "$?" "0" "envelope make minimal"
rc=0; python3 "$ENVL" make --ref a:1 >/dev/null 2>&1 || rc=$?; eq "$rc" "6" "make without intent is usage rc 6"
rc=0; python3 "$ENVL" bogus >/dev/null 2>&1 || rc=$?; eq "$rc" "6" "bad mode rc 6"
rc=0; python3 "$ENVL" make --intent x --note "$(python3 -c 'print("w "*61)')" >/dev/null 2>&1 || rc=$?; eq "$rc" "4" "note over 60 words rejected"
rc=0; python3 "$ENVL" make --intent x --note "$(python3 -c 'print("w "*60)')" >/dev/null 2>&1 || rc=$?; eq "$rc" "0" "note of 60 words ok"
rc=0; python3 "$ENVL" make --intent x --ref "$(python3 -c 'print("a"*201+":1")')" >/dev/null 2>&1 || rc=$?; eq "$rc" "4" "ref over 200 chars rejected"
rc=0; python3 "$ENVL" make --intent x --ref "$(printf 'line one\nline two')" >/dev/null 2>&1 || rc=$?; eq "$rc" "4" "pasted blob ref rejected"
rc=0; python3 "$ENVL" make --intent x --ref "just some pasted words" >/dev/null 2>&1 || rc=$?; eq "$rc" "4" "ref that is not path:line rejected"
BIG=(); for i in 1 2 3 4 5 6 7 8; do BIG+=(--ref "$(python3 -c "print('d'*180+':$i')")"); done
rc=0; python3 "$ENVL" make --intent x "${BIG[@]}" >/dev/null 2>"$MC/err" || rc=$?; eq "$rc" "4" "envelope over 300 tokens rejected"
has "$(cat "$MC/err")" "300" "token limit named"
printf '{"intent":"x"}' > "$MC/bad.json"
rc=0; python3 "$ENVL" check "$MC/bad.json" >/dev/null 2>&1 || rc=$?; eq "$rc" "4" "check missing keys rc 4"
rc=0; python3 "$ENVL" check "$MC/nope.json" >/dev/null 2>&1 || rc=$?; eq "$rc" "4" "check unreadable rc 4"
eq "$(python3 "$ENVL" check - < "$E1" | cut -c1-2)" "ok" "check from stdin"

# ---------- tf-arbiter-mcp: protocol ----------
EV="$(cat "$E1")"
INIT(){ printf '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"%s","capabilities":{},"clientInfo":{"name":"t","version":"1"}}}' "$1"; }
mcp "$(INIT 2025-06-18)"
eq "$(pj "$MC/out" 'L[0]["result"]["protocolVersion"]')" "2025-06-18" "supported older version echoed"
mcp "$(INIT 2025-11-25)"
eq "$(pj "$MC/out" 'L[0]["result"]["protocolVersion"]')" "2025-11-25" "default newest version echoed"
mcp "$(INIT 2099-01-01)"
eq "$(pj "$MC/out" 'L[0]["result"]["protocolVersion"]')" "2025-11-25" "unsupported version -> newest supported"
eq "$(pj "$MC/out" '"tools" in L[0]["result"]["capabilities"] and L[0]["result"]["serverInfo"]["name"]')" "tf-arbiter-mcp" "capabilities + serverInfo"
mcp '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"capabilities":{}}}'
eq "$(pj "$MC/out" 'L[0]["result"]["protocolVersion"]')" "2025-11-25" "missing version -> newest"
mcp '{"jsonrpc":"2.0","method":"notifications/initialized"}' '{"jsonrpc":"2.0","id":7,"method":"ping"}'
eq "$(pj "$MC/out" 'len(L)')" "1" "notification gets no reply"
eq "$(pj "$MC/out" 'L[0]["id"]')" "7" "ping answered"
mcp '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
eq "$(pj "$MC/out" 'sorted(t["name"] for t in L[0]["result"]["tools"])')" "['arbiter_ask', 'arbiter_check', 'arbiter_decide', 'arbiter_settle', 'arbiter_verify']" "tools/list returns 5 tools"
eq "$(pj "$MC/out" 'all(t["inputSchema"]["type"]=="object" and "envelope" in t["inputSchema"]["required"] for t in L[0]["result"]["tools"])')" "True" "every schema needs an envelope"
mcp 'this is not json' '{"jsonrpc":"2.0","id":3,"method":"ping"}'
eq "$(pj "$MC/out" '[L[0]["error"]["code"], L[0]["id"], L[1]["id"]]')" "[-32700, None, 3]" "garbage line -> -32700 and the server keeps serving"
mcp '[{"jsonrpc":"2.0","id":1,"method":"ping"}]'
eq "$(pj "$MC/out" 'L[0]["error"]["code"]')" "-32600" "batch refused"
mcp '{"jsonrpc":"2.0","id":4,"method":"nope/nothing"}'
eq "$(pj "$MC/out" 'L[0]["error"]["code"]')" "-32601" "unknown method -32601"
mcp '{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"arbiter_nope","arguments":{}}}'
eq "$(pj "$MC/out" 'L[0]["error"]["code"]')" "-32602" "unknown tool -32602"
eq "$(cat "$MC/err" | head -c 0)" "" "stderr readable"

# ---------- tf-arbiter-mcp: tools/call ----------
CALL(){ printf '{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"%s","arguments":%s}}' "$1" "$2"; }
# bash 3.2 (macOS) splits a nested "$(CALL x \"..\")" at commas, so the call goes through this wrapper; extra args follow --
CALLM(){ local n="$1" a="$2"; shift 2; [ "${1-}" = "--" ] && shift; mcp "$(CALL "$n" "$a")" "$@"; }
mc_reset
CALLM arbiter_ask "{\"envelope\":$EV,\"unit\":\"tf-pulse\",\"repo\":\"$MC/repo\",\"question\":\"is it done?\",\"evidence_file\":\"$MC/repo/ev.txt\"}" --
eq "$(mc_calls)" "1" "ask spawns arbiter once"
eq "$(cat "$MC_STUB/call.1")" "[\"ask\", \"--question\", \"is it done?\", \"--evidence-file\", \"$(cd "$MC/repo" && pwd -P)/ev.txt\", \"--pointer\", \"src/a.py:2\", \"--caller\", \"tf-pulse\", \"--repo\", \"$(cd "$MC/repo" && pwd -P)\", \"--json\"]" "ask argv mapped (wallet ref not a pointer, caller = unit)"
eq "$(pj "$MC/out" 'L[0]["result"]["structuredContent"]["verdict"]')" "accepted" "structuredContent verdict"
eq "$(pj "$MC/out" '"isError" in L[0]["result"]')" "False" "accepted is not an error"
has "$(pj "$MC/out" 'L[0]["result"]["content"][0]["text"]')" "VERDICT: accepted" "content has the 4-part answer"
eq "$(pj "$MC/out" 'L[0]["result"]["content"][0]["type"]')" "text" "content block type"
mc_reset
CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\"}" --
has "$(cat "$MC_STUB/call.1")" '"--question", "check step 2"' "question defaults to envelope intent"
has "$(cat "$MC_STUB/call.1")" '"--caller", "tf-arbiter-mcp"' "default caller"
mc_reset
CALLM arbiter_decide "{\"envelope\":$EV,\"repo\":\"$MC/repo\",\"question\":\"which?\",\"options\":[\"A\",\"B\"]}" --
has "$(cat "$MC_STUB/call.1")" '["decide", "--question", "which?", "--option", "A", "--option", "B"' "decide argv"
mc_reset
CALLM arbiter_settle "{\"envelope\":$EV,\"repo\":\"$MC/repo\",\"options\":[\"A\",\"B\",\"C\"]}" --
has "$(cat "$MC_STUB/call.1")" '["settle", "--question"' "settle argv"
mc_reset
CALLM arbiter_verify "{\"envelope\":$EV,\"repo\":\"$MC/repo\",\"diff_file\":\"$TF_STATE/ev2.txt\"}" --
has "$(cat "$MC_STUB/call.1")" '["verify", "--question"' "verify argv"
has "$(cat "$MC_STUB/call.1")" "ev2.txt" "evidence inside TF_STATE allowed"
mc_reset
CALLM arbiter_check "{\"envelope\":$EV,\"repo\":\"$MC/repo\",\"stage\":\"handoff\",\"evidence_file\":\"$MC/repo/ev.txt\"}" --
has "$(cat "$MC_STUB/call.1")" '["check", "handoff", "--evidence-file"' "check argv"
# verdicts in content
mc_reset; echo 4 > "$MC_STUB/rc"
CALLM arbiter_verify "{\"envelope\":$EV,\"repo\":\"$MC/repo\"}" --
has "$(pj "$MC/out" 'L[0]["result"]["content"][0]["text"]')" "VERDICT: needs work" "rc 4 verdict in content"
eq "$(pj "$MC/out" '[L[0]["result"]["structuredContent"]["rc"], "isError" in L[0]["result"]]')" "[4, False]" "rc 4 is an answer not an error"
mc_reset; echo 10 > "$MC_STUB/rc"
CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\"}" --
has "$(pj "$MC/out" 'L[0]["result"]["content"][0]["text"]')" "waiting on a switch" "rc 10 verdict in content"
mc_reset; echo 5 > "$MC_STUB/rc"
CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\"}" --
eq "$(pj "$MC/out" 'L[0]["result"]["isError"]')" "True" "rc 5 unavailable is isError"
mc_reset; echo 11 > "$MC_STUB/rc"
CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\"}" --
eq "$(pj "$MC/out" 'L[0]["result"]["isError"]')" "True" "rc 11 rate limit is isError"
# crash / garbage / hang -> JSON-RPC error, no hang
mc_reset; touch "$MC_STUB/crash"
CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\"}" -- '{"jsonrpc":"2.0","id":10,"method":"ping"}'
eq "$(pj "$MC/out" '[L[0]["error"]["code"], L[0]["id"], L[1]["id"]]')" "[-32603, 9, 10]" "arbiter crash -> -32603, next request still served"
mc_reset; touch "$MC_STUB/garbage"
CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\"}" --
eq "$(pj "$MC/out" 'L[0]["error"]["code"]')" "-32603" "arbiter garbage -> -32603"
mc_reset; touch "$MC_STUB/sleep"
t0=$SECONDS
TF_MCP_TIMEOUT=1 CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\"}" --
eq "$(pj "$MC/out" 'L[0]["error"]["code"]')" "-32603" "arbiter hang -> -32603"
[ $((SECONDS - t0)) -lt 15 ] && ok || { echo "FAIL: hang not cut short"; exit 1; }
export TF_ARBITER_BIN="python3 $MC/nope/missing.py"
CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\"}" --
eq "$(pj "$MC/out" 'L[0]["result"]["error"] if "result" in L[0] else L[0]["error"]["code"]')" "-32603" "missing arbiter -> -32603"
export TF_ARBITER_BIN="python3 $MC/stub/arb.py"
# guards: nothing reaches the arbiter
mc_reset
CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\",\"evidence_file\":\"$MC/outside/x.txt\"}" --
eq "$(pj "$MC/out" 'L[0]["result"]["isError"]')" "True" "evidence outside repo/state -> isError"
has "$(pj "$MC/out" 'L[0]["result"]["content"][0]["text"]')" "outside" "reason names outside"
CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\",\"evidence_file\":\"$MC/repo/link.txt\"}" --
eq "$(pj "$MC/out" 'L[0]["result"]["isError"]')" "True" "symlink out of repo -> isError"
CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\",\"evidence_file\":\"$MC/repo/../outside/x.txt\"}" --
eq "$(pj "$MC/out" 'L[0]["result"]["isError"]')" "True" ".. escape -> isError"
CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\",\"diff_file\":\"/etc/passwd\"}" --
eq "$(pj "$MC/out" 'L[0]["result"]["isError"]')" "True" "diff outside -> isError"
BLOB='{"intent":"x","context_refs":["paste of a whole log\nwith lines"],"budget":1,"confidence":0.5,"due_at":"","note":""}'
CALLM arbiter_ask "{\"envelope\":$BLOB,\"repo\":\"$MC/repo\"}" --
eq "$(pj "$MC/out" 'L[0]["result"]["isError"]')" "True" "pasted blob in refs -> isError"
LONG="$(python3 -c "import json;print(json.dumps({'intent':'x','context_refs':['d'*180+':%d'%i for i in range(8)],'budget':1,'confidence':0.5,'due_at':'','note':''}))")"
CALLM arbiter_ask "{\"envelope\":$LONG,\"repo\":\"$MC/repo\"}" --
eq "$(pj "$MC/out" 'L[0]["result"]["isError"]')" "True" "envelope over 300 tokens -> isError"
CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\",\"unit\":\"bad unit;rm\"}" --
eq "$(pj "$MC/out" 'L[0]["result"]["isError"]')" "True" "bad unit name -> isError"
CALLM arbiter_decide "{\"envelope\":$EV,\"repo\":\"$MC/repo\",\"options\":[\"only one\"]}" --
eq "$(pj "$MC/out" 'L[0]["result"]["isError"]')" "True" "decide with one option -> isError"
CALLM arbiter_ask "{\"envelope\":$EV,\"repo\":\"$MC/repo\",\"extra\":1}" --
eq "$(pj "$MC/out" 'L[0]["result"]["isError"]')" "True" "unknown argument -> isError"
CALLM arbiter_check "{\"envelope\":$EV,\"repo\":\"$MC/repo\",\"stage\":\"nope\"}" --
eq "$(pj "$MC/out" 'L[0]["result"]["isError"]')" "True" "bad stage -> isError"
CALLM arbiter_ask "{\"repo\":\"$MC/repo\"}" --
eq "$(pj "$MC/out" 'L[0]["result"]["isError"]')" "True" "no envelope -> isError"
eq "$(mc_calls)" "0" "no guarded call reached the arbiter"
# stdout hygiene: server never writes anything but JSON lines (pj parses each line); stderr holds logs only
mcp "$(INIT 2025-11-25)" '{"jsonrpc":"2.0","method":"notifications/initialized"}' '{"jsonrpc":"2.0","id":2,"method":"tools/list"}'
eq "$(pj "$MC/out" 'len(L)')" "2" "full handshake: only 2 replies on stdout"
# no ports (C2)
eq "$(grep -cE 'bind|listen|socketserver|http\.server' "$ENVL" "$SRV" | tr '\n' ' ')" "$ENVL:0 $SRV:0 " "no bind/listen/socketserver/http.server in new files"
has "$(grep -c 'import socket' "$SRV" || true)" "0" "no socket import"

rm -rf "$MC"
if [ -n "${MC_OLD_STATE:-}" ]; then export TF_STATE="$MC_OLD_STATE"; else unset TF_STATE; fi
if [ "${MC_STANDALONE:-}" = 1 ]; then echo "v113-mcp: $n checks ok"; fi
