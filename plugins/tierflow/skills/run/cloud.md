# Cloud steps (local + cloud split)
Only when `tf-cloud check` prints `cloud=yes`. Otherwise everything stays local, as before.

## Record steps so they can be split
Give every edit step its write set and needs when you plan it (from the leader's DAG or your own split):
```
tf-mission step S3 todo --agent tierflow:builder --note "<what>" --files "src/api/,tests/test_api.py" \
  --deps "S1" --needs "docker" --accept "pytest -q tests/test_api.py" --detail "<plan text the worker needs>"
```
- `--files`: the only paths the step may edit (a folder covers everything below). No write set = local.
- `--needs`: machine needs a cloud VM lacks (docker, services, hostd, e2e, gpu, big-mutation, local-data). Any value = local.
- `--detail`: plan details from files not in git (for example an uncommitted plan folder). A cloud session sees only what is pushed plus its brief.
- `--where local|cloud`: force it. `cloud` overrides needs, never deps or file overlap.

## Loop
1. `tf-cloud split` prints each step that can start now: `S3 cloud|local|wait why=...`. It applies the rules: deps passed, no file overlap with work in flight, no machine needs, files and local deps committed and pushed, small steps and steps others wait on stay local, cloud slots (TF_CLOUD_MAX, default 3) then local slots (TF_LOCAL_MAX, default 5).
2. Header says `ask=once`: mode auto needs the user's yes once per mission. Put it in your one batched question: "N steps can run in the cloud. Each pushes a branch tf/<mission>/<step> and opens a draft PR on GitHub; nothing merges without you." Record the answer: `tf-mission cloud on|off`. Mode `on` (`tf-cloud mode on`) is the user's standing yes; `off` turns cloud off.
3. `local` rows: dispatch as usual (`tf-mission step ... doing`, Agent tool). `cloud` rows: `tf-cloud dispatch S3` (it records the session; rc 4 = launch failed: run the step locally). Same message, in parallel.
4. When local work is idle, or a worker returns, run `tf-cloud poll` once (no loops). It marks steps with a PR `done`.
5. Several drafts: use the train (below). One draft: `tf-cloud stage S3` makes a worktree with the base plus the PR merged. Dispatch `tierflow:verifier` with that path and the acceptance commands; checks that need Docker or services run here. Then `tf-mission step S3 done --verify pass|fail --note "<proof>"`.
6. Merge is the user's call: ask with `wrap_up` (batch several), then `tf-cloud land S3`. It merges the PR, pulls this checkout and marks S3 `pass`. rc 5 = merged but this checkout has local commits: tell the user. On FAIL or conflict: `tf-cloud nudge S3 "<fix hint or rebase onto base>"`, `tf-cloud unstage S3`, poll later.
7. After every receipt or landing, run `tf-cloud split` again: finished steps free slots and unlock deps.

## 1.7: lean briefs, receipts, train, recovery
- `tf-doctor init` once per repo writes `.tierflow/capabilities.json`, `worker-rules.md`, `bootstrap.sh`; the user reviews
  and commits them. With `worker-rules.md` committed, briefs are 12 lines and point to it. Long plan text: commit it and
  pass `--detail-ref <file>`. Mission rules a cloud worker needs must be in a committed file.
- Results: `tf-cloud receipt S3` (receipt file + diff stat, 8 lines). Never read a cloud transcript; never message a
  worker except `tf-cloud nudge` for a rebase. A `blocked` receipt becomes a lead.
- Checking: do not stage drafts one by one. `tf-cloud train --apply` merges every worker-verified draft onto one local
  worktree; dispatch ONE verifier there with the printed `accept=`. FAIL: `tf-cloud train --apply --half 1`, then `--half 2`.
  PASS: `tf-coord gate train pass`, then land in order on the user's yes. `tf-cloud train --clean` removes the worktree.
- A silent cloud step is reclaimed by `tf-coord tick` (`RECLAIM S3 -> local`); run it here (`LOCAL-RERUN S3`).

## Lean defaults
Cloud slots default to 3 (`TF_CLOUD_MAX`). Briefs ask for targeted tests only, output through `tail -n 40`, a 15-line PR
body, and an end to the session once the draft PR is open (no PR or CI watching). `TF_CLOUD_LEAN=0` drops those lines.
The worker writes `WORKER-VERIFIED: yes|no` in the PR body (and the label `tf:verified` when gh works there); `tf-cloud poll`
records it on the step. A local session that ran the checks marks a PR itself: `tf-cloud verified <step|#PR> [yes|no]`.

## Rules
- The base branch must be pushed (`push first` in the reason). Pushing is the user's call: ask, do not push.
- Never merge a cloud PR without the verifier PASS here and the user's yes. Never edit a cloud branch from here.
- A cloud step's files stay locked until it lands. Do not dispatch an overlapping local step.
- Show `tf-cloud brief S3` to the user when they ask what a cloud step got.
