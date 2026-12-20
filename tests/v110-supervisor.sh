# TierFlow 1.10 tf-supervisor + service timer checks. Runs standalone (bash tests/v110-supervisor.sh) or sourced by tests/v110.sh.
# Fake clock; systemctl/launchctl argv are recorded to a file through the TF_TEST seams, nothing real runs.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  SU_STANDALONE=1
fi
SU="$(mktemp -d)"
SU_OLD_STATE="${TF_STATE-}"; SU_OLD_TEST="${TF_TEST-}"; SU_OLD_NOW="${TF_WATCH_NOW-}"
export TF_TEST=1
export TF_STATE="$SU/state"; mkdir -p "$TF_STATE/watch"
export TF_WATCH_SVC_RUN="$SU/run.log" TF_WATCH_SVC_ROOT="$SU/root"
mkdir -p "$SU/bin" "$TF_WATCH_SVC_ROOT"
if cp "$D/plugins/tierflow/bin/tf-supervisor" "$SU/bin/tf-supervisor" 2>/dev/null; then :; else echo "FAIL: tf-supervisor missing"; exit 1; fi
cp "$D/plugins/tierflow/bin/tf-watch-svc" "$SU/bin/tf-watch-svc"
# stub tf-watch records findings; stub tf-events records events
cat > "$SU/bin/tf-watch" <<'EOF'
import json, os
def append_finding(tid, sid, pattern, sev, line, ts):
    with open(os.environ["SU_FINDINGS"], "a") as f:
        f.write(json.dumps([tid, sid, pattern, sev, line, ts]) + "\n")
EOF
cat > "$SU/bin/tf-events" <<'EOF'
import json, os
def append(rec):
    with open(os.environ["SU_EVENTS"], "a") as f:
        f.write(json.dumps(rec) + "\n")
EOF
export SU_FINDINGS="$SU/findings.log" SU_EVENTS="$SU/events.log"
SUP(){ python3 -I "$SU/bin/tf-supervisor" "$@" 2>&1; }
INC="$TF_STATE/watch/incidents.jsonl"
MYUID="$(id -u)"

# not installed
rc=0; out="$(TF_WATCH_NOW=5000 SUP check)" || rc=$?
eq "$rc" "3" "not installed rc"
[ ! -e "$TF_WATCH_SVC_RUN" ] && ok || { echo "FAIL: not-installed ran a command"; exit 1; }
: > "$TF_STATE/watch/installed"
# fresh heartbeat (interval 60, limit 180): nothing
printf '{"ts":4900,"interval":60}' > "$TF_STATE/watch/heartbeat"
rc=0; out="$(TF_WATCH_NOW=5000 SUP check)" || rc=$?
eq "$rc" "0" "fresh heartbeat rc"
[ ! -e "$TF_WATCH_SVC_RUN" ] && [ ! -e "$INC" ] && ok || { echo "FAIL: fresh heartbeat restarted"; exit 1; }
# exactly at the limit: still fine
printf '{"ts":4820,"interval":60}' > "$TF_STATE/watch/heartbeat"
rc=0; out="$(TF_WATCH_NOW=5000 SUP check)" || rc=$?
eq "$rc" "0" "limit heartbeat rc"
[ ! -e "$TF_WATCH_SVC_RUN" ] && ok || { echo "FAIL: restarted at the limit"; exit 1; }
# stale heartbeat (181 s old, interval 60): restart, linux
printf '{"ts":4819,"interval":60}' > "$TF_STATE/watch/heartbeat"
rc=0; out="$(TF_WATCH_SVC_OS=linux TF_WATCH_NOW=5000 SUP check --json)" || rc=$?
eq "$rc" "0" "restart rc"
has "$out" '"result": "restarted"' "restart json"
eq "$(cat "$TF_WATCH_SVC_RUN")" "systemctl --user restart tf-watchd" "linux restart command"
eq "$(wc -l < "$INC" | tr -d ' ')" "1" "one incident row"
has "$(cat "$INC")" '"kind":"supervisor-restart"' "incident kind"
has "$(cat "$SU_EVENTS")" '"event": "tf.supervisor"' "supervisor event"
# macos command
: > "$TF_WATCH_SVC_RUN"
rc=0; out="$(TF_WATCH_SVC_OS=darwin TF_WATCH_NOW=5100 SUP check)" || rc=$?
eq "$rc" "0" "macos restart rc"
eq "$(cat "$TF_WATCH_SVC_RUN")" "launchctl kickstart -k gui/$MYUID/com.tierflow.watchd" "macos restart command"
# third restart is allowed, the fourth within the hour gives up
rc=0; TF_WATCH_SVC_OS=linux TF_WATCH_NOW=5200 SUP check >/dev/null || rc=$?
eq "$rc" "0" "third restart rc"
: > "$TF_WATCH_SVC_RUN"
rc=0; out="$(TF_WATCH_SVC_OS=linux TF_WATCH_NOW=5300 SUP check)" || rc=$?
eq "$rc" "4" "fourth restart: gave up rc"
has "$out" "keeps stopping" "leader line"
[ ! -s "$TF_WATCH_SVC_RUN" ] && ok || { echo "FAIL: gave up but ran a command"; exit 1; }
has "$(cat "$INC")" '"kind":"supervisor-gave-up"' "gave-up incident"
eq "$(wc -l < "$SU_FINDINGS" | tr -d ' ')" "1" "one finding"
has "$(cat "$SU_FINDINGS")" "supervisor-gave-up" "finding pattern"
has "$(cat "$SU_FINDINGS")" '"supervisor-gave-up", 3,' "finding sev 3"
rc=0; TF_WATCH_SVC_OS=linux TF_WATCH_NOW=5400 SUP check >/dev/null || rc=$?
eq "$rc" "4" "still gave up rc"
eq "$(wc -l < "$SU_FINDINGS" | tr -d ' ')" "1" "no second finding in the same hour"
eq "$(grep -c gave-up "$INC")" "1" "one gave-up row"
# restarts at 5000, 5100, 5200: inside the hour until 8600, free after
rc=0; TF_WATCH_SVC_OS=linux TF_WATCH_NOW=8500 SUP check >/dev/null || rc=$?
eq "$rc" "4" "still inside the hour"
rc=0; TF_WATCH_SVC_OS=linux TF_WATCH_NOW=9000 SUP check >/dev/null || rc=$?
eq "$rc" "0" "window passed: restart again"
has "$(cat "$TF_WATCH_SVC_RUN")" "restart tf-watchd" "restart after the window"
# missing heartbeat counts as stale
rm -f "$TF_STATE/watch/heartbeat" "$INC"; : > "$TF_WATCH_SVC_RUN"
rc=0; TF_WATCH_SVC_OS=linux TF_WATCH_NOW=9000 SUP check >/dev/null || rc=$?
eq "$rc" "0" "missing heartbeat restart rc"
eq "$(cat "$TF_WATCH_SVC_RUN")" "systemctl --user restart tf-watchd" "missing heartbeat restarts"
# usage
rc=0; SUP bogus >/dev/null || rc=$?
eq "$rc" "6" "usage rc"
# works without tf-events and tf-watch next to it
mkdir -p "$SU/bare"; cp "$SU/bin/tf-supervisor" "$SU/bare/"; rm -f "$INC"
printf '{"ts":1,"interval":60}' > "$TF_STATE/watch/heartbeat"
rc=0; TF_WATCH_SVC_OS=linux TF_WATCH_NOW=9000 python3 -I "$SU/bare/tf-supervisor" check >/dev/null 2>&1 || rc=$?
eq "$rc" "0" "restart without sibling modules"

# service: supervisor units
printf '#!/usr/bin/env python3\nprint("stub")\n' > "$SU/bin/tf-watch"
SV="$SU/bin/tf-watch-svc"
SVC(){ python3 -I "$SV" "$@" 2>&1; }
SVC_UNIT="$TF_WATCH_SVC_ROOT/.config/systemd/user/tf-supervisor.service"
SVC_TIMER="$TF_WATCH_SVC_ROOT/.config/systemd/user/tf-supervisor.timer"
SPLIST="$TF_WATCH_SVC_ROOT/Library/LaunchAgents/com.tierflow.supervisor.plist"
REALS="$(python3 -I -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$SU/bin/tf-supervisor")"
PYABS="$(python3 -I -c 'import sys;print(sys.executable)')"
: > "$TF_WATCH_SVC_RUN"; rm -f "$TF_STATE/watch/installed"
out="$(TF_WATCH_SVC_OS=linux SVC install --yes)"; rc=$?
eq "$rc" "0" "install linux rc"
[ -f "$SVC_UNIT" ] && [ -f "$SVC_TIMER" ] && ok || { echo "FAIL: supervisor units not written: $out"; exit 1; }
has "$(cat "$SVC_UNIT")" "Type=oneshot" "supervisor service oneshot"
has "$(cat "$SVC_UNIT")" "ExecStart=$PYABS -I $REALS check" "supervisor execstart"
has "$(cat "$SVC_UNIT")" "Environment=TF_STATE=$TF_STATE" "supervisor TF_STATE baked"
has "$(cat "$SVC_TIMER")" "OnUnitActiveSec=5min" "timer 5 min"
has "$(cat "$SVC_TIMER")" "OnBootSec=" "timer starts after boot"
has "$(cat "$SVC_TIMER")" "WantedBy=timers.target" "timer install section"
has "$(cat "$TF_WATCH_SVC_RUN")" "enable --now tf-supervisor.timer" "recorded timer enable"
has "$(cat "$TF_WATCH_SVC_RUN")" "enable --now tf-watchd" "watchd still enabled"
cp "$SVC_TIMER" "$SU/timer.1"
out="$(TF_WATCH_SVC_OS=linux SVC install --yes)"
cmp -s "$SVC_TIMER" "$SU/timer.1" && ok || { echo "FAIL: second install changed timer"; exit 1; }
rc=0; out="$(TF_WATCH_SVC_OS=linux SVC status)" || rc=$?
has "$out" "supervisor: installed" "status says supervisor installed"
out="$(TF_WATCH_SVC_OS=linux SVC install)"
has "$out" "tf-supervisor" "plan mentions supervisor"
: > "$TF_WATCH_SVC_RUN"
out="$(TF_WATCH_SVC_OS=linux SVC uninstall --yes)"; rc=$?
eq "$rc" "0" "uninstall rc"
[ ! -e "$SVC_UNIT" ] && [ ! -e "$SVC_TIMER" ] && ok || { echo "FAIL: uninstall left supervisor units"; exit 1; }
has "$(cat "$TF_WATCH_SVC_RUN")" "disable --now tf-supervisor.timer" "recorded timer disable"
# macos
: > "$TF_WATCH_SVC_RUN"
out="$(TF_WATCH_SVC_OS=darwin SVC install --yes)"; rc=$?
eq "$rc" "0" "install macos rc"
[ -f "$SPLIST" ] && ok || { echo "FAIL: supervisor plist not written: $out"; exit 1; }
has "$(cat "$SPLIST")" "com.tierflow.supervisor" "plist label"
has "$(cat "$SPLIST")" "<key>StartInterval</key>" "plist interval key"
has "$(cat "$SPLIST")" "<integer>300</integer>" "plist 300 s"
has "$(cat "$SPLIST")" "<string>$REALS</string>" "plist supervisor path"
has "$(cat "$SPLIST")" "<string>check</string>" "plist check arg"
has "$(cat "$TF_WATCH_SVC_RUN")" "bootstrap gui/$MYUID $SPLIST" "recorded supervisor bootstrap"
if command -v plutil >/dev/null 2>&1; then plutil -lint "$SPLIST" >/dev/null && ok || { echo "FAIL: plutil supervisor"; exit 1; }; fi
: > "$TF_WATCH_SVC_RUN"
out="$(TF_WATCH_SVC_OS=darwin SVC uninstall --yes)"
[ ! -e "$SPLIST" ] && ok || { echo "FAIL: macos uninstall left supervisor plist"; exit 1; }
has "$(cat "$TF_WATCH_SVC_RUN")" "bootout gui/$MYUID/com.tierflow.supervisor" "recorded supervisor bootout"

rm -rf "$SU"
if [ -n "$SU_OLD_STATE" ]; then export TF_STATE="$SU_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$SU_OLD_TEST" ]; then export TF_TEST="$SU_OLD_TEST"; else unset TF_TEST; fi
if [ -n "$SU_OLD_NOW" ]; then export TF_WATCH_NOW="$SU_OLD_NOW"; else unset TF_WATCH_NOW; fi
unset TF_WATCH_SVC_ROOT TF_WATCH_SVC_RUN SU_FINDINGS SU_EVENTS
if [ -n "${SU_STANDALONE-}" ]; then echo "v110-supervisor: $n checks passed"; fi
