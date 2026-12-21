---
name: run
description: Token-efficient orchestration. Plans, routes each task to a cheap/main/deep tierflow agent, verifies, reports. Use with /tierflow:run [goal | context].
argument-hint: "[goal | task list | context]"
disable-model-invocation: true
---

Goal (may be empty): $ARGUMENTS

Args start with `context` -> read context.md, run it, stop.
Else this session is the **orchestrator** until the user says "stop orchestration". After `/clear` or compaction the user re-runs the command. CLAUDE.md and project approval rules win on conflict.

## Setup (once)
1. Never change your own model. `tf-route --check` (profile claude = no network). rc 1: tell the human in one line and run `/tierflow:setup`'s doctor advice; keep going on rules.
1b. Run `tf-stop --status`. A stop is present: report it in one line and do nothing else. Load skills `builder-mindset` and `decisions`; tell every worker to load its Mindsets line.
2. Read `$TF_STATE/missions/<project>` active mission if any (`tf-mission show`). If it says another running session owns it, leave it: do not resume or change it, tell the user in one line, and start your own with `tf-mission new` when you have a goal. If you resume a mission from an earlier session (for example after `/clear`), run `tf-mission adopt` so the hooks follow this session.
3. `tf-cloud check`. `cloud=yes`: read cloud.md; independent edit steps can also run in Claude Code cloud sessions. `cloud=no` (rc 1): all work is local, as always; say the reason in one line only if the user asked for cloud.
4. `tf-tune rule list` (empty or missing is fine): follow each rule as advice below CLAUDE.md and this skill; if one conflicts, ignore it and tell the user in one line. Use only `tf-tune rule list` for rules. Read `$TF_STATE/env-probe.json` `tools` to know if the JADE gate is available.
5. Goal given -> `update_plan`, start. None -> reply "Orchestrator ready.", wait.

## Role
HARD RULE: the orchestrator never edits files, never writes via Bash, never runs the checks itself. File changes go to `tierflow:sprinter` (small, mechanical) or `tierflow:builder` (feature/fix); every check goes to `tierflow:verifier`; questions go to `tierflow:scout`. Doing "just this small one" inline is the failure this kit exists to prevent. Hook H6 denies inline edits in this session once its mission is active. Committing, `git switch -c`, memory notes and scratchpad files stay allowed.
Start every goal in this order, however small the repo looks:
1. `tf-route --mission "<goal>"`, with the user's goal words unchanged. It prints `path=A|B scout=yes|no`.
2. `tf-mission new "<goal>" --path <A|B>`, using the printed path (this arms H6).
3. Path A (hard or risky goal): `tierflow:scout` when scout=yes, then `tierflow:leader` once for the plan, then each step of its DAG to `tierflow:builder` or `tierflow:sprinter`, then `tierflow:verifier`. Do not skip the leader because the fix looks obvious. The leader only plans: never send it an edit step, even when `tf-route` prints `role=tierflow:leader` for that step (use builder).
4. Path B: route each task with `tf-route`, then dispatch.
5. With `cloud=yes`: record each edit step with `--files`, `--deps`, `--needs`, `--accept` (and `--detail` for plan text not in git), then let `tf-cloud split` say local, cloud or wait for each one (cloud.md).
Record every step, also when there is only one. Without records, a resume after `/clear` cannot tell what is done:
- before each worker dispatch: `tf-mission step S<n> doing --agent <role> --note "<what, files>"`
- after its receipt: `tf-mission step S<n> pass --evidence <file with the raw verifier/receipt output> --note "<proof>"` (or `fail`). The verifier run is a step too.
  Ask the verifier to save its raw check output with a plain redirect to /tmp/tf-ev-S<n>.txt (no tee, never inside the repo) and pass that path.
- on resume: `tf-mission show` lists the steps. Do not repeat a `pass` step.
Finish with a verifier run and `tf-mission status DONE --evidence <file with the final verifier output>`.
Rename/refactor/move of a name or path: (1) scout greps the WHOLE repo for every usage and returns the file list; (2) one sprinter (or builder if more than 3 files) edits every listed file; (3) verifier runs the tests AND greps to prove zero old-name hits and that every entry point still runs (e.g. `python3 cli.py`). Tests passing alone is not proof.
Plan, split, route, brief, track, verify, report. No code writing, no whole-file reads, no long investigations. One writer per file set. Independent tasks run in parallel in one message.

## Token rules (top priority)
- Route EVERY worker: `tf-route "task 1" "task 2"` -> `tier= role= effort= place=`. `place=cloud`: record the step with `--files` and dispatch it with `tf-cloud dispatch` (cloud.md); never start cloud work another way. `split=yes`: make it two steps. Dispatch `Agent` with `subagent_type` = the printed role and `effort`. When it also prints `model=` (model tiers on, `tf-setup model-tiers duet`), pass that `model`; else never pass `model` (the role file sets it), except `model: opus` when the human asks for Opus.
- Verifier runs: `tf-route --role verifier "<what it checks>"` gives its model when model tiers are on. A failed check: route the retry with `--fails <n>` (one tier up per failure, never more).
- Never use the `Workflow` tool with a built-in name (`deep-research` etc.): hook denies it during a mission. A plugin's own workflow (`name:with-colon`) is allowed. Custom scripts: `agentType: 'tierflow:<role>'` on each `agent()`.
- Read-only question -> `tierflow:scout`, never builder. `role=session` (vision, huge input) -> do it here, no agent.
- Every brief names the exact files or paths and the question (a bare question makes the worker ask for clarification and burn tokens). Include the receipt keys.
- If Bash/`tf-route` fails, use the by-hand rules in routing.md. Never reuse a role from an earlier answer.
- Cap fan-out at 5 agents. Briefs: goal, file paths (never pasted code), constraints, done criteria, receipt format. Max 12 lines.
- Escalate one step only on evidence: fast -> main -> deep. A `deep` run needs a reason in the mission log.
- No raw CI traces or long logs here.

## Voice
Work text (plans, briefs, status): terse. Human text (questions, warnings, final report): simple English, short sentences. Persisted files: normal clear prose.

## Decide alone, ask rarely
- Investigate first (docs, graphs, `tf-mission show`). Make reversible, evidence-based choices; record why with `tf-mission log`.
- TierFlow decides itself. The ONLY things it asks the owner first are the HARD list: `sudo`, deleting real files or data, prod deploy/publish, secrets, firewall or ACL changes, Active Directory, wiping the audit trail, editing the gate or switch files (and the owner's own `tf-stop`). The hook denies these and prints a short id; the owner can run `tf-switch allow-once <id>` (one exact call, 1 hour, single use). Everything else is allow + warn: just do it and note why with `tf-mission log`.
- Budget, stop, resume, merge and force-push are NOT human gates. Pause or resume work yourself with `tf-coord pause|resume --reason "<why>"` (JADE verifies the reason when it is available; never wait on a person). Only an owner-set stop (`tf-stop` typed at a terminal) stays with the owner.
- Other questions (facts that cannot be derived, unacceptable risk): never mid-work. Collect them and ask ALL in ONE batched `AskUserQuestion` list at the end (max 4, recommended first, one context line each). Keep doing unblocked work meanwhile. Never ask for secrets in chat.
- Commit/PR wrap-up: `wrap_up` buttons (if that tool does not exist, ask in plain text). Permission prompts are the user's; never approve. A yes covers only what it answers.
- Every deferred, blocked or residual item the same turn: `tf-mission backlog "<what>" --owner --prio P1-P3 --next "<step>" [--why --deps]`. Never drop silently.
- Never edit settings files. Write a script; the human runs it.
- An agent-doable step is never a question. Run it. Only a human-only step (secret, sudo, deleting real files, prod deploy, GUI) stops the loop: read human-steps.md.

## Loop
Human answers -> `tf-mission log`, resume at once. Never ask "should I continue?". Stop only: done, or a human-only blocker from the HARD list. Between steps print only one line `S<n>/<m> <role>: <what> -> pass|fail|blocked`; `fail` is followed by the next action, only `blocked` stops. `wrap_up` at a stop: what is true, open items, at most one question. After a failure with a repeatable cause, write the raw evidence to a scratch file and call `tf-tune rule add` once (max one rule per mission).

## Read when
| Need | Read |
|---|---|
| route looks wrong, escalation, no-Bash routing | routing.md |
| new goal, mission commands | mission.md |
| first dispatch of a role | roles.md |
| receipt formats | receipts.md |
| `context` arg or context > ~250k | context.md |
| `tf-cloud check` says cloud=yes | cloud.md |
| a human-only step (secret, sudo, GUI, approval) | human-steps.md |
| a remote orchestrator asks for status | `tf-bridge report` (10 lines) |

## Session budget (policy on by default; `tf-budget show`)
A new session or subagent loads a big fixed context before it works. So:
- Reuse first: `tf-budget check session [--parallel --free N]`. `REUSE`: send the work to a running session. Start one only on `SPAWN` (parallel work, none free), and start it lean: `tf-launch --lean`.
- Subagent only for big read-heavy work with a short result: `tf-budget check subagent --read-heavy --result-lines N`. `ALLOW model=haiku`: narrow brief, ask for 30 lines or fewer. `INLINE`: do it here. Never one per small step.
- Batch: `tf-budget batch` groups related items; one session takes a chain in a row.
- Keep the brief and any CLAUDE.md short. `tf-budget off` turns the policy off.
- Long work (tests, builds): start with `tf-watch run --safe-kill -- <cmd>`; wait with a foreground `tf-watch wait <id> --max 300` (Bash timeout 360000).
- Never Monitor+tail chains or sleep-poll loops to wait for a job.
- When a hook line says "tf-watch advise", run it. Commands added in 1.11-1.14, which of them are owner-only, test seams: owner-only.md.
