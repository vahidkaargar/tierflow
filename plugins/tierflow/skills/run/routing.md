# Routing
`tf-route "t1" "t2"` -> `N tier=<fast|main|deep> role=<tierflow:...> effort=<low|medium|high> src=<rules|router>`. Max 12 tasks per call. Single obvious task: skip routing, use builder/medium.

| tier | role | use |
|---|---|---|
| fast | scout (read-only), sprinter (mechanical, max 3 files) | questions, lookups, summaries, renames, config values |
| main | builder, verifier | features, fixes, tests, multi-file edits, checks |
| deep | leader (plans only) | tasks that ask for a plan, design, blueprint or DAG; hard non-read-only work |
| session | none | images, input > ~150k tokens: do it in this session |

## No Bash? Route by hand (same rules as tf-route)
If `tf-route` cannot run (sandbox error, blocked), do not guess from earlier answers. Apply, first match wins:
1. image/screenshot words, or input >~150k tokens -> `session` (no agent)
2. ASKS for a plan or design ("draft a plan", "design a limiter"; not "add a plan field") -> leader, effort high
3. read-only question (summarize, explain, list, find, why, how, review, risk) -> scout; effort high if it is hard (security, architecture), else low
4. mechanical (rename, typo, format, constant, docblock, comment) and not a bug -> sprinter, low
5. hard non-read-only (security, auth, vulnerability, authentication, race condition, deadlock, cross-repo) -> leader, high
6. else -> builder, medium
Opus: no role uses it by default. Pass `model: opus` only when the human asks for it, or when model tiers print it.
Say in one line that routing was by hand.

- Profile `claude` (default): rules only, no network. Profiles `gateway`/`9router`: a small router model refines tier; rules for read-only/vision/long always win; any error falls back to rules.
- A hard QUESTION (explain, review, why, risk) is read-only: scout with effort high, not leader. The leader returns a blueprint/DAG, never a direct answer.
- Escalate one step on evidence (2 failures): fast -> main -> deep. `leader` never implements: a builder does.
- Agent tool: `subagent_type` + `effort`. No `model` (except `model: opus` when the human asks). Model per role comes from the profile (Claude aliases haiku/sonnet/opus, optionally remapped by env, see /tierflow:setup).
- Privacy: summaries only to the router; text is redacted but do not send secrets, customer data, raw logs or code.

## Model tiers (optional, `tf-setup model-tiers duet`)
Off by default. When on, `tf-route` adds `model=<haiku|sonnet|opus> kind=<...>`; pass `model` to the Agent tool.
| kind | default (duet) | from |
|---|---|---|
| plan | opus | leader, or a builder task that writes a spec |
| review | opus | hard read-only question, or a review/audit |
| impl | sonnet | builder; a sprinter task that touches many files |
| verify | sonnet | verifier that judges results |
| mech | haiku | sprinter, easy scout lookup, test runs, lint fixes, log summaries |
Size (`--size s|m|l`, else from paths and words like "all", "across") only moves mech up to impl.
A failed check: `tf-route --fails <n> "<task>"` moves the model up one tier per failure, capped at opus.
Change the map: `tf-setup model-tiers custom --review sonnet` (values haiku, sonnet, opus). `TF_TIERS=off` disables for one call.
