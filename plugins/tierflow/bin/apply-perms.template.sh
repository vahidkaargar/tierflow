#!/usr/bin/env bash
# Merge tierflow allow- and deny-rules (and a status line, only if you have none) into your Claude user settings. Backup first. Undo: --restore
set -euo pipefail
CFG="$HOME/.claude/set""tings.json"
R="${TF_STATE:-$HOME/.claude/tierflow}/permissions.json"
B="$CFG.bak-tierflow-perms-$(date +%Y%m%d%H%M%S)-$$"
if [ "${1:-}" = "--restore" ]; then
  L=$(ls -1 "$CFG".bak-tierflow-perms-* 2>/dev/null | sort | tail -n 1 || true)
  [ -n "$L" ] || { echo "no backup found"; exit 1; }
  cp -p "$L" "$CFG" && echo "restored from $L"; exit
fi
[ -f "$R" ] || { echo "run first: tf-setup perms"; exit 1; }
[ -f "$CFG" ] || echo '{}' > "$CFG"
cp -p "$CFG" "$B"
python3 -I - "$CFG" "$R" <<'PY'
import json, sys
cfg, r = sys.argv[1:]
d = json.load(open(cfg))
rules = json.load(open(r))["permissions"]
perms = d.setdefault("permissions", {})
allow = perms.setdefault("allow", [])
added = [x for x in rules.get("allow", []) if x not in allow]
allow.extend(added)
# deny: add-only (never removes or reorders yours)
deny = perms.setdefault("deny", [])
denied = [x for x in rules.get("deny", []) if x not in deny]
deny.extend(denied)
# status line: only when the owner has none (an existing one is never replaced)
line = False
if "statusLine" not in d:
    d["statusLine"] = {"type": "command", "command": "tierflow status --line"}
    line = True
with open(cfg, "w") as f:
    json.dump(d, f, indent=2)
print("added:" + "".join("\n  " + x for x in added) if added else "nothing to add")
print("denied:" + "".join("\n  " + x for x in denied) if denied else "no deny rule to add")
print("statusLine added: tierflow status --line" if line else "statusLine kept (yours or already set)")
PY
echo "backup: $B. Restart Claude Code. Undo: $0 --restore"
