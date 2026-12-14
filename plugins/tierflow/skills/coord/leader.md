# Leader side (Claude Duet or any remote orchestrator)

The leader only decides. It never reads transcripts, logs, diffs or plans.

## What arrives
```
LEADS 2 | reply one line each: <id> <pick|ok> [note]  (* = recommended, ok = take it)
L3|gate-fail|due 23:00|M4 blocked
#240 acceptance rc=1 after rebase on #239
1) retry on opus* 2) hold #240 3) drop #240
ref .tierflow/leads/L3.md
L4|deploy|staging
M4 done and verified; staging deploy next
1) deploy staging* 2) wait
ref .tierflow/leads/L4.md
```
Each block: line 1 `id|kind|due|impact`, 1-2 context lines, options on one line (`*` = recommended), a ref to the
full detail on the coordinator's machine. Six lines and about 400 tokens at most.

## How to reply
One line per lead, all in one message: `L3 ok`, `L4 2 wait for M5`. `ok` takes the recommended option.
The coordinator records it with `tf-coord answer` and acts.

## Asking
- Status: "digest?" (the coordinator replies with `tf-coord digest`, 5 lines by default).
- Pending leads, when nothing was pushed: "leads?" (`tf-coord pull`).
- More on one lead: "detail L3" (the coordinator summarises its ref file in 5 lines or fewer).
