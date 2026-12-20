#!/usr/bin/env bash
# TierFlow bootstrap for a cloud session (written by `tf-doctor init`; commit it in .tierflow/).
# 1. installs the TierFlow kit (tf-* commands; the plugin too when the claude CLI is here)
# 2. checks the toolchains in .tierflow/capabilities.json and prints the missing ones
# 3. runs the capability file's cloud.setup commands
# 4. writes the env probe and prints one line: BOOTSTRAP ok | BOOTSTRAP missing=<tools>
# Idempotent. Never reads, prints or asks for secrets. Installs no system packages. Always exits 0.
# TF_BOOTSTRAP_OFFLINE=1 skips the kit download (tests, or a kit already on PATH).
set -u
TF_VERSION="__TF_VERSION__"   # the local TierFlow version when this file was written; tf-doctor parity compares
ROOT="$(git rev-parse --show-toplevel 2>/dev/null || pwd)"
CAPS="$ROOT/.tierflow/capabilities.json"
KIT="${TF_HOME:-$HOME/.local/share/tierflow}"
BIN="${TF_BIN:-$HOME/.local/bin}"

if ! command -v tf-route >/dev/null 2>&1 && [ "${TF_BOOTSTRAP_OFFLINE:-0}" != 1 ]; then
  if [ ! -d "$KIT/plugins/tierflow/bin" ] && command -v git >/dev/null 2>&1; then
    git clone -q --depth 1 https://github.com/vahidkaargar/tierflow "$KIT" 2>/dev/null || echo "bootstrap: kit download failed"
  fi
  if [ -d "$KIT/plugins/tierflow/bin" ]; then
    mkdir -p "$BIN"
    for f in "$KIT"/plugins/tierflow/bin/tf-*; do ln -sf "$f" "$BIN/$(basename "$f")"; done
    case ":$PATH:" in *":$BIN:"*) ;; *) export PATH="$BIN:$PATH";; esac
  fi
  if command -v claude >/dev/null 2>&1; then
    claude plugin marketplace add vahidkaargar/tierflow >/dev/null 2>&1 || true
    claude plugin install tierflow@tierflow-kit >/dev/null 2>&1 || true
  fi
fi

TO=""; command -v timeout >/dev/null 2>&1 && TO="timeout 900"   # macOS has no timeout
missing=""
if [ -f "$CAPS" ]; then
  tools="$(python3 -c 'import json,sys; print(" ".join(json.load(open(sys.argv[1])).get("toolchains", {})))' "$CAPS" 2>/dev/null || true)"
  for t in $tools; do
    case "$t" in python|python3) command -v python3 >/dev/null 2>&1 || command -v python >/dev/null 2>&1 || missing="$missing $t";;
      *) command -v "$t" >/dev/null 2>&1 || missing="$missing $t";; esac
  done
  python3 -c 'import json,sys
for c in json.load(open(sys.argv[1])).get("cloud", {}).get("setup", []):
    if isinstance(c, str) and c.strip(): print(c)' "$CAPS" 2>/dev/null | while IFS= read -r cmd; do
    ( cd "$ROOT" && $TO bash -c "$cmd" ) >/dev/null 2>&1 || echo "bootstrap: setup failed: $cmd"
  done
fi

command -v tf-doctor >/dev/null 2>&1 && tf-doctor probe --json --save >/dev/null 2>&1
missing="${missing# }"
if [ -n "$missing" ]; then echo "BOOTSTRAP missing=${missing// /,}"; else echo "BOOTSTRAP ok"; fi
exit 0
