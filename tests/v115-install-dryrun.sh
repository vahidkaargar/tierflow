#!/usr/bin/env bash
# TierFlow 1.15 owner install kit: dry run only, under --prefix in a temp dir. Never --apply, never sudo.
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
L="$D/lock"
W="$(mktemp -d)"
[ -n "${TFT-}" ] || trap 'rm -rf "$W"' EXIT
export PYTHONDONTWRITEBYTECODE=1
unset CLAUDECODE TF_STATE

n=0
ok() { n=$((n + 1)); }
fail() { echo "FAIL: $*"; exit 1; }
skip() { echo "SKIP: $*"; }
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1" | cut -d' ' -f1; else shasum -a 256 "$1" | cut -d' ' -f1; fi; }

[ -f "$L/install-lock.sh" ] || fail "lock/install-lock.sh missing"
bash -n "$L/install-lock.sh" || fail "install-lock.sh syntax"; ok
# Bash 3.2 (macOS): no associative arrays, mapfile, case-changing expansions, or &>> redirects
if grep -nE 'declare -A|local -A|mapfile|readarray|\$\{[A-Za-z_]+(,,|\^\^)\}|&>>' "$L/install-lock.sh"; then fail "bash 4 feature in install-lock.sh"; fi; ok

# ---- interpreter for the test (real, root-owned): Linux /usr/bin/python3, macOS Command Line Tools 3.9
OS=$(uname -s)
if [ "$OS" = "Darwin" ]; then
  PY=/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/bin/python3.9
  [ -x "$PY" ] || { skip "no Command Line Tools python3.9: v115 install dry run not run on this Mac"; exit 0; }
else
  PY=/usr/bin/python3
fi
[ -x "$PY" ] || fail "no $PY"

# ---- stub sources: the real kit files plus stand-ins for the B1/B2 files
S="$W/src"; mkdir -p "$S"
for f in install-lock.sh stamp.py sudoers.tierflow managed-tierflow.json; do cp "$L/$f" "$S/$f" || fail "missing lock/$f"; done
cp "$L/../plugins/tierflow/policy/hard.json" "$S/hard.json" || fail "missing plugins/tierflow/policy/hard.json"   # 1.21: the lock installs its own copy of the hard list
printf 'INSTALLED = False\nLOCK_ROOT = None\nPY = None\n' > "$S/tf_lock_hook.py"
printf 'LOCK_ROOT = None\n' > "$S/tf_lock_core.py"
printf 'x = 1\n' > "$S/tf_lock_ledger.py"
printf '#!@PY@ -IS\nINSTALLED = False\nLOCK_ROOT = None\nPY = None\n' > "$S/tf-lockctl"
FILES="tf_lock_hook.py tf_lock_core.py tf_lock_ledger.py tf-lockctl stamp.py sudoers.tierflow managed-tierflow.json hard.json"

P="$W/pfx"; mkdir -p "$P"
OUT="$W/out.txt"
bash "$L/install-lock.sh" --dry-run --prefix "$P" --src "$S" --owner nobody --python "$PY" > "$OUT" 2>&1
rc=$?
[ "$rc" -eq 0 ] || { cat "$OUT"; fail "dry run rc=$rc"; }; ok
grep -q "DRY RUN: nothing was changed" "$OUT" || fail "no dry-run banner"; ok

# ---- every step, in the right order
EXP="reset sudo timestamps|group check|path chains|choose the interpreter|stage the sources|fill the placeholders|visudo -cf on the filled|make folders|install the code|stamp INSTALLED|precompile|init the lock state|create the append-only logs|set the append-only flag|install sudoers|install the managed Claude Code drop-in"
GOT=$(grep '^STEP ' "$OUT" | sed 's/^STEP [0-9]* //')
prev=0; i=0
OLDIFS=$IFS; IFS='|'
for label in $EXP; do
  IFS=$OLDIFS
  i=$((i + 1))
  ln=$(printf '%s\n' "$GOT" | grep -n "^$label" | head -1 | cut -d: -f1)
  [ -n "$ln" ] || fail "step missing: $label"
  [ "$ln" -gt "$prev" ] || fail "step out of order: $label"
  prev=$ln
  IFS='|'
done
IFS=$OLDIFS
ok
# key commands appear, in order, in the printed command list
ORDER_RE='sudo -K;visudo -cf;install -d;stamp.py;compileall;tf-lockctl init;(chattr|chflags);visudo -c$;50-tierflow.json'
last=0
OLDIFS=$IFS; IFS=';'
for pat in $ORDER_RE; do
  IFS=$OLDIFS
  ln=$(grep -nE "^\+ .*$pat|^\+ ${pat}" "$OUT" | awk -F: -v l="$last" '$1 > l {print $1; exit}')
  [ -n "$ln" ] || fail "command not printed in order: $pat"
  last=$ln
  IFS=';'
done
IFS=$OLDIFS
ok

# ---- every file sha256 is listed and right; the manifest line exists
for f in $FILES; do
  h=$(sha "$S/$f")
  grep -q "SHA256 $h  $f\$" "$OUT" || fail "sha256 of $f not listed"
done; ok
grep -qE "MANIFEST sha256 [0-9a-f]{64}" "$OUT" || fail "no MANIFEST line"; ok
for f in sudoers.filled managed.filled; do
  h=$(sha "$P/stage/$f")
  grep -q "SHA256 $h  $f\$" "$OUT" || fail "sha256 of $f not listed"
done; ok

# ---- placeholders filled
if grep -E '@[A-Z]+@' "$P/stage/sudoers.filled" "$P/stage/managed.filled"; then fail "placeholder left"; fi; ok
grep -qx "Defaults:nobody timestamp_timeout=0" "$P/stage/sudoers.filled" || fail "OWNER not filled in sudoers"; ok
grep -q "^Defaults!TF_LOCKCTL timestamp_timeout=0" "$P/stage/sudoers.filled" || fail "TF_LOCKCTL default missing"; ok
if grep -v "^#" "$P/stage/sudoers.filled" | grep -qi "NOPASSWD"; then fail "NOPASSWD in sudoers"; fi; ok
REALPY=$("$PY" -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$PY")

# ---- the managed json: parses, exec form, onFailure block, filled interpreter
"$PY" -I - "$P/stage/managed.filled" "$REALPY" <<'EOF' || fail "managed json check"
import json, sys
d = json.load(open(sys.argv[1]))
m = d["hooks"]["PreToolUse"][0]
assert m["onFailure"] == "block", m
h = m["hooks"][0]
assert h["type"] == "command"
assert h["command"] == sys.argv[2], h["command"]
assert " " not in h["command"] and isinstance(h["args"], list)
assert h["args"][0] == "-IS" and h["args"][1] == "/usr/local/libexec/tierflow/tf_lock_hook.py", h["args"]
assert h["timeout"] == 5
for k in ("LD_PRELOAD", "LD_AUDIT", "DYLD_INSERT_LIBRARIES", "PYTHONPATH", "PYTHONHOME", "PYTHONSTARTUP"):
    assert d["env"][k] == "", k
EOF
ok
# the template itself also parses with the placeholder as the command
"$PY" -I -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["hooks"]["PreToolUse"][0]["hooks"][0]["command"]=="@PY@"' "$L/managed-tierflow.json" || fail "template shape"; ok

# ---- visudo -cf on the generated sudoers (needs a visudo that runs without root)
if command -v visudo >/dev/null 2>&1; then
  printf 'Defaults !lecture\n' > "$W/probe.sudoers"
  if visudo -cf "$W/probe.sudoers" >/dev/null 2>&1; then
    visudo -cf "$P/stage/sudoers.filled" >/dev/null 2>&1 || { visudo -cf "$P/stage/sudoers.filled"; fail "visudo -cf rejects sudoers.filled"; }
    ok
  else
    skip "visudo -cf cannot run without root here"
  fi
else
  skip "no visudo"
fi

# ---- nothing outside the prefix, nothing installed under it (dry run)
[ ! -e "$P/usr" ] && [ ! -e "$P/var" ] && [ ! -e "$P/etc" ] || fail "dry run wrote install paths"; ok
if grep -nE '^\+ .*(/home/|/Users/)' "$OUT"; then fail "personal path in output"; fi; ok

# ---- refusals
bash "$L/install-lock.sh" --apply --prefix "$P" --src "$S" > "$W/r1.txt" 2>&1; [ $? -eq 3 ] || fail "apply with --prefix not refused"; ok
bash "$L/install-lock.sh" --apply --manifest 00 --src "$S" --owner nobody > "$W/r2.txt" 2>&1; [ $? -eq 3 ] || fail "--owner with apply not refused"; ok
if [ "$(id -u)" -ne 0 ]; then
  bash "$L/install-lock.sh" --apply --manifest 00 > "$W/r3.txt" 2>&1; [ $? -eq 3 ] || fail "apply as non-root not refused"
  grep -q "run as root" "$W/r3.txt" || fail "no root message"; ok
  bash "$L/install-lock.sh" --uninstall > "$W/r4.txt" 2>&1; [ $? -eq 3 ] || fail "uninstall as non-root not refused"; ok
else
  skip "running as root: non-root refusal not tested"
fi
bash "$L/install-lock.sh" --apply > "$W/r5.txt" 2>&1; [ $? -eq 3 ] || fail "apply without manifest not refused"; ok
mkdir -p "$W/src2"; cp "$S"/* "$W/src2/"; rm "$W/src2/tf-lockctl"
bash "$L/install-lock.sh" --dry-run --prefix "$W/pfx2" --src "$W/src2" --owner nobody --python "$PY" > "$W/r6.txt" 2>&1; rc=$?
[ "$rc" -ne 0 ] || fail "missing source file not refused"; ok
mkdir -p "$W/pfx3"
bash "$L/install-lock.sh" --dry-run --prefix "$W/pfx3" --src "$S" --owner nobody --python /nonexistent/python3 > "$W/r7.txt" 2>&1; [ $? -eq 3 ] || fail "bad interpreter not refused"; ok
# a user-writable interpreter path chain is refused
mkdir -p "$W/bin"; ln -s "$REALPY" "$W/bin/python3"
bash "$L/install-lock.sh" --dry-run --prefix "$W/pfx3" --src "$S" --owner nobody --python "$W/bin/python3" > "$W/r8.txt" 2>&1; rc=$?
# the symlink resolves to the real root-owned binary, so this one is allowed; a copy in a user dir is not
cp "$REALPY" "$W/bin/py-copy" 2>/dev/null && chmod +x "$W/bin/py-copy"
if [ -x "$W/bin/py-copy" ]; then
  bash "$L/install-lock.sh" --dry-run --prefix "$W/pfx3" --src "$S" --owner nobody --python "$W/bin/py-copy" > "$W/r9.txt" 2>&1; [ $? -eq 3 ] || fail "user-owned interpreter not refused"
  grep -q "not root-owned\|writable" "$W/r9.txt" || fail "no chain message"; ok
fi
if [ "$OS" = "Darwin" ]; then
  bash "$L/install-lock.sh" --dry-run --prefix "$W/pfx3" --src "$S" --owner nobody --python /usr/bin/python3 > "$W/r10.txt" 2>&1; [ $? -eq 3 ] || fail "macOS shim not refused"
  grep -q "shim" "$W/r10.txt" || fail "no shim message"; ok
  grep -q "Touch ID" "$OUT" || fail "no Touch ID advice on macOS"; ok
else
  grep -q "Touch ID" "$L/install-lock.sh" || fail "Touch ID advice text missing from script"; ok
fi
# owner in a root-equivalent group is refused (only when the current user is in one)
for g in lxd libvirt docker; do
  if id -Gn | tr ' ' '\n' | grep -qx "$g"; then
    bash "$L/install-lock.sh" --dry-run --prefix "$W/pfx3" --src "$S" --owner "$(id -un)" --python "$PY" > "$W/r11.txt" 2>&1; [ $? -eq 3 ] || fail "group $g not refused"; ok
  fi
done

# ---- uninstall dry run: order
bash "$L/install-lock.sh" --uninstall --dry-run --prefix "$P" --owner nobody > "$W/u.txt" 2>&1 || { cat "$W/u.txt"; fail "uninstall dry run"; }
UEXP="remove managed drop-in|remove sudoers file|clear append-only flags|archive the lock root|remove the installed code"
prev=0
OLDIFS=$IFS; IFS='|'
for label in $UEXP; do
  IFS=$OLDIFS
  ln=$(grep -n "^STEP [0-9]* $label" "$W/u.txt" | head -1 | cut -d: -f1)
  [ -n "$ln" ] && [ "$ln" -gt "$prev" ] || fail "uninstall step missing or out of order: $label"
  prev=$ln
  IFS='|'
done
IFS=$OLDIFS
ok

# ---- stamp.py on temp copies (no root needed)
X="$W/lx"; mkdir -p "$X"; cp "$S/tf_lock_hook.py" "$S/tf_lock_core.py" "$S/tf_lock_ledger.py" "$S/tf-lockctl" "$S/hard.json" "$X/"
"$PY" -IS "$L/stamp.py" "$X" /var/lib/tierflow/lock "$REALPY" > "$W/st.txt" 2>&1 || { cat "$W/st.txt"; fail "stamp.py"; }
grep -qx 'INSTALLED = True' "$X/tf_lock_hook.py" || fail "INSTALLED not stamped"
grep -qx 'LOCK_ROOT = "/var/lib/tierflow/lock"' "$X/tf_lock_hook.py" || fail "LOCK_ROOT not stamped"
grep -qx "PY = \"$REALPY\"" "$X/tf-lockctl" || fail "PY not stamped"
[ "$(head -1 "$X/tf-lockctl")" = "#!$REALPY -IS" ] || fail "shebang not stamped"
ok
cp "$X/tf-lockctl" "$W/before"; "$PY" -IS "$L/stamp.py" "$X" /var/lib/tierflow/lock "$REALPY" >/dev/null 2>&1 || fail "stamp not idempotent"; cmp -s "$W/before" "$X/tf-lockctl" || fail "stamp changed a stamped file"; ok
grep -q "checked hard.json" "$W/st.txt" || fail "stamp did not check hard.json"; ok
cp "$X/hard.json" "$W/hard.keep"
printf '{"classes": {}}' > "$X/hard.json"; "$PY" -IS "$L/stamp.py" "$X" /var/lib/tierflow/lock "$REALPY" >/dev/null 2>&1 && fail "stamp accepted an empty hard.json"; ok
printf 'not json' > "$X/hard.json"; "$PY" -IS "$L/stamp.py" "$X" /var/lib/tierflow/lock "$REALPY" >/dev/null 2>&1 && fail "stamp accepted a damaged hard.json"; ok
rm "$X/hard.json"; ln -s "$W/hard.keep" "$X/hard.json"; "$PY" -IS "$L/stamp.py" "$X" /var/lib/tierflow/lock "$REALPY" >/dev/null 2>&1 && fail "stamp accepted a symlinked hard.json"; ok
rm "$X/hard.json"; cp "$W/hard.keep" "$X/hard.json"
grep -q 'install .*tf_lock_core.py.* .*hard.json' "$OUT" || fail "hard.json is not installed next to the core"; ok
printf 'nothing\n' > "$X/tf_lock_hook.py"
"$PY" -IS "$L/stamp.py" "$X" /var/lib/tierflow/lock "$REALPY" >/dev/null 2>&1 && fail "stamp accepted a hook without INSTALLED"; ok
"$PY" -IS "$L/stamp.py" "$X" "/var/lib/x y" "$REALPY" >/dev/null 2>&1 && fail "stamp accepted an unsafe path"; ok

echo "v115-install-dryrun: $n checks ok"
