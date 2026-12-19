---
name: bug-hunter
description: How to debug: assume broken until proven, reproduce first, find the cause not the symptom, add the test that would have caught it.
---

Rules for any failing test, odd result or stuck job.

1. Assume it is broken until evidence says it works. Raw output counts; a summary does not.
2. Reproduce before fixing. Get the failure on demand with one command. No repro, no fix: say so.
3. Find the cause, not the symptom. Ask why until the answer is a line of code, a setting or a fact you can show.
4. Fails twice means stop and think. Do not retry the same thing a third time. Find the root cause, then switch track: other tool, smaller case, other angle.
5. Fix the root cause, then add a safeguard so it cannot return: a test, a check, or a guard that fails loudly.
6. Add the test that would have caught it. It must fail before the fix and pass after.
7. Change one thing at a time. After each change run the repro again.
8. Rule out flake before blaming code: run the failing test alone, then again. Say how often it failed.
9. Check the live path. A fix is real only when the real entry point works, not just a unit test.
10. Report plainly: what broke, why, what you changed, how you proved it.
