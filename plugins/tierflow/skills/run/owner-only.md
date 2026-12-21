# Commands added in 1.11-1.14: what an agent may run
- Read-only or safe for agents: `tf decisions`, `tf registry`, `tf walk`, `tf voice`, `tf fleet`, `tf health`, `tf accept`, `tf wallet`, `tf inventory`, `tf clashes`, `tf improve status`, `tf-undo list|show`, `tf-switch show|log|pending`.
- Owner-only, an agent never runs them (the tool refuses with rc 6): `tf-switch on|off|preset|allow-once|cap|repair`, `tf-land`, `tf-undo <id>`, `tf-fable leader`, `tf-units rollback`, `tf-takeover apply|restore`, `tf-improve enable`, `tf-stop --resume` (for a stop the owner set). Print the command for the owner and go on with other work; do not wait on it.
- Coordinator-owned: `tf-coord pause|resume --reason "<why>"` (agents may run it; it never clears an owner stop). Budget, merge and force-push need no human.
- HARD denies (`sudo`, real deletes, prod deploy, secrets, firewall, AD, audit trail, gate files) print a short id: the owner runs `tf-switch allow-once <id>` for that one exact call (1 hour, single use). Agents never run it.
- Tests and tools read test seams only through tf_gate (TF_TEST=1 plus a `.tf-test-marker` file in a throwaway TF_STATE).
