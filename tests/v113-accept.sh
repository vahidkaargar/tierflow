# TierFlow 1.13 tf-accept (live acceptance runner). Runs standalone (bash tests/v113-accept.sh) or sourced by tests/v113.sh.
# Sandbox copy of the plugin bin, fixture repo root, stub test runner, temp state, empty HOME. No network, no real model, never --live for real.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  AC_STANDALONE=1
fi
AC="$(mktemp -d)"
AC_OLD_HOME="${HOME-}"; AC_OLD_TEST="${TF_TEST-}"; AC_OLD_NOW="${TF_NOW-}"; AC_OLD_STATE="${TF_STATE-}"
export HOME="$AC/home" TF_TEST=1 TF_NOW=1800000000 TZ=UTC
mkdir -p "$HOME" "$AC/sb"
cp -R "$D/plugins/tierflow/bin" "$AC/sb/bin"
TA="$AC/sb/bin/tf-accept"
[ -f "$D/plugins/tierflow/bin/tf-accept" ] && ok || { echo "FAIL: tf-accept missing"; exit 1; }
A(){ python3 -I "$TA" "$@"; }
J(){ python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$@"; }

# fixture repo root: some tools present, some not; tests dir with the mapped test names; units with mindsets
mkroot(){
  rm -rf "$AC/root"
  mkdir -p "$AC/root/plugins/tierflow/bin" "$AC/root/plugins/tierflow/units" "$AC/root/tests"
  for t in tf-health tf-page tf-units tf-voice tf-arbiter tf-switch tf-events tf-watch-guard tf-supervisor tf-lease tf-shadow tf-inventory tf-takeover tf-improve tf-registry tf-study-daily tf-undo tf-walk tf-stop tf-setup tf-route tf-arbiter-mcp tf-land tf-clash; do : > "$AC/root/plugins/tierflow/bin/$t"; done
  for f in "$D"/tests/v1*.sh; do b="$(basename "$f")"; [ "$b" = "v113-accept.sh" ] && continue; : > "$AC/root/tests/$b"; done
  : > "$AC/root/tests/v113-accept.sh"
  printf '{"name": "a", "mindsets": ["careful"]}' > "$AC/root/plugins/tierflow/units/a.json"
  printf '{"name": "b", "mindsets": ["plain", "careful"]}' > "$AC/root/plugins/tierflow/units/b.json"
}
# stub runner: logs "<test-basename> HOME=<home> CI=<ci> STATE=<state>"; fails for names in $AC/failset
cat > "$AC/runner.sh" <<'EOF'
#!/bin/bash
b="$(basename "$1")"
echo "$b HOME=$HOME CI=${CI-} STATE=${TF_STATE-}" >> "$AC_LOG"
grep -qx "$b" "$AC_FAIL" 2>/dev/null && exit 1
exit 0
EOF
chmod +x "$AC/runner.sh"
cat > "$AC/live.sh" <<'EOF'
#!/bin/bash
echo "$1" >> "$AC_LIVE_LOG"
grep -qx "$1" "$AC_LIVE_FAIL" 2>/dev/null && exit 1
exit 0
EOF
chmod +x "$AC/live.sh"
fresh(){
  rm -rf "$AC/st" "$AC/log" "$AC/livelog" "$AC/fail" "$AC/livefail" "$HOME"; mkdir -p "$AC/st" "$HOME"
  : > "$AC/log"; : > "$AC/livelog"; : > "$AC/fail"; : > "$AC/livefail"
  mkroot
  mkdir -p "$AC/st"; : > "$AC/st/.tf-test-marker"
  export TF_STATE="$AC/st" TF_ACCEPT_ROOT="$AC/root" TF_ACCEPT_RUNNER="$AC/runner.sh" TF_ACCEPT_LIVE_CMD="$AC/live.sh"
  export AC_LOG="$AC/log" AC_FAIL="$AC/fail" AC_LIVE_LOG="$AC/livelog" AC_LIVE_FAIL="$AC/livefail"
  export TF_INV_HOST=hub TF_VOICE_CLAUDE=false TF_NOW=1800000000
  unset TF_ACCEPT_ACTIVE
}

# --- list: every item names its tool and test and a class
fresh
out="$(A list)"; eq "$?" "0" "list rc 0"
has "$out" "tf-health" "list names a tool"
has "$out" "v113-health.sh" "list names a test"
js="$(A list --json)"; eq "$?" "0" "list --json rc 0"
echo "$js" > "$AC/list.json"
eq "$(J "$AC/list.json" 'all(i["id"] and i["tool"] and i["test"] and i["class"] in ("proved","partly","deferred") for i in d["items"])')" "True" "every item has id, tool, test, class"
eq "$(J "$AC/list.json" 'len({i["class"] for i in d["items"]})')" "3" "proved, partly and deferred all present"
eq "$(J "$AC/list.json" 'len({i["id"] for i in d["items"]}) == len(d["items"])')" "True" "ids are unique"
eq "$(J "$AC/list.json" 'len(d["items"]) >= 20')" "True" "at least 20 items"
for rel in 1.10 1.11 1.12 1.13 1.14; do has "$js" "\"release\": \"$rel\"" "release $rel covered"; done
has "$js" "\"live\": true" "some items need --live"
has "$(A runbook)" "hub" "runbook names hub"
rb="$(A runbook)"
case "${rb%%laptop*}" in *hub*"build Mac"*) ok;; *) echo "FAIL: runbook order hub, build Mac, laptop: [$rb]"; exit 1;; esac
has "$rb" "stop at the first" "runbook says stop at first failure"

# --- default run: stub runner, no live, deferred never run
fresh
out="$(A run)"; rc=$?; eq "$rc" "0" "default run rc 0"
h="$(python3 -c 'import hashlib;print(hashlib.sha256(b"hub").hexdigest()[:12])')"
f="$TF_STATE/accept/$h-1800000000.json"
[ -f "$f" ] && ok || { echo "FAIL: no report at $f"; ls -R "$TF_STATE"; exit 1; }
eq "$(ls "$TF_STATE/accept" | wc -l | tr -d ' ')" "1" "exactly one report file"
eq "$(J "$f" 'd["live"]')" "False" "report says not live"
eq "$(J "$f" 'd["summary"]["fail"]')" "0" "no failures"
eq "$(J "$f" 'd["summary"]["pass"] > 5')" "True" "several items pass"
eq "$(J "$f" 'all(i["result"] == "deferred" for i in d["items"] if i["class"] == "deferred")')" "True" "deferred items are not run"
eq "$(J "$f" 'all(i["result"] == "skipped" for i in d["items"] if i.get("live"))')" "True" "live items skipped without --live"
eq "$(J "$f" 'all(i["result"] in ("pass","fail","skip","skipped","deferred") for i in d["items"])')" "True" "result values are known"
[ ! -s "$AC/livelog" ] && ok || { echo "FAIL: live command ran without --live"; exit 1; }
# one voice line, last, passes tf-voice check
last="$(printf '%s\n' "$out" | tail -n 1)"
python3 -I "$AC/sb/bin/tf-voice" check "$last" >/dev/null; eq "$?" "0" "voice line passes tf-voice check"
has "$last" "passed" "voice line says passed"
eq "$(printf '%s\n' "$out" | grep -c 'Acceptance run')" "1" "exactly one voice line"
# runner sandbox: temp HOME, CI=1, temp state, one call per test even when several items share it
tot="$(wc -l < "$AC/log" | tr -d ' ')"; uq="$(cut -d' ' -f1 "$AC/log" | sort -u | wc -l | tr -d ' ')"
eq "$tot" "$uq" "each test runs once"
[ "$tot" -gt 3 ] && ok || { echo "FAIL: runner barely used ($tot)"; exit 1; }
if grep -q "HOME=$AC/home " "$AC/log"; then echo "FAIL: test ran in the caller HOME"; exit 1; else ok; fi
if grep -q "STATE=$AC/st\$" "$AC/log"; then echo "FAIL: test ran with the real state"; exit 1; else ok; fi
if grep -qv "CI=1 " "$AC/log"; then echo "FAIL: CI=1 missing"; exit 1; else ok; fi
if grep -q "v113-accept.sh" "$AC/log"; then echo "FAIL: runner started itself"; exit 1; else ok; fi
eq "$(ls -A "$HOME" | wc -l | tr -d ' ')" "0" "caller HOME untouched"

# --- failing test -> rc 4, item fail, voice says problems
fresh
echo "v110-guard.sh" > "$AC/fail"
out="$(A run)"; eq "$?" "4" "one failing test: rc 4"
f="$(ls "$TF_STATE"/accept/*.json)"
eq "$(J "$f" 'd["summary"]["fail"] >= 1')" "True" "failure counted"
eq "$(J "$f" 'all(i["result"] == "fail" for i in d["items"] if i["test"] == "v110-guard.sh")')" "True" "every item on that test fails"
last="$(printf '%s\n' "$out" | tail -n 1)"
has "$last" "did not pass" "voice line says problems"
python3 -I "$AC/sb/bin/tf-voice" check "$last" >/dev/null; eq "$?" "0" "failure voice line passes tf-voice check"

# --- missing tool or test file: skip, not fail
fresh
rm -f "$AC/root/plugins/tierflow/bin/tf-health" "$AC/root/tests/v112-undo.sh"
A run >/dev/null; eq "$?" "0" "missing tool and test: still rc 0"
f="$(ls "$TF_STATE"/accept/*.json)"
eq "$(J "$f" 'all(i["result"] == "skip" for i in d["items"] if i["tool"] == "tf-health" and i["class"] != "deferred")')" "True" "missing tool: skip"
eq "$(J "$f" 'all(i["result"] == "skip" for i in d["items"] if i["test"] == "v112-undo.sh" and i["class"] != "deferred")')" "True" "missing test: skip"
has "$(J "$f" '[i["note"] for i in d["items"] if i["tool"] == "tf-health"][0]')" "not installed" "skip note says why"

# --- manifests list mindsets (read-only check of units/*.json)
fresh
printf '{"name": "c"}' > "$AC/root/plugins/tierflow/units/c.json"
out="$(A run)"; eq "$?" "4" "manifest without mindsets: rc 4"
f="$(ls "$TF_STATE"/accept/*.json)"
has "$(J "$f" '[i["note"] for i in d["items"] if i["id"] == "a113-mindsets"][0]')" "c" "note names the manifest"
fresh; echo "not json" > "$AC/root/plugins/tierflow/units/c.json"
A run >/dev/null; eq "$?" "4" "corrupt manifest: rc 4"
fresh; printf '{"name": "c", "mindsets": []}' > "$AC/root/plugins/tierflow/units/c.json"
A run >/dev/null; eq "$?" "4" "empty mindsets: rc 4"
fresh; rm -rf "$AC/root/plugins/tierflow/units"
A run >/dev/null; eq "$?" "0" "no units folder: skip, rc 0"

# --- --only
fresh
id="$(A list --json | python3 -I -c 'import json,sys; print([i["id"] for i in json.load(sys.stdin)["items"] if i["class"]=="proved" and not i.get("live")][0])')"
A run --only "$id" >/dev/null; eq "$?" "0" "--only known id rc 0"
f="$(ls "$TF_STATE"/accept/*.json)"
eq "$(J "$f" 'len(d["items"])')" "1" "--only runs one item"
A run --only nope-nope >/dev/null 2>&1; eq "$?" "6" "--only unknown id rc 6"
A run --bogus >/dev/null 2>&1; eq "$?" "6" "unknown option rc 6"
A >/dev/null 2>&1; eq "$?" "6" "no command rc 6"

# --- --live (stub command only)
fresh
out="$(A run --live)"; eq "$?" "0" "--live with passing stub rc 0"
[ -s "$AC/livelog" ] && ok || { echo "FAIL: live stub not called"; exit 1; }
f="$(ls "$TF_STATE"/accept/*.json)"
eq "$(J "$f" 'd["live"]')" "True" "report says live"
eq "$(J "$f" 'all(i["result"] == "pass" for i in d["items"] if i.get("live"))')" "True" "live items pass"
fresh; A list --json | python3 -I -c 'import json,sys; print([i["id"] for i in json.load(sys.stdin)["items"] if i.get("live")][0])' > "$AC/livefail"
A run --live >/dev/null; eq "$?" "4" "a failing live item: rc 4"
fresh; : > "$AC/livelog"
A run --live --only "$(A list --json | python3 -I -c 'import json,sys; print([i["id"] for i in json.load(sys.stdin)["items"] if i.get("live")][0])')" >/dev/null
eq "$(wc -l < "$AC/livelog" | tr -d ' ')" "1" "--live --only runs just that live item"

# --- nested run refused, no sockets or remote contact in the file
fresh
TF_ACCEPT_ACTIVE=1 A run >/dev/null 2>&1; eq "$?" "6" "nested run refused"
for w in bind listen socketserver http.server urllib.request ssh rsync; do
  c="$(grep -c "\b$w\b" "$D/plugins/tierflow/bin/tf-accept" || true)"; eq "$c" "0" "tf-accept has no '$w'"
done
# seams need TF_TEST: with it empty the stub runner must not be called
fresh
TF_TEST= A run --only a113-mindsets >/dev/null 2>&1
eq "$(wc -l < "$AC/log" | tr -d ' ')" "0" "seams are ignored without TF_TEST"

export HOME="$AC_OLD_HOME" TF_TEST="$AC_OLD_TEST" TF_NOW="$AC_OLD_NOW"
if [ -n "$AC_OLD_STATE" ]; then export TF_STATE="$AC_OLD_STATE"; else unset TF_STATE; fi
for v in TF_ACCEPT_ROOT TF_ACCEPT_RUNNER TF_ACCEPT_LIVE_CMD TF_INV_HOST TF_VOICE_CLAUDE AC_LOG AC_FAIL AC_LIVE_LOG AC_LIVE_FAIL; do unset "$v"; done
rm -rf "$AC"
if [ "${AC_STANDALONE-}" = 1 ]; then echo "v113-accept: $n checks ok"; fi
