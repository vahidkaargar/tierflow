---
name: doctor
description: Check the tierflow install, profile, API reachability, env mapping and hooks. Prints fixes, changes nothing. Use with /tierflow:doctor.
disable-model-invocation: true
---

Read-only health check. Never change settings, never print or ask for keys.

1. Run these (each may fail; report, do not retry): `tf-setup show`, `tf-setup detect`, `tf-route --check`, `tf-setup ping` (gateway: a 502/429 means the provider behind a combo is out of quota, not a tierflow bug), `tf-launch --print`, `tf-cloud check` (rc 1 only means cloud steps are off; local work is fine), `tf-setup model-tiers show`, `tf-doctor probe` (also lists optional tools, MCP server names and plugin names, never values; the session-start background chain saves it to `env-probe.json`), `tf-doctor parity` (rc 1 = drift between this machine, the capability file and the newest cloud receipt; "no cloud probe yet" is fine before the first cloud step), `tf-metrics anomalies`, `tf-tune show`, `command -v tf-route tf-mission tf-setup tf-launch tf-cloud tf-bridge`, `cat ~/.claude/tierflow/hooks-mode`, `tail -n 5 ~/.claude/tierflow/hook-log.jsonl`.
   What `hooks-mode` means: `warn` is not "off": warn mode still denies agent edits of Claude settings files in every session. In the session that owns an active mission it also denies the orchestrator's own edits and built-in `Workflow` names. The other checks (generic agent type, call-level model, untyped Workflow script, verifier writes) only warn; `block` denies those too. Never report that warn mode blocks nothing.
2. If Bash itself fails (e.g. `apply-seccomp ... setgroups`): say the Bash sandbox is broken here. The human can turn it off with `/sandbox` (their security choice). Routing still works from routing.md without `tf-route`.
3. Report as a short table: item, status, fix. Typical fixes:
   - custom `ANTHROPIC_BASE_URL` with empty alias vars -> `tf-setup gateway ...` then start with `tf-launch`
   - login screen in a terminal on a gateway -> start with `tf-launch`
   - "Blocked by auto mode" on `tf-route` or agent spawns -> `tf-setup perms`, then the human runs `~/.claude/tierflow/apply-perms.sh`; or Shift+Tab out of auto mode
   - HTTP 400 from auto mode's check on a gateway -> leave auto mode for the run
   - `[1m]` / `unrecognized_model` on gateway ids -> `CLAUDE_CODE_DISABLE_1M_CONTEXT=1` (tf-launch sets it)
   - `tf-cloud check` says a branch is not pushed -> the human pushes it when they want cloud steps; `gh` missing -> install and `gh auth login`; to turn cloud steps off: `tf-cloud mode off`
   - hook log shows many `H1` rows -> orchestrator is dispatching generic agents; re-run `/tierflow:run`
4. End with `wrap_up` (if that tool does not exist, a short summary): what is healthy, what the human must do, at most one question.
