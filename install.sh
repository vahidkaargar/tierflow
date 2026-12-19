#!/usr/bin/env bash
# tierflow installer (Linux/macOS). Needs bash + python3>=3.9. The claude CLI is optional.
#
#   ./install.sh [--yes] [--dry-run] [--scope user|project] [--no-hooks] [--migrate-vk]
#   ./install.sh --check | --doctor | --uninstall
#   curl -fsSL https://raw.githubusercontent.com/vahidkaargar/tierflow/main/install.sh | bash -s -- --yes
#
# Env: TF_HOME (kit copy, default ~/.local/share/tierflow)  TF_BIN (command links, default ~/.local/bin)
#      TF_STATE (profile/missions/logs, default ~/.claude/tierflow)  TF_SRC_URL (other tarball for curl|bash)
# Never edits Claude settings files and never handles API keys.
set -euo pipefail

TF_HOME="${TF_HOME:-$HOME/.local/share/tierflow}"
TF_BIN="${TF_BIN:-$HOME/.local/bin}"
TF_STATE="${TF_STATE:-$HOME/.claude/tierflow}"
MKT="tierflow-kit"; PLUGIN="tierflow@$MKT"
CMDS=(tf-route tf-setup tf-mission tf-launch tf-cloud tf-bridge tf-coord tf-budget tf-metrics tf-tune tf-doctor tf-jade tf-watch tf-watch-svc tf-watch-triage tf-watch-advise)
SCOPE=user; YES=0; DRY=0; HOOKS=1; MIGRATE=0; ACTION=install

say(){ printf '[tierflow] %s\n' "$*"; }
warn(){ printf '[tierflow] WARN: %s\n' "$*" >&2; }
die(){ printf '[tierflow] ERROR: %s\n' "$*" >&2; exit 1; }
run(){ if [ "$DRY" = 1 ]; then say "dry-run: $*"; else "$@"; fi; }

while [ $# -gt 0 ]; do
  case "$1" in
    --yes|-y) YES=1;; --dry-run) DRY=1;; --no-hooks) HOOKS=0;; --migrate-vk) MIGRATE=1;;
    --scope) SCOPE="${2:?}"; shift;;
    --check|--doctor|--uninstall) ACTION="${1#--}";;
    -h|--help) sed -n 2,10p "$0"; exit 0;;
    *) die "unknown option: $1";;
  esac; shift
done
case "$SCOPE" in user|project) ;; *) die "--scope must be user or project";; esac

CLAUDE="$(command -v claude 2>/dev/null || true)"
have_plugin(){ [ -n "$CLAUDE" ] && "$CLAUDE" plugin list 2>/dev/null | grep -q "tierflow@"; }

# Locate the kit source: this script's folder, else download (curl | bash).
SRC=""
if [ -n "${BASH_SOURCE[0]:-}" ] && [ -f "$(dirname "${BASH_SOURCE[0]}")/plugins/tierflow/bin/tf-route" ]; then
  SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
elif [ "$ACTION" = install ]; then
  TF_SRC_URL="${TF_SRC_URL:-https://github.com/vahidkaargar/tierflow/archive/refs/heads/main.tar.gz}"
  command -v curl >/dev/null && command -v tar >/dev/null || die "curl and tar are needed to fetch TF_SRC_URL."
  TMP="$(mktemp -d)"; curl -fsSL "$TF_SRC_URL" | tar -xz -C "$TMP" --strip-components=1; SRC="$TMP"
fi

preflight(){
  command -v python3 >/dev/null || die "python3 not found."
  python3 -c 'import sys; sys.exit(0 if sys.version_info>=(3,9) else 1)' || die "python3 >= 3.9 needed."
  [ -n "$CLAUDE" ] || warn "claude CLI not found: plugin step will print manual commands instead."
}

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
      for d in plugins .claude-plugin tests; do [ -d "$SRC/$d" ] && cp -R "$SRC/$d" "$NEW/$d"; done
      cp "$SRC/install.sh" "$SRC/README.md" "$SRC/LICENSE" "$NEW/" 2>/dev/null || true
      [ "$HOOKS" = 1 ] || rm -f "$NEW/plugins/tierflow/hooks/hooks.json"
      chmod +x "$NEW"/plugins/tierflow/bin/* "$NEW/install.sh"
      rm -rf "$TF_HOME.old"; [ -d "$TF_HOME" ] && mv "$TF_HOME" "$TF_HOME.old"
      mv "$NEW" "$TF_HOME" && rm -rf "$TF_HOME.old" || { [ -d "$TF_HOME.old" ] && mv "$TF_HOME.old" "$TF_HOME"; die "swap failed, rolled back"; }
    else say "dry-run: copy bin plugins to $TF_HOME"; fi
  fi
  # 2. command links
  run mkdir -p "$TF_BIN" "$TF_STATE"
  for c in "${CMDS[@]}"; do run ln -sfn "$TF_HOME/plugins/tierflow/bin/$c" "$TF_BIN/$c"; done
  [ -s "$TF_STATE/hooks-mode" ] || { [ "$DRY" = 1 ] || printf 'warn' > "$TF_STATE/hooks-mode"; }
  # 3. plugin registration (CLI optional)
  if [ -n "$CLAUDE" ]; then
    if [ "$MIGRATE" = 1 ]; then
      "$CLAUDE" plugin uninstall vk@vk-kit >/dev/null 2>&1 && say "removed old vk@vk-kit" || true
      "$CLAUDE" plugin uninstall ctx-card@vk-kit >/dev/null 2>&1 || true
      "$CLAUDE" plugin marketplace remove vk-kit >/dev/null 2>&1 || true
      [ -d "$HOME/.claude/vk/missions" ] && run cp -Rn "$HOME/.claude/vk/missions" "$TF_STATE/" && say "copied old missions"
    fi
    if "$CLAUDE" plugin marketplace list 2>/dev/null | grep -q "$MKT"; then run "$CLAUDE" plugin marketplace update "$MKT" >/dev/null
    else run "$CLAUDE" plugin marketplace add "$TF_HOME" >/dev/null; fi
    if have_plugin; then run "$CLAUDE" plugin update "$PLUGIN" >/dev/null || warn "plugin update non-zero"
    else run "$CLAUDE" plugin install "$PLUGIN" --scope "$SCOPE" >/dev/null; fi
    say "plugin $PLUGIN ready (scope $SCOPE)"
  else
    say "manual: in Claude Code run: /plugin marketplace add $TF_HOME   then   /plugin install $PLUGIN"
  fi
  # 4. smoke test, no network
  [ "$DRY" = 1 ] || { "$TF_BIN/tf-route" --help >/dev/null && "$TF_BIN/tf-mission" --help >/dev/null && "$TF_BIN/tf-setup" --help >/dev/null && "$TF_BIN/tf-launch" --help >/dev/null && "$TF_BIN/tf-cloud" --help >/dev/null && "$TF_BIN/tf-bridge" --help >/dev/null && "$TF_BIN/tf-budget" --help >/dev/null && "$TF_BIN/tf-metrics" --help >/dev/null && "$TF_BIN/tf-tune" --help >/dev/null && "$TF_BIN/tf-doctor" --help >/dev/null || warn "smoke test failed"; }
  case ":$PATH:" in *":$TF_BIN:"*) ;; *) warn "$TF_BIN not on PATH. Add: export PATH=\"$TF_BIN:\$PATH\"";; esac
  say "done. Default profile = Claude models (no setup). Restart Claude Code, then /tierflow:run <goal>."
  say "To enable the watch service run: tf-watch-svc install --yes"
  say "Optional: /tierflow:setup to add an external API (e.g. openrouter.ai) or free 9router."
}

do_uninstall(){
  if [ -n "$CLAUDE" ]; then
    "$CLAUDE" plugin uninstall "$PLUGIN" >/dev/null 2>&1 && say "plugin removed" || say "plugin was not installed"
    "$CLAUDE" plugin marketplace remove "$MKT" >/dev/null 2>&1 || true
  fi
  for c in "${CMDS[@]}"; do [ -L "$TF_BIN/$c" ] && run rm -f "$TF_BIN/$c"; done
  [ -d "$TF_HOME" ] && [ "$SRC" != "$TF_HOME" ] && run rm -rf "${TF_HOME:?}"
  say "kept $TF_STATE (profile, missions, logs)"
}

case "$ACTION" in install) do_install;; check|doctor) do_doctor;; uninstall) do_uninstall;; esac
