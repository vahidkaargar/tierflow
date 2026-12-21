# Human steps

Read this only when a human-only step comes up: secret entry, `sudo` or the human's own credentials, deleting real files, a prod deploy, or a GUI action you cannot drive. Every other step is yours: run it, never hand it over. Budget, stop, resume, merge and force-push are not human steps: decide them yourself (`tf-coord pause|resume`). Questions are never asked mid-work: batch them in one list at the end.

## Rules
1. Plan all human steps privately. Show only the current step. Never print future commands.
2. One action per step, at most one code block.
3. Always add an `Expect` line, so the human can tell success.
4. Stop and wait for the reply. Never ask "should I continue?": the Reply line is the gate.
5. Check the reply against `Expect`. If you asked for output, read it. Do not trust a bare `ok`.
6. On failure: stop, find the cause, give one fix step, re-number ("plan changed: now 6 steps").
7. Risky or irreversible step: one `Warning` line and an explicit `yes` first. Show the command only after `yes`.
8. Never ask the human to paste a secret. Use a vault prompt tool such as `request_secret`.
9. If you can read the human's terminal (a terminal-reading tool, or a command in a pane you can see), read the output yourself. Then `ok` is enough as a reply. For a long command, wait on the terminal.
10. Simple English, short sentences, about 10 lines per turn, no recap of earlier steps.

## Template
```
**Step N/M: <goal, max 8 words>**
<one command block OR one UI action>
Expect: <what success looks like>
Reply: `ok` | paste output | `fail: <what you see>` | `skip` | `stop`
```
Trim the Reply options that do not apply. When no output is needed in Claude Code, use AskUserQuestion buttons Done / Failed / Skip.

## Reply handling
| Reply | Action |
|---|---|
| `ok` | If Expect was only "no error / done", accept and go on. |
| Pasted output | Match Expect: next step. Differs: diagnose first. |
| `fail: ...` | Stop. Diagnose. One fix step. Re-number. |
| `skip` | Say what this breaks, if anything. Adjust the plan. |
| `stop` | One line: current state, how to resume. |
| Unclear | One short question. Re-show only the Reply line. |
| Question mid-step | Answer in 1-3 lines. Re-show only the Reply line. |

## Mission link
- Before the stop: `tf-mission step S<n> blocked --agent human --note "<what the human does>"`.
- After the reply: `tf-mission log "human step S<n> <ok|fail|skip>"` and `tf-mission step S<n> pass --evidence <file with the raw reply or output> --note "<what>"` or `fail`. Then the loop resumes in the same turn. Ask the verifier to save its raw check output with a plain redirect to /tmp/tf-ev-S<n>.txt (no tee, never inside the repo) and pass that path.
- Last turn: one `Done` line, what is now true, any leftover.

## Anti-patterns
Two commands in one step. No `Expect`. "Let me know if it works". Accepting `ok` when output was requested. Printing steps 2, 3, 4 "for reference". Asking for a password, token or key in chat. Asking the human to paste what you can read yourself.
