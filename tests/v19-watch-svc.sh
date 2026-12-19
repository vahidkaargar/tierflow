# TierFlow 1.9 tf-watch-svc checks. Runs standalone (bash tests/v19-watch-svc.sh) or sourced by tests/v19.sh.
# No real unit is installed: every systemctl/launchctl call is recorded to a file through the TF_TEST seams.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  WS_STANDALONE=1
fi
WS="$(mktemp -d)"
WS_OLD_STATE="${TF_STATE-}"; WS_OLD_TEST="${TF_TEST-}"
export TF_TEST=1
export TF_STATE="$WS/state"; mkdir -p "$TF_STATE"
export TF_WATCH_SVC_ROOT="$WS/root" TF_WATCH_SVC_RUN="$WS/run.log"
mkdir -p "$TF_WATCH_SVC_ROOT"
# copy the tool next to a stub tf-watch, so the baked path is a plain directory (not a git worktree)
mkdir -p "$WS/bin"
cp "$D/plugins/tierflow/bin/tf-watch-svc" "$WS/bin/tf-watch-svc"
printf '#!/usr/bin/env python3\nprint("stub")\n' > "$WS/bin/tf-watch"
SV="$WS/bin/tf-watch-svc"
SVC(){ python3 -I "$SV" "$@" 2>&1; }
UNIT="$TF_WATCH_SVC_ROOT/.config/systemd/user/tf-watchd.service"
PLIST="$TF_WATCH_SVC_ROOT/Library/LaunchAgents/com.tierflow.watchd.plist"
MARK="$TF_STATE/watch/installed"
REALW="$(python3 -I -c 'import os,sys;print(os.path.realpath(sys.argv[1]))' "$WS/bin/tf-watch")"
PYABS="$(python3 -I -c 'import sys;print(sys.executable)')"

# print linux
out="$(TF_WATCH_SVC_OS=linux SVC print)"; rc=$?
eq "$rc" "0" "print linux rc"
has "$out" "Type=notify" "linux unit: notify"
has "$out" "WatchdogSec=120" "linux unit: watchdog"
has "$out" "Restart=always" "linux unit: restart"
has "$out" "RestartSec=5" "linux unit: restartsec"
has "$out" "Nice=10" "linux unit: nice"
has "$out" "NoNewPrivileges=yes" "linux unit: nnp"
has "$out" "StandardError=journal" "linux unit: journal"
has "$out" "ExecStart=$PYABS -I $REALW daemon" "linux unit: execstart"
has "$out" "Environment=TF_STATE=$TF_STATE" "linux unit: TF_STATE baked"
out2="$(env -u TF_STATE TF_WATCH_SVC_OS=linux python3 -I "$SV" print 2>&1)"
case "$out2" in *TF_STATE*) echo "FAIL: TF_STATE baked when unset"; exit 1;; *) ok;; esac
[ ! -e "$UNIT" ] && ok || { echo "FAIL: print wrote a file"; exit 1; }

# print macos
out="$(TF_WATCH_SVC_OS=darwin SVC print)"; rc=$?
eq "$rc" "0" "print macos rc"
has "$out" "com.tierflow.watchd" "plist label"
has "$out" "<key>KeepAlive</key>" "plist keepalive"
has "$out" "<key>RunAtLoad</key>" "plist runatload"
has "$out" "<key>ThrottleInterval</key>" "plist throttle"
has "$out" "<integer>10</integer>" "plist throttle 10"
has "$out" "$TF_STATE/watch/daemon.log" "plist log path"
has "$out" "<string>$REALW</string>" "plist tf-watch path"
if command -v plutil >/dev/null 2>&1; then
  TF_WATCH_SVC_OS=darwin python3 -I "$SV" print > "$WS/x.plist"; plutil -lint "$WS/x.plist" >/dev/null && ok || { echo "FAIL: plutil"; exit 1; }
fi

# install without --yes: no change
out="$(TF_WATCH_SVC_OS=linux SVC install)"; rc=$?
eq "$rc" "0" "install no --yes rc"
has "$out" "--yes" "install hints --yes"
[ ! -e "$UNIT" ] && [ ! -e "$MARK" ] && [ ! -e "$TF_WATCH_SVC_RUN" ] && ok || { echo "FAIL: install without --yes changed things"; exit 1; }
out="$(TF_WATCH_SVC_OS=linux SVC install --yes --dry-run)"; rc=$?
eq "$rc" "0" "dry-run rc"
[ ! -e "$UNIT" ] && ok || { echo "FAIL: dry-run wrote unit"; exit 1; }

# install --yes linux in sandbox
out="$(TF_WATCH_SVC_OS=linux SVC install --yes)"; rc=$?
eq "$rc" "0" "install linux rc"
[ -f "$UNIT" ] && ok || { echo "FAIL: unit not written: $out"; exit 1; }
[ -f "$MARK" ] && ok || { echo "FAIL: marker missing"; exit 1; }
has "$(cat "$UNIT")" "ExecStart=$PYABS -I $REALW daemon" "installed unit execstart"
has "$(cat "$TF_WATCH_SVC_RUN")" "daemon-reload" "recorded daemon-reload"
has "$(cat "$TF_WATCH_SVC_RUN")" "enable --now tf-watchd" "recorded enable --now"
cp "$UNIT" "$WS/unit.1"
# idempotent
out="$(TF_WATCH_SVC_OS=linux SVC install --yes)"; rc=$?
eq "$rc" "0" "second install rc"
cmp -s "$UNIT" "$WS/unit.1" && ok || { echo "FAIL: second install changed unit"; exit 1; }
[ -f "$MARK" ] && ok || { echo "FAIL: marker lost"; exit 1; }
# status
rc=0; out="$(TF_WATCH_SVC_OS=linux SVC status)" || rc=$?
eq "$rc" "0" "status installed rc"
has "$out" "installed" "status text"
# systemd-analyze verify
if command -v systemd-analyze >/dev/null 2>&1 && [ "$(uname -s)" = "Linux" ]; then
  va="$(XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}" systemd-analyze verify --user "$UNIT" 2>&1)"; vrc=$?
  va="$(printf "%s\n" "$va" | grep "tf-watchd" || true)"
  case "$va" in *"Failed to initialize"*|*"Failed to lookup"*) echo "skip: systemd-analyze has no user manager here";; *"Failed to"*|*"Unknown key"*|*"Unknown section"*|*"Invalid"*) echo "FAIL: systemd-analyze: $va"; exit 1;; *) ok;; esac
fi
# uninstall: removes unit + marker, keeps state
: > "$TF_STATE/watch/keepme"
out="$(TF_WATCH_SVC_OS=linux SVC uninstall --yes)"; rc=$?
eq "$rc" "0" "uninstall rc"
[ ! -e "$UNIT" ] && [ ! -e "$MARK" ] && ok || { echo "FAIL: uninstall left unit/marker"; exit 1; }
[ -f "$TF_STATE/watch/keepme" ] && ok || { echo "FAIL: uninstall removed state"; exit 1; }
has "$(cat "$TF_WATCH_SVC_RUN")" "disable --now tf-watchd" "recorded disable"
rc=0; out="$(TF_WATCH_SVC_OS=linux SVC status)" || rc=$?
eq "$rc" "3" "status not installed rc"

# macos install / uninstall
: > "$TF_WATCH_SVC_RUN"
out="$(TF_WATCH_SVC_OS=darwin SVC install --yes)"; rc=$?
eq "$rc" "0" "install macos rc"
[ -f "$PLIST" ] && ok || { echo "FAIL: plist not written: $out"; exit 1; }
has "$(cat "$TF_WATCH_SVC_RUN")" "bootstrap gui/$(id -u)" "recorded bootstrap"
[ -f "$MARK" ] && ok || { echo "FAIL: macos marker"; exit 1; }
out="$(TF_WATCH_SVC_OS=darwin SVC uninstall --yes)"; rc=$?
eq "$rc" "0" "uninstall macos rc"
[ ! -e "$PLIST" ] && [ ! -e "$MARK" ] && ok || { echo "FAIL: macos uninstall left files"; exit 1; }
has "$(cat "$TF_WATCH_SVC_RUN")" "bootout gui/$(id -u)" "recorded bootout"

# worktree guard
mkdir -p "$WS/wt/bin"
cp "$SV" "$WS/wt/bin/tf-watch-svc"; cp "$WS/bin/tf-watch" "$WS/wt/bin/tf-watch"
printf 'gitdir: /nonexistent\n' > "$WS/wt/.git"
rc=0; out="$(TF_WATCH_SVC_OS=linux python3 -I "$WS/wt/bin/tf-watch-svc" install --yes 2>&1)" || rc=$?
eq "$rc" "6" "worktree refused rc"
has "$out" "worktree" "worktree message"
[ ! -e "$UNIT" ] && ok || { echo "FAIL: worktree install wrote unit"; exit 1; }
rc=0; out="$(TF_WATCH_SVC_OS=linux python3 -I "$WS/wt/bin/tf-watch-svc" install --yes --force 2>&1)" || rc=$?
eq "$rc" "0" "worktree --force rc"
[ -f "$UNIT" ] && ok || { echo "FAIL: --force did not install"; exit 1; }
TF_WATCH_SVC_OS=linux SVC uninstall --yes >/dev/null

# usage
rc=0; SVC bogus >/dev/null || rc=$?
eq "$rc" "6" "usage rc"
# seams ignored without TF_TEST
rc=0; out="$(env -u TF_TEST TF_WATCH_SVC_OS=darwin python3 -I "$SV" print 2>&1)" || rc=$?
case "$out" in *com.tierflow.watchd*) [ "$(uname -s)" = "Darwin" ] && ok || { echo "FAIL: OS seam honoured without TF_TEST"; exit 1; };; *) ok;; esac

rm -rf "$WS"
if [ -n "$WS_OLD_STATE" ]; then export TF_STATE="$WS_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$WS_OLD_TEST" ]; then export TF_TEST="$WS_OLD_TEST"; else unset TF_TEST; fi
unset TF_WATCH_SVC_ROOT TF_WATCH_SVC_RUN
if [ -n "${WS_STANDALONE-}" ]; then echo "v19-watch-svc: $n checks passed"; fi
