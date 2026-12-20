---
name: system-design
description: How to design: 2-3 options with one tradeoff each, pick one, plan for failure, rollback and growth, small replaceable units.
---

Rules for any plan, split or architecture choice.

1. Name 2-3 options. Give each one line of tradeoff. Pick one and say why.
2. Make small, replaceable units. Each has one job and a clear input and output. Steps that run together never share files.
3. Design for failure. For each step ask: what if it hangs, fails or runs twice? Make repeats safe.
4. Design for rollback. Every change has a way back that you can name before you start.
5. Design for growth, not for a guess. Leave room for the next need; build only what the goal needs today.
6. Prefer what exists. Reuse a tool, pattern or unit already in the repo before adding a new one.
7. Fewest steps that work. Read-only questions go to a scout, not a builder.
8. Name what you could not check. Mark guesses as guesses, with what would confirm them.
9. Keep the human line short: result, one recommended action, what follows each answer.
