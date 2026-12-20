# TierFlow 1.13 tf-health checks (the both-down report). Runs standalone (bash tests/v113-health.sh) or sourced by tests/v113.sh.
# Sandbox copy of the plugin bin, temp state, fake clock, service seams (no real systemctl or launchctl), empty HOME. No network.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  HL_STANDALONE=1
fi
HL="$(mktemp -d)"
HL_OLD_STATE="${TF_STATE-}"; HL_OLD_HOME="${HOME-}"; HL_OLD_NOW="${TF_NOW-}"; HL_OLD_COORD="${TF_COORD_DIR-}"; HL_OLD_TEST="${TF_TEST-}"
export HOME="$HL/home" TF_TEST=1 TF_NOW=1800000000 TZ=UTC
mkdir -p "$HOME" "$HL/sb"
cp -R "$D/plugins/tierflow/bin" "$HL/sb/bin"
rm -f "$HL/sb/bin/tf-collect" "$HL/sb/bin/tf-units"
HB="$HL/sb/bin/tf-health"
[ -f "$D/plugins/tierflow/bin/tf-health" ] && ok || { echo "FAIL: tf-health missing"; exit 1; }
NOW=1800000000
fresh(){  # fresh: new state, new coord dir, svc seams, no old env
  rm -rf "$HL/st" "$HL/coord" "$HL/svcroot" "$HL/run.log"
  mkdir -p "$HL/st/watch" "$HL/coord" "$HL/svcroot"
  : > "$HL/st/.tf-test-marker"
  export TF_STATE="$HL/st" TF_COORD_DIR="$HL/coord" TF_WATCH_SVC_OS=linux TF_WATCH_SVC_ROOT="$HL/svcroot" TF_WATCH_SVC_RUN="$HL/run.log"
  unset TF_MACHINE_ROLE
  export TF_NOW=$NOW
}
H(){ python3 -I "$HB" "$@"; }
watch_on(){  # watch_on <heartbeat age seconds>
  echo installed > "$TF_STATE/watch/installed"
  printf '{"ts": %s, "interval": 60}' "$((TF_NOW - $1))" > "$TF_STATE/watch/heartbeat"
}
gaveup(){ printf '{"ts": %s, "kind": "supervisor-gave-up", "restarts": 3}\n' "$1" >> "$TF_STATE/watch/incidents.jsonl"; }
lines(){ if [ -f "$HL/coord/outbox.md" ]; then wc -l < "$HL/coord/outbox.md" | tr -d ' '; else echo 0; fi; }

# --- ok, and each half alone is not "both down"
fresh
out="$(H check)"; eq "$?" "0" "nothing installed: ok"; eq "$out" "ok" "ok text"
watch_on 10; H check >/dev/null; eq "$?" "0" "fresh heartbeat ok"
watch_on 4000; H check >/dev/null; eq "$?" "0" "stale heartbeat alone: the supervisor still works, not both down"
fresh; gaveup "$((NOW-100))"; H check >/dev/null; eq "$?" "0" "gave-up row but watch not installed: ok"
fresh; watch_on 10; gaveup "$((NOW-100))"; H check >/dev/null; eq "$?" "0" "gave-up row but heartbeat fresh: ok"
fresh; watch_on 4000; gaveup "$((NOW-7200))"; H check >/dev/null; eq "$?" "0" "old gave-up row (over an hour): not both down"

# --- both down here: rc 12, one line per hour
fresh; watch_on 4000; gaveup "$((NOW-100))"
out="$(H check)"; eq "$?" "12" "stale watch + supervisor gave up: rc 12"
has "$out" "both down" "check text says both down"
js="$(H check --json)"; eq "$?" "12" "check --json rc 12"
has "$js" '"result": "both-down"' "json result"
has "$js" '"key": "local"' "json names the local incident"
H report >"$HL/r1"; eq "$?" "12" "report rc follows check"
eq "$(lines)" "1" "first report: one outbox line"
H report >"$HL/r2"
eq "$(lines)" "1" "second run in the same hour: still one line"
export TF_NOW=$((NOW+1800)); H report >/dev/null; eq "$(lines)" "1" "30 minutes later: still one line"
export TF_NOW=$((NOW+3700)); gaveup "$((NOW+3690))"
H report >/dev/null; eq "$?" "12" "an hour later still down: rc 12"
eq "$(lines)" "2" "next hour: a second line"
export TF_NOW=$NOW
js="$(H report --json)"; eq "$?" "12" "report --json rc 12"
eq "$(lines)" "2" "report --json sends nothing"
has "$js" '"needs"' "report --json lists the needs-you items"
has "$js" '"lines"' "report --json lists the lines"
line="$(sed -n 1p "$HL/coord/outbox.md")"
has "$line" "background watcher" "the line says what is wrong"
text="${line#*| }"
H report --json >/dev/null
printf '%s' "$text" | python3 -I "$HL/sb/bin/tf-voice" check - >"$HL/vout" 2>&1; eq "$?" "0" "the report line passes the plain-words check: $(cat "$HL/vout")"
[ "$(printf '%s' "$text" | wc -w | tr -d ' ')" -le 60 ] && ok || { echo "FAIL: report line over 60 words"; exit 1; }

# --- an incident that clears reports again when it returns
fresh; watch_on 4000; gaveup "$((NOW-100))"; H report >/dev/null
watch_on 5; H report >/dev/null; eq "$?" "0" "recovered: rc 0"
eq "$(lines)" "1" "recovery sends nothing"

# --- own timer stale: rc 13 wiring dead
fresh; watch_on 10
H svc install --yes >/dev/null; eq "$?" "0" "svc install for the stale-timer case"
printf '{"ts": %s}' "$((NOW-3*3600))" > "$TF_STATE/health/last.json"
out="$(H check)"; eq "$?" "13" "timer last ran 3 h ago: rc 13"
has "$out" "wiring dead" "text says wiring dead"
js="$(H check --json)"; has "$js" '"result": "wiring-dead"' "json says wiring-dead"
printf '{"ts": %s}' "$((NOW-3600))" > "$TF_STATE/health/last.json"
H check >/dev/null; eq "$?" "0" "timer ran an hour ago: ok"
printf '{"ts": %s}' "$((NOW-3*3600))" > "$TF_STATE/health/last.json"
H tick >/dev/null; eq "$?" "0" "tick rc 0"
H check >/dev/null; eq "$?" "0" "tick stamps the timer: ok again"
eq "$(lines)" "0" "tick with nothing wrong sends nothing"
printf '{"ts": %s}' "$((NOW-3*3600))" > "$TF_STATE/health/last.json"
watch_on 4000; gaveup "$((NOW-100))"
H check >/dev/null; eq "$?" "12" "both down wins over a stale timer"
fresh; watch_on 4000; gaveup "$((NOW-100))"; H tick >/dev/null; eq "$?" "0" "tick rc 0 even when both down"
eq "$(lines)" "1" "tick reports the incident"
H tick >/dev/null; eq "$(lines)" "1" "second tick: still one line"
fresh; H check >/dev/null; eq "$?" "0" "no timer installed: no timer check"

# --- peers from collected data
fresh
mkdir -p "$TF_STATE/fleet/aaaa1111/watch" "$TF_STATE/fleet/bbbb2222/watch" "$TF_STATE/fleet/cccc3333/watch"
echo '{"alias": "mac1", "role": "worker"}' > "$TF_STATE/fleet/aaaa1111/machine.json"
echo '{"alias": "laptop1", "role": "laptop", "may_sleep": true}' > "$TF_STATE/fleet/bbbb2222/machine.json"
echo '{"alias": "mac2", "role": "worker"}' > "$TF_STATE/fleet/cccc3333/machine.json"
for h in aaaa1111 bbbb2222; do
  printf '{"ts": %s, "interval": 60}' "$((NOW-5000))" > "$TF_STATE/fleet/$h/watch/heartbeat"
  printf '{"ts": %s, "kind": "supervisor-gave-up"}\n' "$((NOW-200))" > "$TF_STATE/fleet/$h/watch/incidents.jsonl"
done
printf '{"ts": %s, "interval": 60}' "$((NOW-5000))" > "$TF_STATE/fleet/cccc3333/watch/heartbeat"   # stale but supervisor never gave up
out="$(H check)"; eq "$?" "12" "a collected peer both down: rc 12"
has "$out" "mac1" "the peer is named"
case "$out" in *laptop1*) echo "FAIL: asleep laptop reported"; exit 1;; *) ok;; esac
case "$out" in *mac2*) echo "FAIL: peer with a working supervisor reported"; exit 1;; *) ok;; esac
H report >/dev/null
eq "$(lines)" "1" "one line for the peer, none for the asleep laptop"
has "$(cat "$HL/coord/outbox.md")" "mac1" "the outbox line names the peer"
rm -rf "$TF_STATE/fleet/aaaa1111"
H check >/dev/null; eq "$?" "0" "only the asleep laptop is left: ok"
fresh; mkdir -p "$TF_STATE/fleet/dddd4444/watch"
echo '{"alias": "mac3"}' > "$TF_STATE/fleet/dddd4444/machine.json"
printf '{"ts": %s, "interval": 60}' "$((NOW-5))" > "$TF_STATE/fleet/dddd4444/watch/heartbeat"
printf '{"ts": %s, "kind": "supervisor-gave-up"}\n' "$((NOW-200))" > "$TF_STATE/fleet/dddd4444/watch/incidents.jsonl"
H check >/dev/null; eq "$?" "0" "a peer with a fresh heartbeat is not down"
fresh; mkdir -p "$TF_STATE/fleet/eeee5555"; echo "not json" > "$TF_STATE/fleet/eeee5555/machine.json"
H check >/dev/null; eq "$?" "0" "a corrupt collected folder does not break check"

# --- svc: own timer, seams only
fresh
out="$(H svc install)"; eq "$?" "0" "install without --yes: plan, rc 0"
has "$out" "nothing changed" "plan says nothing changed"
[ ! -e "$HOME/../svcroot/.config/systemd/user/tf-health.timer" ] && [ ! -e "$HL/svcroot/.config/systemd/user/tf-health.timer" ] && ok || { echo "FAIL: plan wrote files"; exit 1; }
[ ! -f "$HL/run.log" ] && ok || { echo "FAIL: plan ran commands"; exit 1; }
H svc status >/dev/null; eq "$?" "3" "status: not installed rc 3"
H svc install --yes >/dev/null; eq "$?" "0" "svc install --yes"
U="$HL/svcroot/.config/systemd/user"
[ -f "$U/tf-health.service" ] && [ -f "$U/tf-health.timer" ] && ok || { echo "FAIL: unit files missing"; exit 1; }
has "$(cat "$U/tf-health.service")" "tf-health" "service runs tf-health"
has "$(cat "$U/tf-health.service")" " tick" "service runs tick"
has "$(cat "$U/tf-health.service")" "TF_STATE=$HL/st" "service carries TF_STATE"
has "$(cat "$U/tf-health.timer")" "OnUnitActiveSec=15min" "timer every 15 min"
has "$(cat "$HL/run.log")" "systemctl --user daemon-reload" "daemon-reload recorded"
has "$(cat "$HL/run.log")" "systemctl --user enable --now tf-health.timer" "timer enabled"
case "$(cat "$HL/run.log")" in *tf-watchd*|*tf-supervisor*) echo "FAIL: svc touched the watch units"; exit 1;; *) ok;; esac
[ ! -e "$U/tf-watchd.service" ] && [ ! -e "$U/tf-supervisor.timer" ] && ok || { echo "FAIL: watch units written"; exit 1; }
[ -f "$TF_STATE/health/installed" ] && ok || { echo "FAIL: marker missing"; exit 1; }
H svc status >/dev/null; eq "$?" "0" "status: installed rc 0"
H svc install --yes >/dev/null; eq "$?" "0" "install twice is fine"
H svc uninstall --yes >/dev/null; eq "$?" "0" "uninstall"
[ ! -e "$U/tf-health.timer" ] && [ ! -e "$U/tf-health.service" ] && [ ! -e "$TF_STATE/health/installed" ] && ok || { echo "FAIL: uninstall left files"; exit 1; }
has "$(cat "$HL/run.log")" "systemctl --user disable --now tf-health.timer" "timer disabled"
H svc status >/dev/null; eq "$?" "3" "status after uninstall rc 3"
fresh; TF_WATCH_SVC_OS=darwin H svc install --yes >/dev/null; eq "$?" "0" "darwin install"
P="$HL/svcroot/Library/LaunchAgents/com.tierflow.health.plist"
[ -f "$P" ] && ok || { echo "FAIL: plist missing"; exit 1; }
has "$(cat "$P")" "com.tierflow.health" "plist label"
has "$(cat "$P")" "<integer>900</integer>" "plist every 15 minutes"
has "$(cat "$HL/run.log")" "launchctl bootstrap" "bootstrap recorded"
H svc bogus >/dev/null 2>&1; eq "$?" "6" "svc bad word rc 6"

# --- laptops get no timer by default
fresh; TF_MACHINE_ROLE=laptop H svc install --yes >/dev/null 2>&1; eq "$?" "6" "laptop: install refused"
[ ! -e "$HL/svcroot/.config/systemd/user/tf-health.timer" ] && [ ! -f "$HL/run.log" ] && ok || { echo "FAIL: laptop got a timer"; exit 1; }
printf '{"self": "laptop1", "machines": [{"alias": "laptop1", "role": "laptop"}, {"alias": "hub", "role": "hub"}]}' > "$TF_STATE/fleet.json"
H svc install --yes >/dev/null 2>&1; eq "$?" "6" "laptop from fleet.json: install refused"
H svc install --yes --force >/dev/null; eq "$?" "0" "laptop with --force: installed"
[ -f "$HL/svcroot/.config/systemd/user/tf-health.timer" ] && ok || { echo "FAIL: forced install wrote nothing"; exit 1; }
fresh; printf '{"self": "hub", "machines": [{"alias": "laptop1", "role": "laptop"}, {"alias": "hub", "role": "hub"}]}' > "$TF_STATE/fleet.json"
H svc install --yes >/dev/null; eq "$?" "0" "hub: install allowed"

# --- usage and hygiene
H >/dev/null 2>&1; eq "$?" "6" "no args rc 6"
H check --bogus >/dev/null 2>&1; eq "$?" "6" "bad flag rc 6"
H nope >/dev/null 2>&1; eq "$?" "6" "unknown command rc 6"
if grep -E '\b(bind|listen|socketserver|http\.server)\b' "$D/plugins/tierflow/bin/tf-health" >/dev/null; then echo "FAIL: tf-health opens a socket"; exit 1; fi; ok
if grep -E 'urllib|http\.client|requests|socket' "$D/plugins/tierflow/bin/tf-health" >/dev/null; then echo "FAIL: tf-health uses the network"; exit 1; fi; ok

rm -rf "$HL"
[ -n "$HL_OLD_STATE" ] && export TF_STATE="$HL_OLD_STATE" || unset TF_STATE
[ -n "$HL_OLD_HOME" ] && export HOME="$HL_OLD_HOME" || unset HOME
[ -n "$HL_OLD_NOW" ] && export TF_NOW="$HL_OLD_NOW" || unset TF_NOW
[ -n "$HL_OLD_COORD" ] && export TF_COORD_DIR="$HL_OLD_COORD" || unset TF_COORD_DIR
[ -n "$HL_OLD_TEST" ] && export TF_TEST="$HL_OLD_TEST" || unset TF_TEST
unset TF_WATCH_SVC_OS TF_WATCH_SVC_ROOT TF_WATCH_SVC_RUN TF_MACHINE_ROLE
[ -z "${HL_STANDALONE-}" ] || echo "v113-health: $n checks ok"
