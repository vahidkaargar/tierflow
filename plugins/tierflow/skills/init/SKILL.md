---
name: init
description: Guided first-run setup. Runs tf init and shows exactly one step per message. Use with /tierflow:init.
disable-model-invocation: true
---

Goal words (may be empty): $ARGUMENTS

Walk the owner through setup one step at a time.

1. Run `tf init` (with `done`, `back`, `reset` or `goal "<text>"` when the owner says so). It prints one step: `[Step X/5]`, Action, Check, Reply.
2. Show that one step to the owner in plain words. Never show the next step early. One step per message.
3. Wait for the reply. On done run `tf init done`; on a problem run `tf init back` and explain in one line.
4. Presets (careful, normal, autopilot) need the owner at a terminal and a typed word. Never run `tf init preset ...` yourself; print the line for the owner to run.
5. Never ask for secrets in chat. Never edit settings files; print one owner-run line instead.
6. After Step 5 report in short plain words: what was found, what is set, what runs now.
