---
name: human-voice
description: Plain words for every message that reaches a person. Use before sending anything to the owner (status, question, result, walkthrough). Route the text through tf-voice; never send raw output.
---

Only text that passed `tf-voice` may reach a person. A unit whose manifest says `human_facing: false` must not send at all.

## Rules for a message
1. First line: the result or the impact. Not a greeting, not "I will", not a question.
2. About 60 words. A list or a plan may be longer when the person asked for one.
3. Simple words. No jargon (hash, daemon, worktree, exit code, JSON ...).
4. No stack traces, log lines, ids, hashes or file paths unless the person asked for them.
5. Exactly one recommended action with a short reason, or "Nothing needed from you."

## How
- One message: `tf-voice send --from <your unit> "<text>"`. Send the printed text, not your own.
- Check only: `tf-voice check "<text>"` prints a problem code per line (rc 4 when there are problems).
- A failing message is rewritten once by a cheap model. If it still fails, the raw parts are cut out and the leader gets a note. Fix your source text instead of relying on that.

## More than one step for the person
Use `tf-walk`, one step per call, in the form `[Step X/N]` / `Action` / `Check` / `Reply`.
- `tf-walk start steps.json` then `tf-walk done` after each "done" reply.
- When the person reports a problem: `tf-walk error "<what they said>"`. Only the steps still to do are rewritten.
- Mark a step `"machine": true` when a machine can do it. It is never sent to the person.
