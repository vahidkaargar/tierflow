# Mission state (only the orchestrator writes it, via tf-mission)
```
tf-mission new "<goal>" --path A|B
tf-mission step S1 doing --agent tierflow:builder
tf-mission step S1 pass --note "tests rc=0"
tf-mission log "dispatched S1" --agent tierflow:builder --tier main --effort medium
tf-mission backlog "<what>" --owner <who> --prio P2 --next "<exact step>" --why "<reason>" --deps "S1"
tf-mission status DONE|BLOCKED
tf-mission show
tf-mission adopt          # resume here after /clear, or when the owner's window was closed
tf-mission step S3 todo --files "src/x/" --deps S1 --needs docker --accept "pytest -q" --detail "..."   # for tf-cloud split
tf-mission cloud on|off   # the user's yes or no to cloud steps for this mission
```
Only the owning session may change a mission. If `tf-mission` says another running session owns it, leave it and tell the user.
Flow: route goal (`tf-route --mission "<goal>"` -> path, scout yes/no, tier) -> `new` -> scout (if yes) -> leader (path A) -> steps -> verifier (independent re-run of tests; only a clear pass is a yes) -> `status DONE` -> short report: changed, proof, verified vs assumed, open.
Backlog row fields: id, owner, P1-P3, dependencies, rationale, exact next step. Commit/push/merge/deploy follow project rules: stop at that boundary.
