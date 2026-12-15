# TierFlow worker rules (cloud sessions)

Your brief is short on purpose. These rules are the rest of it. Read them once, then work.

## Start
1. Run `bash .tierflow/bootstrap.sh` once. It prints `BOOTSTRAP ok` or `BOOTSTRAP missing=<tools>`.
2. Read only the files the brief names and the files you must change. No repo-wide reading.

## Scope
- Edit only the paths in the brief's `Edit only:` line. A folder covers everything below it.
- Other steps change other files at the same time. Never touch anything else.
- If the step cannot be done inside those paths, stop: result `blocked`, reason in `blocker`.

## Checks before you push (in this order)
1. Every command in `.tierflow/capabilities.json` `fast_checks` (build, lint, typecheck).
2. The brief's `Accept:` command.
3. The mapped tests for the files you changed: `tf-doctor tests --files <a,b>` prints them
   (if `tf-doctor` is missing, run the tests next to those files). Never the full suite.
4. Pipe long output through `tail -n 40`.
A check that needs Docker, services or hardware you do not have: do not fake it; list it in `assumed`.
`verified` is `yes` only when every check you ran passed with rc 0.

## Git
- Work on the branch the brief names, from the base it names. Commit, push, open a DRAFT pull request into
  the base, titled `[tf <mission> <step>] <short summary>`. Never merge it and never push to the base.

## Receipt (required)
Write `.tierflow/receipts/<mission>/<step>.json`, commit it on your branch with the change:
```json
{"v": 1, "mission": "<mission>", "step": "<step>", "result": "done|partial|failed|blocked",
 "verified": "yes|no", "checks": [{"cmd": "<command>", "rc": 0, "secs": 12}],
 "files": ["<path>"], "blocker": "", "assumed": [], "model": "<your model>", "turns": 0, "wall_min": 0,
 "env": {"tierflow": "<tf-doctor probe>", "python": "...", "node": "..."}}
```
Fill `env` from `tf-doctor probe --json` (keys tierflow, python, node, npm, uv, gh, git) when it exists.
Start the PR body with these lines, literal keys, 15 lines at most:
```
STEP: <step> | RESULT: done|partial|failed|blocked
FILES: <path:lines>
CMDS: <cmd> -> rc=<n>
VERIFIED: <what raw output proves>
ASSUMED: <not proven>
WORKER-VERIFIED: yes|no
TF-STEP: <mission>/<step>
```
If `verified` is yes and `gh` works here, add the label `tf:verified` to the pull request.

## No back-and-forth
Ask nothing. Blocked or unsure: write the receipt with `result: blocked` and the reason in `blocker`,
push, open the draft PR, stop. Once the draft PR is open, end the session: do not watch the PR, CI or reviews.

## Never
Never read, print or ask for secrets, keys or tokens. Never deploy or release. Never change CI, hooks,
permissions or settings files unless the brief's paths name them.
