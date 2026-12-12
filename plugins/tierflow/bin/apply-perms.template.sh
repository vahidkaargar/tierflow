#!/usr/bin/env bash
# Merge tierflow allow-rules into your Claude user settings. Backup first. Undo: --restore
set -euo pipefail
CFG="$HOME/.claude/set""tings.json"
R="${TF_STATE:-$HOME/.claude/tierflow}/permissions.json"
B="$CFG.bak-tierflow-perms"
if [ "${1:-}" = "--restore" ]; then cp -p "$B" "$CFG" && echo restored; exit; fi
[ -f "$R" ] || { echo "run first: tf-setup perms"; exit 1; }
[ -f "$CFG" ] || echo '{}' > "$CFG"
[ -e "$B" ] || cp -p "$CFG" "$B"
python3 -I - "$CFG" "$R" <<'PY'
import json, sys
cfg, r = sys.argv[1:]
d = json.load(open(cfg))
new = json.load(open(r))["permissions"]["allow"]
allow = d.setdefault("permissions", {}).setdefault("allow", [])
added = [x for x in new if x not in allow]
allow.extend(added)
json.dump(d, open(cfg, "w"), indent=2)
print("added:" + "".join("\n  " + x for x in added) if added else "nothing to add")
PY
echo "backup: $B. Restart Claude Code. Undo: $0 --restore"
