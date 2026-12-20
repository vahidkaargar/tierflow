#!/usr/bin/env bash
# tierflow installer (Linux/macOS). Needs bash + python3>=3.9. The claude CLI is optional.
#
#   ./install.sh [--yes] [--dry-run] [--scope user|project] [--no-hooks] [--migrate-vk] [--services|--no-services]
#   ./install.sh --check | --doctor | --uninstall
#   curl -fsSL https://raw.githubusercontent.com/vahidkaargar/tierflow/main/install.sh | bash -s -- --yes
#
# Env: TF_HOME (kit copy, default ~/.local/share/tierflow)  TF_BIN (command links, default ~/.local/bin)
#      TF_STATE (profile/missions/logs, default ~/.claude/tierflow)  TF_SRC_URL (other tarball for curl|bash)
# Never edits Claude settings files and never handles API keys. --dry-run changes nothing and never calls claude or the network.
# The background service is on by default, but off on a laptop (battery found): --services forces it, --no-services skips it.
set -euo pipefail

TF_HOME="${TF_HOME:-$HOME/.local/share/tierflow}"
TF_BIN="${TF_BIN:-$HOME/.local/bin}"
TF_STATE="${TF_STATE:-$HOME/.claude/tierflow}"
MKT="tierflow-kit"; PLUGIN="tierflow@$MKT"
CMDS=(tf-route tf-setup tf-mission tf-launch tf-cloud tf-bridge tf-coord tf-budget tf-metrics tf-tune tf-doctor tf-jade tf-watch tf-watch-svc tf-watch-triage tf-watch-advise tf tierflow tf-stop tf-events tf-watch-guard tf-watch-flake tf-supervisor
      tf-switch tf-land tf-arbiter tf-arbiter-mcp tf-ladder tf-decisions tf-registry tf-shadow tf-lease tf-undo tf-voice tf-walk tf-units tf-fleet tf-collect tf-page tf-health tf-envelope tf-wallet tf-fable tf-accept tf-inventory tf-classify tf-takeover tf-improve tf-iface)
NEWCMDS=(tf-switch tf-land tf-arbiter tf-arbiter-mcp tf-ladder tf-decisions tf-registry tf-shadow tf-lease tf-undo tf-voice tf-walk tf-units tf-fleet tf-collect tf-page tf-health tf-envelope tf-wallet tf-fable tf-accept tf-inventory tf-classify tf-takeover tf-improve tf-iface)
SCOPE=user; YES=0; DRY=0; HOOKS=1; MIGRATE=0; ACTION=install; SERVICES=auto

say(){ printf '[tierflow] %s\n' "$*"; }
warn(){ printf '[tierflow] WARN: %s\n' "$*" >&2; }
die(){ printf '[tierflow] ERROR: %s\n' "$*" >&2; exit 1; }
run(){ if [ "$DRY" = 1 ]; then say "dry-run: $*"; else "$@"; fi; }
runq(){ if [ "$DRY" = 1 ]; then say "dry-run: $*"; else "$@" >/dev/null 2>&1; fi; }

while [ $# -gt 0 ]; do
  case "$1" in
    --yes|-y) YES=1;; --dry-run) DRY=1;; --no-hooks) HOOKS=0;; --migrate-vk) MIGRATE=1;;
    --services) SERVICES=on;; --no-services) SERVICES=off;;
    --scope) SCOPE="${2:?}"; shift;;
    --check|--doctor|--uninstall) ACTION="${1#--}";;
    -h|--help) sed -n 2,10p "$0"; exit 0;;
    *) die "unknown option: $1";;
  esac; shift
done
case "$SCOPE" in user|project) ;; *) die "--scope must be user or project";; esac

CLAUDE="$(command -v claude 2>/dev/null || true)"
# Read-only claude calls are skipped in --dry-run too: a dry run never starts claude.
claude_out(){ if [ "$DRY" = 0 ] && [ -n "$CLAUDE" ]; then "$CLAUDE" "$@" 2>/dev/null || true; fi; }
have_plugin(){ local o; o="$(claude_out plugin list)"; case "$o" in *"tierflow@"*) return 0;; *) return 1;; esac; }

# Locate the kit source: this script's folder, else download (curl | bash).
SRC=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "$(dirname "${BASH_SOURCE[0]}")/plugins/tierflow/bin/tf-route" ]; then
  SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
elif [ "$ACTION" = install ]; then
  TF_SRC_URL="${TF_SRC_URL:-https://github.com/vahidkaargar/tierflow/archive/refs/heads/main.tar.gz}"
  if [ "$DRY" = 1 ]; then say "dry-run: fetch $TF_SRC_URL and unpack it (not downloaded)"
  else
    command -v curl >/dev/null && command -v tar >/dev/null || die "curl and tar are needed to fetch TF_SRC_URL."
    TMP="$(mktemp -d)"; curl -fsSL "$TF_SRC_URL" | tar -xz -C "$TMP" --strip-components=1; SRC="$TMP"
  fi
fi

preflight(){
  command -v python3 >/dev/null || die "python3 not found."
  python3 -c 'import sys; sys.exit(0 if sys.version_info>=(3,9) else 1)' || die "python3 >= 3.9 needed."
  [ -n "$CLAUDE" ] || warn "claude CLI not found: plugin step will print manual commands instead."
}

# --no-hooks drops only the guard hooks (tf-hook.py, tf-fable.py, tf-clash.py). The tf-pulse.py entries (kill switch, event log)
# and the tf-switch.py entry (hard-stop switches) stay: they are the safety floor.
strip_legacy_hooks(){
  [ -f "$1" ] || return 0
  python3 -I - "$1" <<'PY' || { warn "hooks.json not readable: removed it"; rm -f "$1"; }
import json, os, sys
p = sys.argv[1]
d = json.load(open(p))
hooks = d.get("hooks", {})
for ev in list(hooks):
    groups = []
    for g in hooks[ev]:
        g["hooks"] = [h for h in g.get("hooks", []) if not any(n in str(h.get("command", "")) for n in ("tf-hook.py", "tf-fable.py", "tf-clash.py"))]
        if g["hooks"]:
            groups.append(g)
    if groups:
        hooks[ev] = groups
    else:
        del hooks[ev]
if hooks:
    tmp = p + ".tmp"
    with open(tmp, "w") as f:
        json.dump(d, f, indent=2)
    os.replace(tmp, p)
else:
    os.remove(p)
PY
}

on_battery(){
  if [ "${TF_TEST:-}" = 1 ] && [ -n "${TF_BATTERY:-}" ]; then [ "$TF_BATTERY" = yes ]; return; fi
  if command -v pmset >/dev/null 2>&1; then case "$(pmset -g batt 2>/dev/null || true)" in *InternalBattery*) return 0;; esac; fi
  local b; for b in /sys/class/power_supply/BAT*; do [ -e "$b" ] && return 0; done
  return 1
}

# Is the "tf" name taken by something that is not ours? Sets FOREIGN.
foreign_tf(){
  FOREIGN=""
  local cur="$TF_BIN/tf" t p
  if [ -e "$cur" ] || [ -L "$cur" ]; then
    t=""; [ -L "$cur" ] && t="$(readlink "$cur" 2>/dev/null || true)"
    case "$t" in "$TF_HOME"/*) return 1;; esac
    FOREIGN="$cur"; return 0
  fi
  p="$(command -v tf 2>/dev/null || true)"
  if [ -n "$p" ]; then FOREIGN="$p"; return 0; fi
  return 1
}

ours(){ local t; [ -L "$1" ] || return 1; t="$(readlink "$1" 2>/dev/null || true)"; case "$t" in "$TF_HOME"/*) return 0;; *) return 1;; esac; }

do_doctor(){
  say "python3: $(python3 --version 2>&1)"
  say "claude: ${CLAUDE:-not found}"
  for c in "${CMDS[@]}"; do
    if [ -L "$TF_BIN/$c" ] && [ -e "$TF_BIN/$c" ]; then say "cmd $c ok"; else say "cmd $c MISSING -> run ./install.sh"; fi
  done
  case ":$PATH:" in *":$TF_BIN:"*) ;; *) say "FIX: export PATH=\"$TF_BIN:\$PATH\"";; esac
  have_plugin && say "plugin: installed" || say "plugin: not installed"
  [ -f "$TF_STATE/profile.json" ] && say "profile: $(python3 -I -c "import json,sys;print(json.load(open(sys.argv[1])).get('name'))" "$TF_STATE/profile.json")" || say "profile: claude (default, no file)"
  say "hooks-mode: $(cat "$TF_STATE/hooks-mode" 2>/dev/null || echo warn)"
  [ -x "$TF_BIN/tf-route" ] && "$TF_BIN/tf-route" --check || true
  [ -x "$TF_BIN/tf-setup" ] && "$TF_BIN/tf-setup" detect || true
  [ -x "$TF_BIN/tf-launch" ] && "$TF_BIN/tf-launch" --print || true
  [ -x "$TF_BIN/tf-cloud" ] && "$TF_BIN/tf-cloud" check || true
  say "TIPS: terminal 'claude' with a gateway shows the login screen unless the token is set: use tf-launch."
  say "TIPS: auto mode may block tf-route/agent spawns or answer HTTP 400 on a gateway: Shift+Tab to leave auto mode, or run: tf-setup perms"
  say "TIPS: first run in a new folder asks 'trust this folder' and 'read outside working directories': answer yourself."
}

do_install(){
  preflight
  say "kit -> $TF_HOME  commands -> $TF_BIN  state -> $TF_STATE  scope=$SCOPE"
  # 1. atomic copy: new dir first, swap after success
  if [ "$SRC" != "$TF_HOME" ]; then
    run mkdir -p "$(dirname "$TF_HOME")"
    if [ "$DRY" = 0 ]; then
      NEW="$TF_HOME.new.$$"; rm -rf "$NEW"; mkdir -p "$NEW"
      for d in plugins .claude-plugin tests lock; do [ -d "$SRC/$d" ] && cp -R "$SRC/$d" "$NEW/$d"; done
      cp "$SRC/install.sh" "$SRC/README.md" "$SRC/LICENSE" "$NEW/" 2>/dev/null || true
      [ "$HOOKS" = 1 ] || strip_legacy_hooks "$NEW/plugins/tierflow/hooks/hooks.json"
      chmod +x "$NEW"/plugins/tierflow/bin/* "$NEW/install.sh"
      rm -rf "$TF_HOME.old"; [ -d "$TF_HOME" ] && mv "$TF_HOME" "$TF_HOME.old"
      mv "$NEW" "$TF_HOME" && rm -rf "$TF_HOME.old" || { [ -d "$TF_HOME.old" ] && mv "$TF_HOME.old" "$TF_HOME"; die "swap failed, rolled back"; }
    else say "dry-run: copy bin plugins to $TF_HOME"; fi
  fi
  # 2. command links
  run mkdir -p "$TF_BIN" "$TF_STATE"
  for c in "${CMDS[@]}"; do
    tgt="$c"; [ "$c" = tierflow ] && tgt=tf   # tierflow is a second name for tf, always linked
    if [ "$c" = tf ] && foreign_tf; then
      say "tf is already used by $FOREIGN, so it was not linked. Use \`tierflow\` instead."
      continue
    fi
    run ln -sfn "$TF_HOME/plugins/tierflow/bin/$tgt" "$TF_BIN/$c"
  done
  # ~/.tierflow -> state folder, only when nothing is there yet
  if [ ! -e "$HOME/.tierflow" ] && [ ! -L "$HOME/.tierflow" ] && [ "$HOME/.tierflow" != "$TF_STATE" ]; then run ln -s "$TF_STATE" "$HOME/.tierflow"; fi
  # this is a real install: mark the state folder so no test seam ever acts on it, and record what kind of machine this is
  if [ "$DRY" = 0 ]; then
    : > "$TF_STATE/.tf-real"
    if on_battery; then MROLE=laptop; MSLEEP=true; else MROLE=worker; MSLEEP=false; fi
    python3 -I - "$TF_STATE/machine.json" "$MROLE" "$MSLEEP" "$SERVICES" <<'PY' || warn "machine.json not written"
import json, os, sys
p, role, sleep, services = sys.argv[1:]
try:
    old = json.load(open(p))
    if isinstance(old, dict) and old.get("role") == "hub":
        role, sleep = "hub", str(bool(old.get("may_sleep"))).lower()
except (OSError, ValueError):
    pass
tmp = p + ".tmp"
with open(tmp, "w") as f:
    m = {"role": role, "may_sleep": sleep == "true"}
    if services == "on":
        m["services"] = True  # tf-watch reads this for the laptop opt-in
    json.dump(m, f)
os.replace(tmp, p)
PY
  else say "dry-run: write $TF_STATE/.tf-real and machine.json (role from battery)"; fi
  [ -s "$TF_STATE/hooks-mode" ] || { [ "$DRY" = 1 ] || printf 'warn' > "$TF_STATE/hooks-mode"; }
  # 3. plugin registration (CLI optional)
  if [ -n "$CLAUDE" ]; then
    if [ "$MIGRATE" = 1 ]; then
      if runq "$CLAUDE" plugin uninstall vk@vk-kit; then [ "$DRY" = 1 ] || say "removed old vk@vk-kit"; fi
      runq "$CLAUDE" plugin uninstall ctx-card@vk-kit || true
      runq "$CLAUDE" plugin marketplace remove vk-kit || true
      if [ -d "$HOME/.claude/vk/missions" ]; then run cp -Rn "$HOME/.claude/vk/missions" "$TF_STATE/"; [ "$DRY" = 1 ] || say "copied old missions"; fi
    fi
    case "$(claude_out plugin marketplace list)" in
      *"$MKT"*) runq "$CLAUDE" plugin marketplace update "$MKT";;
      *) runq "$CLAUDE" plugin marketplace add "$TF_HOME";;
    esac
    if have_plugin; then runq "$CLAUDE" plugin update "$PLUGIN" || warn "plugin update non-zero"
    else runq "$CLAUDE" plugin install "$PLUGIN" --scope "$SCOPE"; fi
    [ "$DRY" = 1 ] || say "plugin $PLUGIN ready (scope $SCOPE)"
  else
    say "manual: in Claude Code run: /plugin marketplace add $TF_HOME   then   /plugin install $PLUGIN"
  fi
  # 4. smoke test, no network
  [ "$DRY" = 1 ] || { "$TF_BIN/tf-route" --help >/dev/null && "$TF_BIN/tf-mission" --help >/dev/null && "$TF_BIN/tf-setup" --help >/dev/null && "$TF_BIN/tf-launch" --help >/dev/null && "$TF_BIN/tf-cloud" --help >/dev/null && "$TF_BIN/tf-bridge" --help >/dev/null && "$TF_BIN/tf-budget" --help >/dev/null && "$TF_BIN/tf-metrics" --help >/dev/null && "$TF_BIN/tf-tune" --help >/dev/null && "$TF_BIN/tf-doctor" --help >/dev/null && "$TF_BIN/tf-events" --help >/dev/null && "$TF_BIN/tf-stop" --help >/dev/null && "$TF_BIN/tf-watch-guard" --help >/dev/null && "$TF_BIN/tf-supervisor" --help >/dev/null || warn "smoke test failed"; }
  if [ "$DRY" = 0 ]; then
    for c in "${NEWCMDS[@]}"; do "$TF_BIN/$c" --help </dev/null >/dev/null 2>&1 || warn "smoke test failed: $c --help"; done
    # first snapshot of the units, the workspace inventory (with the claude CLI lists) and the clash check; each may fail without harm
    env TF_STATE="$TF_STATE" "$TF_BIN/tf-units" snapshot >/dev/null 2>&1 || warn "tf-units snapshot failed: run tf-units snapshot"
    env TF_STATE="$TF_STATE" "$TF_BIN/tf-inventory" scan --quiet --cli >/dev/null 2>&1 || warn "tf-inventory scan failed: run tf-inventory scan --cli"
    env TF_STATE="$TF_STATE" "$TF_BIN/tf-classify" run >/dev/null 2>&1 || true
  else
    say "dry-run: smoke --help for ${NEWCMDS[*]}"
    say "dry-run: tf-units snapshot; tf-inventory scan --quiet --cli; tf-classify run"
  fi
  case ":$PATH:" in *":$TF_BIN:"*) ;; *) warn "$TF_BIN not on PATH. Add: export PATH=\"$TF_BIN:\$PATH\"";; esac
  # 5. background service: on by default, off on a laptop unless --services
  local want=0
  case "$SERVICES" in
    on) want=1;;
    off) say "background service skipped (--no-services). Add it later: tf-watch-svc install --yes";;
    *) if on_battery; then say "laptop found (battery): no background service. Opt in with: ./install.sh --services"; else want=1; fi;;
  esac
  if [ "$want" = 1 ]; then run env TF_STATE="$TF_STATE" "$TF_HOME/plugins/tierflow/bin/tf-watch-svc" install --yes || warn "watch service did not install: run tf-watch-svc install --yes"; fi
  # 5b. health timer on every machine that gets the service (a laptop only with --services); collector timer only with a fleet file
  if [ "$want" = 1 ]; then
    hargs=(svc install --yes); [ "$SERVICES" = on ] && hargs+=(--force)
    run env TF_STATE="$TF_STATE" "$TF_HOME/plugins/tierflow/bin/tf-health" "${hargs[@]}" || warn "health timer did not install: run tf-health svc install --yes"
    if [ "$DRY" = 1 ] || [ -f "$TF_STATE/fleet.json" ]; then
      run env TF_STATE="$TF_STATE" "$TF_HOME/plugins/tierflow/bin/tf-collect" svc install --yes || say "collector timer not installed (needs a hub with peers in fleet.json)"
    fi
  fi
  # 6. narrow allow-list file for the owner (never edits Claude settings)
  if [ "$DRY" = 1 ]; then say "dry-run: tf-setup perms"
  else env TF_HOME="$TF_HOME" TF_STATE="$TF_STATE" python3 -I "$TF_HOME/plugins/tierflow/bin/tf-setup" perms >/dev/null 2>&1 || warn "tf-setup perms failed"; fi
  say "done. Default profile = Claude models (no setup). Restart Claude Code, then /tierflow:run <goal>."
  say "Optional: /tierflow:setup to add an external API (e.g. openrouter.ai) or free 9router."
  # 7. the real lock (1.15): only PRINT the owner step. This script never calls sudo and never installs the lock.
  if [ -f "$SRC/lock/install-lock.sh" ]; then
    say "Switches are NOT LOCKED until you install the real lock. It needs root, so you run it yourself, in your own terminal, from this source folder:"
    say "  cd '$SRC' && sudo bash lock/install-lock.sh --dry-run    (shows every command and file hash; changes nothing)"
    say "  cd '$SRC' && sudo bash lock/install-lock.sh --apply       (after you read the dry run)"
  else
    say "Switches are NOT LOCKED (advisory only). The real lock kit (lock/install-lock.sh) is not in this source folder."
  fi
  # the last line is the one command for the owner to run
  local ap="$TF_STATE/apply-perms.sh"
  case "$ap" in "$HOME"/*) ap="~${ap#"$HOME"}";; esac
  case "$ap" in *[!A-Za-z0-9_./~-]*) ap="'$ap'";; esac
  say "To allow the safe tf commands and add the status line, run this yourself (it backs up your settings first):"
  printf 'bash %s\n' "$ap"
}

do_uninstall(){
  if [ -n "$CLAUDE" ]; then
    if runq "$CLAUDE" plugin uninstall "$PLUGIN"; then [ "$DRY" = 1 ] || say "plugin removed"; else say "plugin was not installed"; fi
    runq "$CLAUDE" plugin marketplace remove "$MKT" || true
  fi
  for c in "${CMDS[@]}"; do if ours "$TF_BIN/$c"; then run rm -f "$TF_BIN/$c"; fi; done
  [ -d "$TF_HOME" ] && [ "$SRC" != "$TF_HOME" ] && run rm -rf "${TF_HOME:?}"
  say "kept $TF_STATE (profile, missions, logs)"
}

case "$ACTION" in install) do_install;; check|doctor) do_doctor;; uninstall) do_uninstall;; esac
