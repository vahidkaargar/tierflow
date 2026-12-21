#!/bin/bash
# TierFlow 1.15 real lock: owner install kit. Owner-run only, from an owner terminal:
#   sudo bash lock/install-lock.sh                      dry run (default): prints every command and every sha256
#   sudo bash lock/install-lock.sh --apply --manifest H  do it; H is the MANIFEST hash the dry run printed
#   sudo bash lock/install-lock.sh --uninstall           undo it
# Test flags (dry run only): --prefix DIR  --src DIR  --owner NAME  --python PATH
# Bash 3.2 compatible (macOS). Contract: docs/specs/2026-12-19-tierflow-1.15-real-lock.md
set -eu
umask 022

MODE=dry-run
DRYFLAG=0
UNINST=0
PREFIX=""
SRC=""
OWNER_ARG=""
PY_ARG=""
MANIFEST_ARG=""
STEPN=0

die() { echo "REFUSE: $*" >&2; exit 3; }
usage() { echo "usage: install-lock.sh [--dry-run|--apply --manifest HASH|--uninstall] [--prefix DIR --src DIR --owner NAME --python PATH]" >&2; exit 2; }

while [ $# -gt 0 ]; do
  case "$1" in
    --dry-run) DRYFLAG=1 ;;
    --apply) MODE=apply ;;
    --uninstall) UNINST=1 ;;
    --prefix) [ $# -ge 2 ] || usage; PREFIX=$2; shift ;;
    --src) [ $# -ge 2 ] || usage; SRC=$2; shift ;;
    --owner) [ $# -ge 2 ] || usage; OWNER_ARG=$2; shift ;;
    --python) [ $# -ge 2 ] || usage; PY_ARG=$2; shift ;;
    --manifest) [ $# -ge 2 ] || usage; MANIFEST_ARG=$2; shift ;;
    *) usage ;;
  esac
  shift
done

if [ "$UNINST" = "1" ] && [ "$MODE" = "apply" ]; then die "--apply and --uninstall together"; fi
if [ "$UNINST" = "1" ] && [ "$DRYFLAG" = "0" ]; then MODE=uninstall; fi
if [ "$DRYFLAG" = "1" ] && [ "$MODE" = "apply" ]; then die "--dry-run and --apply together"; fi
if [ -n "$PREFIX" ] && [ "$MODE" != "dry-run" ] && ! { [ "$UNINST" = "1" ] && [ "$DRYFLAG" = "1" ]; }; then die "--prefix is for dry-run tests only"; fi
if [ -n "$OWNER_ARG" ] && [ "$MODE" != "dry-run" ]; then die "--owner is for dry-run tests only (the owner is SUDO_USER)"; fi
if [ -n "$PREFIX" ]; then
  case "$PREFIX" in /*) ;; *) die "--prefix must be an absolute path" ;; esac
  [ -d "$PREFIX" ] || die "--prefix directory does not exist: $PREFIX"
fi
if [ "$MODE" = "apply" ] && [ -n "$PY_ARG" ]; then die "--python is for dry-run tests only (--apply uses the fixed interpreter)"; fi
if [ "$MODE" = "apply" ] && [ -n "$SRC" ]; then die "--src is for dry-run tests only (--apply uses the folder this script is in)"; fi
if [ "$MODE" = "apply" ] && [ -z "$MANIFEST_ARG" ]; then die "--apply needs --manifest HASH from the dry run"; fi

# ---------------------------------------------------------------------------------------------- os and paths
OS=$(uname -s)
LIBEXEC=/usr/local/libexec/tierflow
case "$OS" in
  Linux)
    LOCKROOT=/var/lib/tierflow/lock; GROUP=root
    MANAGED_DIR=/etc/claude-code/managed-settings.d; MANAGED_PARENT=/etc/claude-code
    SUDOERS=/etc/sudoers.d/tierflow; SUDOERS_MAIN=/etc/sudoers
    ARCH_DIR=/var/backups; ARCH_BASE=tierflow-lock
    ;;
  Darwin)
    LOCKROOT=/var/db/tierflow/lock; GROUP=wheel
    MANAGED_DIR="/Library/Application Support/ClaudeCode/managed-settings.d"; MANAGED_PARENT="/Library/Application Support/ClaudeCode"
    SUDOERS=/private/etc/sudoers.d/tierflow; SUDOERS_MAIN=/etc/sudoers
    ARCH_DIR=/var/db; ARCH_BASE=tierflow-backup
    ;;
  *) die "unsupported OS: $OS (Linux and macOS only)" ;;
esac

pp() { printf '%s%s' "$PREFIX" "$1"; }          # destination path under the optional test prefix
D_LIBEXEC=$(pp "$LIBEXEC"); D_LOCKROOT=$(pp "$LOCKROOT"); D_MANAGED_DIR=$(pp "$MANAGED_DIR")
D_MANAGED_PARENT=$(pp "$MANAGED_PARENT"); D_SUDOERS=$(pp "$SUDOERS")
D_LOCKPARENT=$(pp "$(dirname "$LOCKROOT")")

emit() { printf '+'; for a in "$@"; do printf ' %q' "$a"; done; printf '\n'; }
run() { emit "$@"; if [ "$MODE" != "dry-run" ]; then "$@"; fi; }
step() { STEPN=$((STEPN + 1)); printf '\nSTEP %02d %s\n' "$STEPN" "$*"; }
note() { echo "  note: $*"; }

if command -v sha256sum >/dev/null 2>&1; then
  sha() { sha256sum "$1" | cut -d' ' -f1; }
else
  sha() { shasum -a 256 "$1" | cut -d' ' -f1; }
fi

if [ "$OS" = "Linux" ]; then
  stat_um() { stat -c '%u %a' "$1"; }
else
  stat_um() { stat -f '%u %Lp' "$1"; }
fi

realp() {
  local p=$1 n=0 t d
  while [ -L "$p" ]; do
    n=$((n + 1)); [ "$n" -le 20 ] || die "symlink loop: $1"
    t=$(readlink "$p")
    case "$t" in /*) p=$t ;; *) p=$(dirname "$p")/$t ;; esac
  done
  d=$(cd -P "$(dirname "$p")" && pwd -P) || die "cannot resolve $1"
  printf '%s/%s' "${d%/}" "$(basename "$p")"
}

# every existing component of a real path must be root-owned and not group- or other-writable
chain_check() {
  local p=$1 um u m
  while :; do
    if [ -e "$p" ]; then
      um=$(stat_um "$p"); u=${um% *}; m=${um#* }
      if [ "$u" != "0" ]; then die "not root-owned: $p"; fi
      if [ $(( 8#$m & 8#022 )) -ne 0 ]; then die "group or other writable (mode $m): $p"; fi
    fi
    [ "$p" = "/" ] && break
    p=$(dirname "$p")
  done
}
chain_check_dest() {   # destination may not exist yet: check the nearest existing ancestor
  local p=$1
  if [ -n "$PREFIX" ]; then echo "  skip chain check under --prefix: $p"; return 0; fi
  while [ ! -e "$p" ]; do p=$(dirname "$p"); done
  chain_check "$(realp "$p")"
  echo "  chain ok: $1"
}

# ---------------------------------------------------------------------------------------------- owner and euid
if [ "$MODE" != "dry-run" ] && [ "$(id -u)" -ne 0 ]; then die "run as root: sudo bash $0 ..."; fi
if [ -n "$OWNER_ARG" ]; then
  OWNER=$OWNER_ARG
elif [ -n "${SUDO_USER:-}" ]; then
  OWNER=$SUDO_USER
elif [ "$MODE" = "dry-run" ]; then
  OWNER=$(id -un)
else
  OWNER=""
fi
if [ "$MODE" != "dry-run" ]; then
  if [ -z "$OWNER" ] || [ "$OWNER" = "root" ]; then die "SUDO_USER is empty or root: start from the owner account with sudo"; fi
fi
if ! printf '%s' "$OWNER" | grep -Eq '^[a-z_][a-z0-9_.-]*$'; then die "owner name not usable in sudoers: $OWNER"; fi
id "$OWNER" >/dev/null 2>&1 || die "no such user: $OWNER"

# ---------------------------------------------------------------------------------------------- uninstall
if [ "$UNINST" = "1" ]; then
  TS=$(date +%Y%m%d-%H%M%S)
  ARCH=$(pp "$ARCH_DIR/$ARCH_BASE-$TS.tar")
  echo "TierFlow lock UNINSTALL ($MODE) on $OS (owner $OWNER)${PREFIX:+, prefix $PREFIX}"
  step "remove managed drop-in"
  run rm -f "$D_MANAGED_DIR/50-tierflow.json"
  step "remove sudoers file and re-check"
  run rm -f "$D_SUDOERS"
  run visudo -c
  step "clear append-only flags"
  if [ "$OS" = "Linux" ]; then
    run chattr -a "$D_LOCKROOT/used.log" "$D_LOCKROOT/count.log"
  else
    run chflags nosappnd "$D_LOCKROOT/used.log" "$D_LOCKROOT/count.log"
  fi
  step "archive the lock root (the ledger is never deleted)"
  run tar -cf "$ARCH" -C "$(dirname "$D_LOCKROOT")" "$(basename "$D_LOCKROOT")"
  note "the lock root stays in place; the tar is a copy: $ARCH"
  step "remove the installed code"
  run rm -rf "$D_LIBEXEC"
  echo
  if [ "$MODE" = "dry-run" ]; then
    echo "DRY RUN: nothing was changed."
  else
    echo "Uninstalled. Claude Code no longer has the managed lock hook; the 1.11 advisory switches apply again."
  fi
  exit 0
fi

# ---------------------------------------------------------------------------------------------- dry run / apply
echo "TierFlow lock $MODE on $OS (owner $OWNER)${PREFIX:+, prefix $PREFIX}"

step "reset sudo timestamps"
if [ "$MODE" = "apply" ]; then run sudo -K || true; else emit sudo -K; fi

step "group check (lxd, libvirt, docker are root-equivalent)"
GROUPS_OF=$(id -Gn "$OWNER")
for g in $GROUPS_OF; do
  case "$g" in lxd|libvirt|docker) die "STOP: $OWNER is in group '$g' (root-equivalent). Leave the group, log in again, rerun." ;; esac
done
echo "  $OWNER is in none of lxd, libvirt, docker"

step "path chains must be root-owned and not group or other writable"
for d in "$LIBEXEC" "$LOCKROOT" "$MANAGED_DIR" "$(dirname "$SUDOERS")"; do chain_check_dest "$(pp "$d")"; done

step "choose the interpreter (never the macOS /usr/bin/python3 shim)"
if [ -n "$PY_ARG" ]; then
  CAND=$PY_ARG
elif [ "$OS" = "Linux" ]; then
  CAND=/usr/bin/python3
else
  CAND=/Library/Developer/CommandLineTools/Library/Frameworks/Python3.framework/Versions/3.9/bin/python3.9
fi
case "$CAND" in /*) ;; *) die "interpreter must be an absolute path: $CAND" ;; esac
[ -e "$CAND" ] || die "interpreter not found: $CAND"
PY=$(realp "$CAND")
if [ "$OS" = "Darwin" ]; then
  case "$CAND" in /usr/bin/python*) die "$CAND is the xcode-select shim; use the real Command Line Tools python3.9" ;; esac
  case "$PY" in /usr/bin/*) die "$PY is the xcode-select shim; use the real Command Line Tools python3.9" ;; esac
fi
printf '%s' "$PY" | grep -Eq '^/[A-Za-z0-9/._+-]+$' || die "interpreter path has unusual characters: $PY"
[ -x "$PY" ] || die "not executable: $PY"
chain_check "$PY"
"$PY" -IS -c 'import sys, json, hashlib, os; sys.exit(0 if sys.version_info[:2] >= (3, 9) else 1)' || die "$PY is not Python 3.9 or newer, or cannot run with -IS"
echo "  PY=$PY"

step "stage the sources and list every sha256"
[ -n "$SRC" ] || SRC=$(cd "$(dirname "$0")" && pwd -P)
[ -d "$SRC" ] || die "source dir not found: $SRC"
STAGE=""
if [ -n "$PREFIX" ]; then
  STAGE="$PREFIX/stage"; mkdir -p "$STAGE"
else
  STAGE=$(mktemp -d "${TMPDIR:-/tmp}/tf-lock-stage.XXXXXX")
  trap 'rm -rf "$STAGE"' EXIT
fi
chmod 0700 "$STAGE"
FILES="tf_lock_hook.py tf_lock_core.py tf_lock_ledger.py tf-lockctl stamp.py sudoers.tierflow managed-tierflow.json hard.json"
# hard.json (the 1.21 hard list) is the plugin's policy/hard.json; the lock reads its own root-owned copy next to the core
HARD_SRC="$SRC/hard.json"
[ -e "$HARD_SRC" ] || [ -L "$HARD_SRC" ] || HARD_SRC="$SRC/../plugins/tierflow/policy/hard.json"
MISSING=""
: > "$STAGE/.manifest"
for f in $FILES; do
  from="$SRC/$f"; [ "$f" != "hard.json" ] || from="$HARD_SRC"
  if [ -f "$from" ] && [ ! -L "$from" ]; then
    cp "$from" "$STAGE/$f"
    h=$(sha "$STAGE/$f")
    printf '  SHA256 %s  %s\n' "$h" "$f"
    printf '%s  %s\n' "$h" "$f" >> "$STAGE/.manifest"
  else
    printf '  MISSING %s\n' "$f"; MISSING="$MISSING $f"
  fi
done
[ -z "$MISSING" ] || die "source files missing or symlinks:$MISSING"
# this script is part of the manifest: a changed installer gives a different MANIFEST hash
SELF_SHA=$(sha "$0")
printf '  SHA256 %s  install-lock.sh (this script, in the manifest)\n' "$SELF_SHA"
printf '%s  %s\n' "$SELF_SHA" "install-lock.sh" >> "$STAGE/.manifest"
MANIFEST=$(sha "$STAGE/.manifest")
echo "  MANIFEST sha256 $MANIFEST"
if [ "$MODE" = "apply" ] && [ "$MANIFEST_ARG" != "$MANIFEST" ]; then
  die "manifest mismatch: the files differ from the dry run you checked (got $MANIFEST)"
fi
note "before --apply the owner checks, as the owner: git status is clean, HEAD is the tagged release, and this MANIFEST matches"

step "fill the placeholders (OWNER in sudoers, @PY@ in the managed drop-in)"
sed "s/@OWNER@/$OWNER/g" "$STAGE/sudoers.tierflow" > "$STAGE/sudoers.filled"
sed "s|@PY@|$PY|g" "$STAGE/managed-tierflow.json" > "$STAGE/managed.filled"
if grep -Eq '@[A-Z]+@' "$STAGE/sudoers.filled" "$STAGE/managed.filled"; then die "a placeholder is left unfilled"; fi
printf '  SHA256 %s  sudoers.filled\n' "$(sha "$STAGE/sudoers.filled")"
printf '  SHA256 %s  managed.filled\n' "$(sha "$STAGE/managed.filled")"
"$PY" -IS -c 'import json, sys; json.load(open(sys.argv[1]))' "$STAGE/managed.filled" || die "managed json does not parse"
echo "  managed json parses"

step "visudo -cf on the filled sudoers (before install)"
emit visudo -cf "$STAGE/sudoers.filled"
if command -v visudo >/dev/null 2>&1; then
  if visudo -cf "$STAGE/sudoers.filled" >/dev/null 2>&1; then
    echo "  visudo -cf: ok"
  elif [ "$MODE" = "apply" ]; then
    die "visudo -cf rejected the sudoers file"
  else
    echo "  visudo -cf: could not verify in dry run (not root?)"
  fi
else
  [ "$MODE" != "apply" ] || die "visudo not found"
  echo "  visudo not found (dry run)"
fi
if [ "$MODE" = "apply" ]; then
  grep -Eq '^[#@]includedir[[:space:]]+(/private)?/etc/sudoers\.d' "$SUDOERS_MAIN" || die "$SUDOERS_MAIN has no includedir for sudoers.d"
fi

step "make folders"
run install -d -o root -g "$GROUP" -m 0755 "$D_LIBEXEC" "$D_LOCKPARENT" "$D_LOCKROOT" "$D_LOCKROOT/permits" "$D_LOCKROOT/tokens"
run install -d -o root -g "$GROUP" -m 0700 "$D_LOCKROOT/secret"

step "install the code (root-owned)"
run install -o root -g "$GROUP" -m 0644 "$STAGE/tf_lock_hook.py" "$STAGE/tf_lock_core.py" "$STAGE/tf_lock_ledger.py" "$STAGE/hard.json" "$D_LIBEXEC/"
run install -o root -g "$GROUP" -m 0755 "$STAGE/tf-lockctl" "$D_LIBEXEC/"

step "stamp INSTALLED=True, LOCK_ROOT and PY into the installed copies"
run "$PY" -IS "$STAGE/stamp.py" "$LIBEXEC" "$LOCKROOT" "$PY"

step "precompile as root"
run "$PY" -IS -m compileall -q "$LIBEXEC"

step "init the lock state (all switches on)"
run "$LIBEXEC/tf-lockctl" init

step "create the append-only logs (owned by the owner, mode 0640)"
for lg in used.log count.log; do
  emit install -o "$OWNER" -g "$GROUP" -m 0640 /dev/null "$D_LOCKROOT/$lg"
  if [ "$MODE" != "dry-run" ] && [ ! -e "$D_LOCKROOT/$lg" ]; then install -o "$OWNER" -g "$GROUP" -m 0640 /dev/null "$D_LOCKROOT/$lg"; fi
done

step "set the append-only flag"
if [ "$OS" = "Linux" ]; then
  run chattr +a "$D_LOCKROOT/used.log" "$D_LOCKROOT/count.log"
else
  run chflags sappnd "$D_LOCKROOT/used.log" "$D_LOCKROOT/count.log"
fi

step "install sudoers, then visudo -c on the whole set"
run install -o root -g "$GROUP" -m 0440 "$STAGE/sudoers.filled" "$D_SUDOERS"
run visudo -c

step "install the managed Claude Code drop-in (last: a half install fails closed)"
run install -d -o root -g "$GROUP" -m 0755 "$D_MANAGED_PARENT" "$D_MANAGED_DIR"
run install -o root -g "$GROUP" -m 0644 "$STAGE/managed.filled" "$D_MANAGED_DIR/50-tierflow.json"

if [ "$OS" = "Darwin" ]; then
  step "Touch ID advice"
  echo "  Turn Touch ID off for sudo. A fingerprint tap is too easy to give to a prompt an agent started."
  echo "  Check: grep pam_tid /etc/pam.d/sudo_local  (comment out an active 'auth sufficient pam_tid.so' line)."
  if [ -f /etc/pam.d/sudo_local ] && grep -Eq '^[[:space:]]*auth[[:space:]]+sufficient[[:space:]]+pam_tid\.so' /etc/pam.d/sudo_local; then
    echo "  WARNING: Touch ID is ON for sudo right now."
  fi
fi

echo
if [ "$MODE" = "dry-run" ]; then
  echo "DRY RUN: nothing was changed."
  echo "To apply: sudo bash $0 --apply --manifest $MANIFEST"
else
  echo "Installed. Now run the owner probes P1-P9 in the 1.15 spec, and 'tf-lockctl show'."
fi
