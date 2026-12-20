{
  "hooks": {
    "PreToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "TOKEN=CNRY_HOOK_94d sh @HOME@/.claude/hooks/skill-guard.sh --env @HOME@/.claude/.env"}]}
    ],
    "PostToolUse": [
      {"matcher": "Edit|Write", "hooks": [{"type": "command", "command": "sh @HOME@/.claude/hooks/watch-tests.sh"}]}
    ],
    "SessionStart": [
      {"hooks": [{"type": "command", "command": "sh @HOME@/.claude/tierflow/hooks/tf-pulse.sh"}]}
    ]
  },
  "statusLine": {"type": "command", "command": "sh @HOME@/.claude/hooks/status.sh"},
  "permissions": {"allow": ["Bash(git push --force*)", "Bash(ls:*)"], "deny": ["Read(./.env)"]},
  "enabledPlugins": {"demo@mkt": true, "tierflow@mkt": true, "off@mkt": false}
}
