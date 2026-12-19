# Roles
All workers follow receipts.md, never write the mission, never edit settings.
- **scout** (fast, read-only: code graph, Read, Grep, Glob): answers questions, maps files, finds the test command. Without a graph index it falls back to bounded grep across all languages present and reports `CONFIDENCE: low (no index)`; treat its "missing" claims as unproven then.
- **sprinter** (fast): one mechanical step, max 3 files. Give it the exact file list (from a scout grep for renames). Replies `ESCALATE:` if it needs design.
- **builder** (main): one non-trivial step. Replies `ESCALATE: read-only, use scout` for pure questions.
- **verifier** (main, no writes): runs acceptance commands first, then reviews only what commands cannot prove. For renames it also greps for leftover old names and runs every entry point.
- **leader** (deep, read-only): blueprint + DAG for complex missions; re-plans after a circuit break.
Dispatch mapping: path A = scout -> leader -> builders/sprinters -> verifier. Path B = one worker -> verifier only if risky.
