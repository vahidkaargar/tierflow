# TierFlow 1.12 lease + paused-job resume + idempotent side effect checks. Runs standalone (bash tests/v112-lease.sh) or sourced by tests/v112.sh.
# Fake clock (TF_NOW), stub tf-mission and tf-coord, temp state, empty HOME. No network, no claude CLI.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  LS_STANDALONE=1
fi
LS="$(mktemp -d)"
LS_OLD_STATE="${TF_STATE-}"; LS_OLD_HOME="${HOME-}"; LS_OLD_NOW="${TF_NOW-}"; LS_OLD_COORD="${TF_COORD_DIR-}"
export TF_STATE="$LS/state" HOME="$LS/home" TF_COORD_DIR="$LS/coord"
mkdir -p "$TF_STATE" "$HOME" "$TF_COORD_DIR"
LB="$D/plugins/tierflow/bin/tf-lease"
[ -f "$LB" ] && ok || { echo "FAIL: tf-lease missing"; exit 1; }
L(){ python3 -I "$LB" "$@"; }
# stubs that only log their argv
printf '#!/bin/sh\necho "$@" >> "%s/mission.log"\n' "$LS" > "$LS/mission-stub"
printf '#!/bin/sh\necho "$@" >> "%s/coord.log"\necho L99\n' "$LS" > "$LS/coord-stub"
chmod +x "$LS/mission-stub" "$LS/coord-stub"
export TF_MISSION_BIN="$LS/mission-stub" TF_COORD_BIN="$LS/coord-stub"
cnt(){ if [ -f "$1" ]; then grep -c "$2" "$1" || true; else echo 0; fi; }

# --- two claims, one lease
export TF_NOW=1000
L claim J1 --owner A --mission M1 --step S1 --project P >/dev/null; eq "$?" "0" "first claim rc"
out="$(L claim J1 --owner B 2>&1)"; eq "$?" "3" "second claim refused rc"
has "$out" "held" "second claim says held"
eq "$(python3 -I -c 'import json,sys; print(len(json.load(open(sys.argv[1]))["leases"]))' "$TF_STATE/leases/leases.json")" "1" "one lease for one job"
export TF_NOW=1500
L renew J1 --owner A >/dev/null; eq "$?" "0" "owner renews"
L renew J1 --owner B >/dev/null 2>&1; eq "$?" "3" "stranger cannot renew"
L claim "" --owner A >/dev/null 2>&1; eq "$?" "6" "empty key is a usage error"

# --- once: the command runs one time
SIDE="$LS/side"
L once k1 --job J1 -- sh -c "echo ran >> '$SIDE'" >/dev/null; eq "$?" "0" "once first run rc"
out="$(L once k1 --job J1 -- sh -c "echo ran >> '$SIDE'")"; eq "$?" "0" "once repeat rc"
has "$out" "already done" "repeat says already done"
eq "$(cnt "$SIDE" ran)" "1" "side effect ran once"

# --- lease silent past ttl: re-queued once, note lists done keys
export TF_NOW=2399
L tick >/dev/null; eq "$(cnt "$LS/mission.log" todo)" "0" "live lease not re-queued"
export TF_NOW=2401
out="$(L tick)"; eq "$?" "0" "tick rc"
eq "$(cnt "$LS/mission.log" 'step S1 todo')" "1" "expired lease re-queued"
has "$(cat "$LS/mission.log")" "done: k1" "note lists done keys"
has "$(cat "$LS/mission.log")" "--project P" "project passed on"
export TF_NOW=2500
L tick >/dev/null
eq "$(cnt "$LS/mission.log" 'step S1 todo')" "1" "second tick does not re-queue again"
L claim J1 --owner B >/dev/null; eq "$?" "0" "expired lease can be claimed again"
L release J1 --owner B >/dev/null; eq "$?" "0" "release rc"
L claim J1 --owner C >/dev/null; eq "$?" "0" "claim after release"

# --- started but not done: never repeat blindly
L once k2 --job J1 -- sh -c 'kill -9 $$' >/dev/null 2>&1; [ "$?" != "0" ] && ok || { echo "FAIL: killed command rc"; exit 1; }
out="$(L once k2 --job J1 -- sh -c "echo ran2 >> '$SIDE'" 2>&1)"; eq "$?" "7" "started-not-done no probe rc 7"
eq "$(cnt "$SIDE" ran2)" "0" "command not repeated without probe"
eq "$(cnt "$LS/coord.log" 'lead')" "1" "one lead raised"
has "$(cat "$LS/coord.log")" "k2" "lead names the key"
out="$(L once k2 --job J1 --probe true -- sh -c "echo ran2 >> '$SIDE'" 2>&1)"; eq "$?" "0" "probe rc 0 marks done"
eq "$(cnt "$SIDE" ran2)" "0" "probe success did not run the command"
out="$(L once k2 --job J1 -- sh -c "echo ran2 >> '$SIDE'")"
has "$out" "already done" "key done after probe"
L once k3 --job J1 -- sh -c 'kill -9 $$' >/dev/null 2>&1
L once k3 --job J1 --probe false -- sh -c "echo ran3 >> '$SIDE'" >/dev/null; eq "$?" "0" "probe rc 1 reruns command"
eq "$(cnt "$SIDE" ran3)" "1" "probe failure ran the command once"

# --- paused job resumes once after an answer
export TF_NOW=3000
cat > "$TF_COORD_DIR/leads.json" <<'EOF2'
{"next": 8, "leads": {"L7": {"id": "L7", "state": "open"}}}
EOF2
L pause J2 --waiting L7 --mission M2 --step S2 --project P >/dev/null; eq "$?" "0" "pause rc"
L tick >/dev/null
eq "$(cnt "$LS/mission.log" 'step S2')" "0" "open lead: no resume"
cat > "$TF_COORD_DIR/leads.json" <<'EOF2'
{"next": 8, "leads": {"L7": {"id": "L7", "state": "answered", "pick": "1"}}}
EOF2
L tick >/dev/null
eq "$(cnt "$LS/mission.log" 'step S2 todo')" "1" "answered lead: resumed"
L tick >/dev/null
eq "$(cnt "$LS/mission.log" 'step S2 todo')" "1" "resumed once only"
# pending switch permit
L pause J4 --waiting pending:p1 --mission M4 --step S4 >/dev/null
L tick >/dev/null; eq "$(cnt "$LS/mission.log" 'step S4')" "0" "no permit: no resume"
mkdir -p "$TF_STATE/switches/permits"; echo '{}' > "$TF_STATE/switches/permits/p1.json"
L tick >/dev/null; eq "$(cnt "$LS/mission.log" 'step S4 todo')" "1" "permit: resumed"
# 1.15 lock installed (temp root, test mode): the owner's permit is read from LOCK_ROOT/permits
L pause J4b --waiting pending:p2 --mission M4b --step S4b >/dev/null
L tick >/dev/null; eq "$(cnt "$LS/mission.log" 'step S4b')" "0" "lock installed, no permit: no resume"
mkdir -p "$LS/lockroot/permits"; : > "$LS/lockroot/.tf-lock-test"; chmod 0755 "$LS/lockroot"
echo '{}' > "$LS/lockroot/permits/p2.json"
TF_LOCK_ROOT="$LS/lockroot" L tick >/dev/null; eq "$(cnt "$LS/mission.log" 'step S4b todo')" "1" "lock installed: root permit resumes"
# decision outcome
mkdir -p "$TF_COORD_DIR/decisions"
echo '{"id": "d1", "outcome": null}' > "$TF_COORD_DIR/decisions/log.jsonl"
L pause J5 --waiting decision:d1 --mission M5 --step S5 >/dev/null
L tick >/dev/null; eq "$(cnt "$LS/mission.log" 'step S5')" "0" "no outcome: no resume"
echo '{"id": "d1", "outcome": "good"}' >> "$TF_COORD_DIR/decisions/log.jsonl"
L tick >/dev/null; eq "$(cnt "$LS/mission.log" 'step S5 todo')" "1" "outcome written: resumed"
# paused job carries done keys into the resume note
L once kz --job J6 -- true >/dev/null
L pause J6 --waiting L8 --mission M6 --step S6 >/dev/null
cat > "$TF_COORD_DIR/leads.json" <<'EOF2'
{"next": 9, "leads": {"L8": {"id": "L8", "state": "answered"}}}
EOF2
L tick >/dev/null
has "$(grep 'step S6' "$LS/mission.log")" "done: kz" "resume note lists done keys"

rm -rf "$LS"
if [ -n "$LS_OLD_STATE" ]; then export TF_STATE="$LS_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$LS_OLD_HOME" ]; then export HOME="$LS_OLD_HOME"; fi
if [ -n "$LS_OLD_NOW" ]; then export TF_NOW="$LS_OLD_NOW"; else unset TF_NOW; fi
if [ -n "$LS_OLD_COORD" ]; then export TF_COORD_DIR="$LS_OLD_COORD"; else unset TF_COORD_DIR; fi
unset TF_MISSION_BIN TF_COORD_BIN
if [ -n "${LS_STANDALONE-}" ]; then echo "v112-lease: $n checks passed"; fi
