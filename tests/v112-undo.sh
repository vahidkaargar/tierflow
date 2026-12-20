# TierFlow 1.12 tf undo checks. Runs standalone (bash tests/v112-undo.sh) or sourced by tests/v112.sh.
# Stub rollback tools (tf-registry and tf-improve may not exist yet), temp state, empty HOME. No network, no claude CLI.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  UD_STANDALONE=1
fi
UD="$(mktemp -d)"
UD_OLD_STATE="${TF_STATE-}"; UD_OLD_HOME="${HOME-}"; UD_OLD_NOW="${TF_NOW-}"; UD_OLD_COORD="${TF_COORD_DIR-}"
UD_OLD_TEST="${TF_TEST-}"
export TF_STATE="$UD/state" HOME="$UD/home" TF_COORD_DIR="$UD/coord" TF_NOW=1800000000 TF_TEST=1
mkdir -p "$TF_STATE/registry" "$TF_STATE/tuning" "$TF_STATE/watch/patterns" "$TF_STATE/improve" "$TF_STATE/switches" "$TF_COORD_DIR/decisions" "$HOME"
: > "$TF_STATE/.tf-test-marker"
UB="$D/plugins/tierflow/bin/tf-undo"
[ -f "$UB" ] && ok || { echo "FAIL: tf-undo missing"; exit 1; }
U(){ python3 -I "$UB" "$@"; }
NOW=1800000000; OLD=1000
# changelogs (the stores the tools already write)
echo "{\"ts\": $NOW, \"id\": \"reg-1\", \"name\": \"alpha\", \"op\": \"promote\"}" > "$TF_STATE/registry/CHANGELOG.jsonl"
echo "{\"ts\": $NOW, \"id\": \"c1\", \"key\": \"batch_max\", \"old\": 3, \"new\": 4, \"state\": \"trial\"}" > "$TF_STATE/tuning/changes.jsonl"
echo "{\"ts\": $OLD, \"id\": \"flaky-ab12cd34\", \"op\": \"create\"}" > "$TF_STATE/watch/patterns/CHANGELOG.jsonl"
echo "{\"ts\": $NOW, \"id\": \"imp-1\", \"op\": \"branch\"}" > "$TF_STATE/improve/CHANGELOG.jsonl"
echo '{"id": "sw-1", "switch": "deploy", "to": "off", "prev": "x", "hash": "y"}' > "$TF_STATE/switches/ledger.jsonl"
echo '{"id": "d9", "outcome": null}' > "$TF_COORD_DIR/decisions/log.jsonl"
# stub rollback tools: restore <tool>.state from <tool>.before; log argv
for t in reg tune flake imp; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/calls.log"\n[ -n "$STUB_FAIL" ] && exit 4\ncp "%s/%s.before" "%s/%s.state"\n' "$t" "$UD" "$UD" "$t" "$UD" "$t" > "$UD/$t-stub"
  chmod +x "$UD/$t-stub"
done
export TF_REGISTRY_BIN="$UD/reg-stub" TF_TUNE_BIN="$UD/tune-stub" TF_FLAKE_BIN="$UD/flake-stub" TF_IMPROVE_BIN="$UD/imp-stub"
cnt(){ if [ -f "$1" ]; then grep -c "$2" "$1" || true; else echo 0; fi; }

# --- list, week filter, show
out="$(U list)"; eq "$?" "0" "list rc"
for i in reg-1 c1 flaky-ab12cd34 imp-1; do has "$out" "$i" "list has $i"; done
out="$(U list --week)"
has "$out" "reg-1" "week list has recent"
case "$out" in *flaky-ab12cd34*) echo "FAIL: week list shows an old row"; exit 1;; *) ok;; esac
out="$(U show c1)"; eq "$?" "0" "show rc"
has "$out" "tune" "show names the source"
has "$out" "batch_max" "show prints the row"
U show nope >/dev/null 2>&1; eq "$?" "3" "show unknown id rc"

# --- each id round-trips byte-identical through its own tool
for pair in "reg:reg-1:rollback alpha" "tune:c1:rollback c1" "flake:flaky-ab12cd34:patterns rollback flaky-ab12cd34" "imp:imp-1:undo imp-1"; do
  t="${pair%%:*}"; rest="${pair#*:}"; id="${rest%%:*}"; want="${rest#*:}"
  printf 'before-%s\n' "$t" > "$UD/$t.state"; cp "$UD/$t.state" "$UD/$t.before"
  printf 'after-%s\n' "$t" > "$UD/$t.state"
  U "$id" >/dev/null; eq "$?" "0" "undo $id rc"
  cmp -s "$UD/$t.state" "$UD/$t.before" && ok || { echo "FAIL: $id state not byte-identical"; exit 1; }
  has "$(tail -1 "$UD/calls.log")" "$t $want" "undo $id argv"
done
eq "$(wc -l < "$UD/calls.log" | tr -d ' ')" "4" "four tools called, once each"

# --- refusals: switch, ledger, decision log (rc 6, no tool called)
for id in sw-1 sw-77 d9; do
  U "$id" >/dev/null 2>&1; eq "$?" "6" "refuse $id"
done
eq "$(wc -l < "$UD/calls.log" | tr -d ' ')" "4" "refusals call nothing"
U zzz >/dev/null 2>&1; eq "$?" "3" "unknown id rc"
# the same id in two stores is ambiguous: refuse
echo "{\"ts\": $NOW, \"id\": \"c1\", \"op\": \"x\"}" >> "$TF_STATE/improve/CHANGELOG.jsonl"
U c1 >/dev/null 2>&1; eq "$?" "6" "ambiguous id refused"

# --- tool failure and tool not built yet
STUB_FAIL=1 U imp-1 >/dev/null 2>&1; eq "$?" "9" "tool failure rc 9"
TF_REGISTRY_BIN="$UD/not-there" U reg-1 >/dev/null 2>&1; eq "$?" "8" "missing tf-registry rc 8"
out="$(TF_IMPROVE_BIN="$UD/not-there" U imp-1 2>&1)"; eq "$?" "8" "missing tf-improve rc 8"
has "$out" "tf-improve" "message names the missing tool"
U >/dev/null 2>&1; eq "$?" "6" "no args is usage rc 6"

rm -rf "$UD"
if [ -n "$UD_OLD_STATE" ]; then export TF_STATE="$UD_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$UD_OLD_TEST" ]; then export TF_TEST="$UD_OLD_TEST"; else unset TF_TEST; fi
if [ -n "$UD_OLD_HOME" ]; then export HOME="$UD_OLD_HOME"; fi
if [ -n "$UD_OLD_NOW" ]; then export TF_NOW="$UD_OLD_NOW"; else unset TF_NOW; fi
if [ -n "$UD_OLD_COORD" ]; then export TF_COORD_DIR="$UD_OLD_COORD"; else unset TF_COORD_DIR; fi
unset TF_REGISTRY_BIN TF_TUNE_BIN TF_FLAKE_BIN TF_IMPROVE_BIN
if [ -n "${UD_STANDALONE-}" ]; then echo "v112-undo: $n checks passed"; fi
