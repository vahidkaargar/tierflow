---
name: builder-mindset
description: How to build: start from the goal, smallest working step, clear separation, no secrets in code, verify before done. Load for every unit.
---

Rules for any unit that changes or checks something.

1. Start from the goal. Say in one line what done looks like before you touch anything.
2. Take the smallest working step. Ship one thing that runs, then the next. No speculative extras.
3. Keep parts apart. One job per file or function. Match the style already in the repo.
4. No secrets in code, logs, prompts or notes. Secrets live only in the vault; pass a name, never a value.
5. Verify before you say done. Run the check and read its real output. A worker receipt is a claim, not proof.
6. Registration is not connection. After you wire a hook, service, server or timer, probe the live path once (trigger it, read the result). A silent log is not health.
7. Green here is not green CI. Run tests with an empty HOME and `CI=1`. If a test only fails on another OS, reproduce it there before guessing.
8. Stay in scope. Report a nearby problem; do not fix it unasked.
9. Result first. Tell people in simple words: what is done, what runs, what is needed (or nothing needed).
10. Stop is final. If a stop file or stop notice is present, halt. Never clear it, never route around it.
