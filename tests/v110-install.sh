# TierFlow 1.10 installer checks. Runs standalone (bash tests/v110-install.sh) or sourced by tests/v110.sh.
# Only sandbox HOMEs are used. A fake claude and curl on PATH log their argv. The real installer never touches the real HOME.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  VI_STANDALONE=1
fi
VI_OLD_STATE="${TF_STATE-}"; VI_OLD_TEST="${TF_TEST-}"; VI_OLD_HOME="${TF_HOME-}"; VI_OLD_BIN="${TF_BIN-}"
unset TF_STATE TF_TEST TF_HOME TF_BIN
VW="$(mktemp -d)"
PYDIR="$(dirname "$(command -v python3)")"
SYSPATH="$PYDIR:/usr/bin:/bin"
FB="$VW/fakebin"; mkdir -p "$FB"
CLOG="$VW/claude.log"; NLOG="$VW/net.log"; SLOG="$VW/svc.log"
printf '#!/bin/sh\necho "$@" >> "$CLOG"\nexit 0\n' > "$FB/claude"
printf '#!/bin/sh\necho "$@" >> "$NLOG"\nexit 1\n' > "$FB/curl"
chmod +x "$FB/claude" "$FB/curl"
: > "$CLOG"; : > "$NLOG"; : > "$SLOG"

# fake kit: stub commands, the real tf-setup and perms template, a hooks.json with both entry points
K="$VW/kit"; KB="$K/plugins/tierflow/bin"; mkdir -p "$KB" "$K/plugins/tierflow/hooks" "$K/.claude-plugin"
for c in tf-route tf-mission tf-launch tf-cloud tf-bridge tf-coord tf-budget tf-metrics tf-tune tf-doctor tf-jade tf-watch tf-watch-triage tf-watch-advise tf tf-stop tf-events tf-watch-guard tf-watch-flake tf-supervisor tf-switch tf-land tf-arbiter tf-arbiter-mcp tf-ladder tf-decisions tf-registry tf-shadow tf-lease tf-undo tf-voice tf-walk tf-units tf-fleet tf-collect tf-page tf-health tf-envelope tf-wallet tf-fable tf-accept tf-inventory tf-classify tf-takeover tf-improve tf-iface; do
  printf '#!/bin/sh\nexit 0\n' > "$KB/$c"
done
printf '#!/bin/sh\necho "$@ state=$TF_STATE" >> "$SLOG"\nexit 0\n' > "$KB/tf-watch-svc"
cp "$D/plugins/tierflow/bin/tf-setup" "$KB/tf-setup"
cp "$D/plugins/tierflow/bin/apply-perms.template.sh" "$KB/apply-perms.template.sh"
cat > "$K/plugins/tierflow/hooks/hooks.json" <<'EOF'
{"hooks":{
 "PreToolUse":[
  {"matcher":"Edit|Write|Bash","hooks":[{"type":"command","command":"f=\"${CLAUDE_PLUGIN_ROOT}/hooks/tf-hook.py\"; python3 \"$f\" pre-tool"}]},
  {"matcher":"*","hooks":[{"type":"command","command":"f=\"${CLAUDE_PLUGIN_ROOT}/hooks/tf-pulse.py\"; python3 \"$f\" pre"}]}],
 "SessionStart":[{"hooks":[{"type":"command","command":"f=\"${CLAUDE_PLUGIN_ROOT}/hooks/tf-hook.py\"; python3 \"$f\" session-start"},
                           {"type":"command","command":"f=\"${CLAUDE_PLUGIN_ROOT}/hooks/tf-pulse.py\"; python3 \"$f\" session-start"}]}],
 "UserPromptSubmit":[{"hooks":[{"type":"command","command":"f=\"${CLAUDE_PLUGIN_ROOT}/hooks/tf-hook.py\"; python3 \"$f\" user-prompt"}]}]}}
EOF
echo '{}' > "$K/.claude-plugin/marketplace.json"; echo readme > "$K/README.md"; echo lic > "$K/LICENSE"
# the fake kit's installer links tf and tierflow even before the real CMDS line lists them
python3 -I - "$D/install.sh" "$K/install.sh" <<'PY'
import sys
s = open(sys.argv[1]).read()
s = s.replace("tf-watch-advise)", "tf-watch-advise tf tierflow)", 1)
open(sys.argv[2], "w").write(s)
PY
chmod +x "$K/install.sh"

# run an installer as a sandbox user. $1 = installer script, $2 = HOME, rest = args. Extra env via VI_ENV (array).
VI_ENV=(TF_BATTERY=no)
INST(){
  local script="$1" h="$2"; shift 2
  env -i HOME="$h" PATH="$FB:$SYSPATH" CLOG="$CLOG" NLOG="$NLOG" SLOG="$SLOG" TF_TEST=1 "${VI_ENV[@]}" bash "$script" "$@" 2>&1
}
SNAP(){ ( cd "$1" && { find . -path ./Library -prune -o -print | LC_ALL=C sort; find . -path ./Library -prune -o -type f -exec cksum {} + | LC_ALL=C sort; find . -path ./Library -prune -o -type l -exec readlink {} \; ; } ); }  # macOS system python caches stdlib .pyc under ~/Library/Caches on first run
NH(){ local d; d="$(mktemp -d "$VW/home.XXXXXX")"; echo "$d"; }

# 1. dry-run uninstall: no claude call, home unchanged
H="$(NH)"; mkdir -p "$H/.local/bin" "$H/.local/share/tierflow"; ln -s "$H/.local/share/tierflow/x" "$H/.local/bin/tf-route"
b="$(SNAP "$H")"; : > "$CLOG"
rc=0; out="$(INST "$D/install.sh" "$H" --dry-run --uninstall)" || rc=$?
eq "$rc" "0" "dry uninstall rc"
eq "$(cat "$CLOG")" "" "dry uninstall: claude never called"
eq "$(SNAP "$H")" "$b" "dry uninstall: HOME byte-identical"
has "$out" "dry-run" "dry uninstall says dry-run"

# 2. dry-run migrate-vk (install path): no claude call, no copy, home unchanged
H="$(NH)"; mkdir -p "$H/.claude/vk/missions/m1"; echo x > "$H/.claude/vk/missions/m1/f"
b="$(SNAP "$H")"; : > "$CLOG"
rc=0; out="$(INST "$D/install.sh" "$H" --dry-run --migrate-vk --yes)" || rc=$?
eq "$rc" "0" "dry migrate rc"
eq "$(cat "$CLOG")" "" "dry migrate: claude never called"
eq "$(SNAP "$H")" "$b" "dry migrate: HOME byte-identical"
has "$out" "vk@vk-kit" "dry migrate prints the old-plugin removal"
[ ! -e "$H/.claude/tierflow/missions" ] && ok || { echo "FAIL: dry migrate copied missions"; exit 1; }
eq "$(printf '%s\n' "$out" | tail -n 1 | cut -c1-5)" "bash " "dry install last line is the owner command"

# 3. dry-run curl path: script on stdin, nothing downloaded, no claude call
H="$(NH)"; mkdir -p "$VW/empty"; b="$(SNAP "$H")"; : > "$CLOG"; : > "$NLOG"
rc=0; out="$(cd "$VW/empty" && env -i HOME="$H" PATH="$FB:$SYSPATH" CLOG="$CLOG" NLOG="$NLOG" bash -s -- --yes --dry-run < "$D/install.sh" 2>&1)" || rc=$?
eq "$rc" "0" "dry curl rc"
eq "$(cat "$NLOG")" "" "dry curl: no download"
eq "$(cat "$CLOG")" "" "dry curl: claude never called"
eq "$(SNAP "$H")" "$b" "dry curl: HOME byte-identical"
has "$out" "dry-run: fetch" "dry curl prints the fetch"
[ ! -e "$H/.claude/settings.json" ] && ok || { echo "FAIL: settings written"; exit 1; }

# 4. real install into a sandbox: links, links to state, plugin calls, perms line last
H="$(NH)"; : > "$CLOG"; : > "$SLOG"; VI_ENV=(TF_BATTERY=no)
rc=0; out="$(INST "$K/install.sh" "$H" --yes)" || rc=$?
eq "$rc" "0" "install rc"
[ -L "$H/.local/bin/tf" ] && [ -L "$H/.local/bin/tierflow" ] && ok || { echo "FAIL: tf or tierflow link missing: $out"; exit 1; }
eq "$(readlink "$H/.tierflow")" "$H/.claude/tierflow" "~/.tierflow points at the state folder"
has "$(cat "$CLOG")" "plugin install tierflow@tierflow-kit" "plugin install call"
[ ! -e "$H/.claude/settings.json" ] && ok || { echo "FAIL: installer wrote settings.json"; exit 1; }
[ -f "$H/.claude/tierflow/apply-perms.sh" ] && ok || { echo "FAIL: apply-perms.sh not written"; exit 1; }
eq "$(printf '%s\n' "$out" | tail -n 1)" 'bash ~/.claude/tierflow/apply-perms.sh' "last line is exactly the owner command"
eq "$(printf '%s\n' "$out" | grep -c '^bash ')" "1" "exactly one owner command line"
has "$(cat "$SLOG")" "install --yes state=$H/.claude/tierflow" "service installed by default off battery"
[ -f "$H/.claude/tierflow/.tf-real" ] && ok || { echo "FAIL: install did not write .tf-real"; exit 1; }
eq "$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["role"])' "$H/.claude/tierflow/machine.json")" "worker" "machine.json role off battery"
has "$(ls "$H/.local/bin")" "tf-switch" "new commands are linked"
# hooks stay by default
has "$(cat "$H/.local/share/tierflow/plugins/tierflow/hooks/hooks.json")" "tf-pulse.py" "hooks.json copied"
# idempotent re-run
rc=0; out="$(INST "$K/install.sh" "$H" --yes)" || rc=$?
eq "$rc" "0" "re-install rc"
eq "$(readlink "$H/.tierflow")" "$H/.claude/tierflow" "re-install keeps the state link"

# 5. --no-hooks drops tf-hook.py only
H="$(NH)"; VI_ENV=(TF_BATTERY=no)
rc=0; out="$(INST "$K/install.sh" "$H" --yes --no-hooks)" || rc=$?
eq "$rc" "0" "no-hooks rc"
HJ="$H/.local/share/tierflow/plugins/tierflow/hooks/hooks.json"
[ -f "$HJ" ] && ok || { echo "FAIL: hooks.json deleted by --no-hooks"; exit 1; }
hj="$(cat "$HJ")"
has "$hj" "tf-pulse.py" "no-hooks keeps tf-pulse entries"
case "$hj" in *tf-hook.py*) echo "FAIL: tf-hook.py entry survived --no-hooks"; exit 1;; *) ok;; esac
eq "$(python3 -I -c 'import json,sys;d=json.load(open(sys.argv[1]))["hooks"];print(sorted(d))' "$HJ")" "['PreToolUse', 'SessionStart']" "no-hooks events left"
# only tf-hook.py entries present: file goes away (old behaviour)
K2="$VW/kit2"; cp -R "$K" "$K2"
printf '%s' '{"hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"python3 tf-hook.py pre-tool"}]}]}}' > "$K2/plugins/tierflow/hooks/hooks.json"
H="$(NH)"; rc=0; out="$(INST "$K2/install.sh" "$H" --yes --no-hooks)" || rc=$?
eq "$rc" "0" "no-hooks all-legacy rc"
[ ! -e "$H/.local/share/tierflow/plugins/tierflow/hooks/hooks.json" ] && ok || { echo "FAIL: empty hooks.json kept"; exit 1; }

# 6. services: laptop skips, --services forces, --no-services skips
H="$(NH)"; : > "$SLOG"; VI_ENV=(TF_BATTERY=yes)
out="$(INST "$K/install.sh" "$H" --yes)"
eq "$(cat "$SLOG")" "" "battery: no service"
eq "$(python3 -I -c 'import json,sys;print("services" in json.load(open(sys.argv[1])))' "$H/.claude/tierflow/machine.json")" "False" "no services key without --services"
eq "$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["role"])' "$H/.claude/tierflow/machine.json")" "laptop" "machine.json role on battery"
has "$out" "--services" "battery: opt-in hint"
H="$(NH)"; : > "$SLOG"; out="$(INST "$K/install.sh" "$H" --yes --services)"
has "$(cat "$SLOG")" "install --yes" "--services forces on"
eq "$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1])).get("services"))' "$H/.claude/tierflow/machine.json")" "True" "--services writes services:true to machine.json"
eq "$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["role"])' "$H/.claude/tierflow/machine.json")" "laptop" "--services keeps the laptop role"
H="$(NH)"; : > "$SLOG"; VI_ENV=(TF_BATTERY=no); out="$(INST "$K/install.sh" "$H" --yes --no-services)"
eq "$(cat "$SLOG")" "" "--no-services skips"

# 7. foreign tf is kept, tierflow is linked, message says use tierflow
H="$(NH)"; VI_ENV=(TF_BATTERY=no); mkdir -p "$VW/other"; printf '#!/bin/sh\necho foreign\n' > "$VW/other/tf"; chmod +x "$VW/other/tf"
out="$(env -i HOME="$H" PATH="$VW/other:$FB:$SYSPATH" CLOG="$CLOG" NLOG="$NLOG" SLOG="$SLOG" TF_TEST=1 TF_BATTERY=no bash "$K/install.sh" --yes 2>&1)"
[ ! -e "$H/.local/bin/tf" ] && ok || { echo "FAIL: foreign tf on PATH got linked over"; exit 1; }
[ -L "$H/.local/bin/tierflow" ] && ok || { echo "FAIL: tierflow not linked"; exit 1; }
has "$out" "Use \`tierflow\` instead" "foreign tf message"
H="$(NH)"; mkdir -p "$H/.local/bin"; printf 'mine' > "$H/.local/bin/tf"
out="$(INST "$K/install.sh" "$H" --yes)"
eq "$(cat "$H/.local/bin/tf")" "mine" "existing tf file not overwritten"
[ -L "$H/.local/bin/tierflow" ] && ok || { echo "FAIL: tierflow not linked beside foreign tf"; exit 1; }
# uninstall keeps a foreign tf and a foreign symlink
ln -s /bin/sh "$H/.local/bin/tf-route" 2>/dev/null || true
out="$(INST "$K/install.sh" "$H" --uninstall)"
eq "$(cat "$H/.local/bin/tf")" "mine" "uninstall keeps foreign tf"
[ ! -e "$H/.local/bin/tierflow" ] && [ ! -L "$H/.local/bin/tierflow" ] && ok || { echo "FAIL: uninstall left our tierflow link"; exit 1; }

# 8. existing ~/.tierflow is left alone
H="$(NH)"; mkdir -p "$H/.tierflow"; echo keep > "$H/.tierflow/f"; VI_ENV=(TF_BATTERY=no)
out="$(INST "$K/install.sh" "$H" --yes)"
eq "$(cat "$H/.tierflow/f")" "keep" "existing ~/.tierflow kept"
[ ! -L "$H/.tierflow" ] && [ ! -e "$H/.tierflow/tierflow" ] && ok || { echo "FAIL: touched existing ~/.tierflow"; exit 1; }

# 9. migrate-vk, real run: old plugin removal goes through claude
H="$(NH)"; mkdir -p "$H/.claude/vk/missions/m1"; echo x > "$H/.claude/vk/missions/m1/f"; : > "$CLOG"
out="$(INST "$K/install.sh" "$H" --yes --migrate-vk)"
has "$(cat "$CLOG")" "plugin uninstall vk@vk-kit" "migrate calls claude uninstall"
[ -f "$H/.claude/tierflow/missions/m1/f" ] && ok || { echo "FAIL: missions not copied"; exit 1; }

# 10. perms rules
PJ="$H/.claude/tierflow/permissions.json"
pr="$(python3 -I -c 'import json,sys;print("\n".join(json.load(open(sys.argv[1]))["permissions"]["allow"]))' "$PJ")"
for r in "Bash(tf status:*)" "Bash(tf now:*)" "Bash(tf-events:*)" "Bash(tf-watch-guard scan)" "Bash(tf-stop --status)"; do has "$pr" "$r" "perms rule $r"; done
case "$pr" in *resume*|*"tf-stop:*"*|*"tf-watch-guard scan:*"*) echo "FAIL: perms allow a dangerous command"; exit 1;; *) ok;; esac

# 11. apply-perms: allow rules, statusLine only when absent, backup and restore
AP="$H/.claude/tierflow/apply-perms.sh"
H2="$(NH)"; mkdir -p "$H2/.claude"; printf '%s' '{"model":"x","permissions":{"allow":["Bash(ls)"]}}' > "$H2/.claude/settings.json"
orig="$(cat "$H2/.claude/settings.json")"
out="$(env -i HOME="$H2" PATH="$SYSPATH" TF_STATE="$H/.claude/tierflow" bash "$AP" 2>&1)"
chk(){ python3 -I -c "import json,sys;d=json.load(open(sys.argv[1]));$2" "$1"; }
eq "$(chk "$H2/.claude/settings.json" 'print(d["statusLine"]["type"], d["statusLine"]["command"])')" "command tierflow status --line" "statusLine added when absent"
eq "$(chk "$H2/.claude/settings.json" 'print("Bash(ls)" in d["permissions"]["allow"] and "Bash(tf status:*)" in d["permissions"]["allow"])')" "True" "allow rules merged, old kept"
eq "$(chk "$H2/.claude/settings.json" 'print(d["model"])')" "x" "other settings kept"
eq "$(cat "$(ls -1 "$H2"/.claude/settings.json.bak-tierflow-perms-* | sort | tail -n 1)")" "$orig" "backup is the original"
case "$pr" in *"tf-lease once"*) echo "FAIL: perms allow tf-lease once (runs any command)"; exit 1;; *) ok;; esac
case "$pr" in *"tf-lease claim"*) ok;; *) echo "FAIL: tf-lease claim should stay allowed"; exit 1;; esac
out="$(env -i HOME="$H2" PATH="$SYSPATH" TF_STATE="$H/.claude/tierflow" bash "$AP" 2>&1)"
has "$out" "nothing to add" "second run adds nothing"
sleep 1
eq "$(ls -1 "$H2"/.claude/settings.json.bak-tierflow-perms-* | wc -l | tr -d ' ')" "2" "every apply makes a new timestamped backup"
env -i HOME="$H2" PATH="$SYSPATH" TF_STATE="$H/.claude/tierflow" bash "$AP" --restore >/dev/null 2>&1
eq "$(cat "$H2/.claude/settings.json")" "$(cat "$(ls -1 "$H2"/.claude/settings.json.bak-tierflow-perms-* | sort | tail -n 1)")" "--restore uses the newest backup"
H3="$(NH)"; mkdir -p "$H3/.claude"; printf '%s' '{"statusLine":{"type":"command","command":"my-line"}}' > "$H3/.claude/settings.json"
env -i HOME="$H3" PATH="$SYSPATH" TF_STATE="$H/.claude/tierflow" bash "$AP" >/dev/null 2>&1
eq "$(chk "$H3/.claude/settings.json" 'print(d["statusLine"]["command"])')" "my-line" "existing statusLine kept"
eq "$(chk "$H3/.claude/settings.json" 'print(any("resume" in x for x in d["permissions"]["allow"]))')" "False" "resume never allowed"

# 12. static: no unguarded claude call in the installer (every one goes through run/runq or a DRY guard)
bad="$(grep -n '"\$CLAUDE" plugin' "$D/install.sh" | grep -v 'run "\$CLAUDE"\|runq "\$CLAUDE"\|claude_out()' || true)"
eq "$bad" "" "no bare claude call outside run/runq"

rm -rf "$VW"
if [ -n "$VI_OLD_STATE" ]; then export TF_STATE="$VI_OLD_STATE"; fi
if [ -n "$VI_OLD_TEST" ]; then export TF_TEST="$VI_OLD_TEST"; fi
if [ -n "$VI_OLD_HOME" ]; then export TF_HOME="$VI_OLD_HOME"; fi
if [ -n "$VI_OLD_BIN" ]; then export TF_BIN="$VI_OLD_BIN"; fi
unset VI_ENV
if [ -n "${VI_STANDALONE-}" ]; then echo "v110-install: $n checks passed"; fi
