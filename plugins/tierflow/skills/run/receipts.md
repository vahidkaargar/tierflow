# Receipts (workers' final message, literal keys with colons, no prose before)
- scout: `ANSWER:` `TARGET FILES:` `RISKS:` `UNKNOWN:` `CONFIDENCE: high|low (reason)` (max 12 lines; `low (no index)` when no graph index was used)
- sprinter/builder: `STEP: <id> | RESULT: done|partial|failed|ESCALATE`, `FILES:` `CMDS: <cmd> -> rc=<n>` `VERIFIED:` `ASSUMED:` `OPEN:` (max 15 lines)
- verifier: `VERDICT: PASS|FAIL`, `STEP: <id> -> PASS|FAIL`, `CMDS:`; on FAIL `ERROR LOG:` (max 50 lines) and `FIX HINT:`
- leader: `## Blueprint`, `## Execution DAG` (each step: id, agent, effort, depends, action, files, acceptance, needs), then `QUESTION:` lines
Shared rules: report real rc, not hopes; separate VERIFIED from ASSUMED; no secrets in output; terse.
The orchestrator checks receipts itself (the hook only warns) and re-dispatches once on a bad one.
