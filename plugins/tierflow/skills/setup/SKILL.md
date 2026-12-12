---
name: setup
description: Choose where tierflow gets its models. Default is Claude models (no setup). Optionally connect a live API (openrouter.ai etc.) or free 9router. Use with /tierflow:setup.
argument-hint: "[claude | gateway | 9router | doctor]"
disable-model-invocation: true
---

Goal: pick a provider profile. Default = Claude models, zero setup. External API and 9router are OPTIONAL. Change only `$TF_STATE` via `tf-setup`; never edit Claude settings files (print a script, the human runs it). Never ask for or print keys: the human sets `TF_KEY` in their own environment or secret store.

## Flow
1. `tf-setup show` and `tf-setup detect`. If detect prints a mismatch (custom `ANTHROPIC_BASE_URL`, empty alias vars), the default Claude profile will 403: lead with branch A and pre-fill its base URL.
   Then Arg given -> jump to that branch. Else ONE `AskUserQuestion`:
   - "Claude models only (Recommended, nothing to set up)" -> `tf-setup claude`. Done.
   - "Add an external API (optional)" -> branch A.
   - "No paid API: free local 9router (optional)" -> branch B.
2. **Branch A, live API** (openrouter.ai or any OpenAI-compatible `/v1`). Ask in one batch: service/base URL, and "key already in TF_KEY?" (if no: tell them to `export TF_KEY=...` or use `secret-tool store --label TF_KEY service TF_KEY account "$USER"`, then wait). Then `tf-setup gateway --base <url>`, `tf-setup models` (list), propose fast/main/deep models (cheap / balanced / strongest) with one recommended set, confirm, then `tf-setup gateway --base <url> --fast X --main Y --deep Z --verify`, then `tf-setup ping` (1 token per tier: `--verify` only lists models, `ping` catches 502/429/403). A failing tier on a gateway usually means the provider behind that combo is out of quota: pick another model for that tier and re-run.
3. **Branch B, 9router** (free providers, no paid key). Check `node -v` and `npm -v`. Give the human these commands to run themselves (do not run installs without their go):
   `npm i -g 9router` then `9router` (dashboard http://localhost:20128). In Dashboard -> Providers connect a free provider (e.g. Kiro AI or OpenCode Free). Run `tf-setup combos` and show its list: combos have no documented API, so the human creates `tf-fast`, `tf-main`, `tf-deep` in Dashboard -> Combos (ordered fallback lists, free models first). Re-run `tf-setup combos` until none say [missing], then `tf-setup 9router --fast tf-fast --main tf-main --deep tf-deep --verify`.
4. Profiles other than claude need env mapping so agent aliases hit the API models: `tf-setup env` writes `$TF_STATE/apply-env.sh`; tell the human to review and `source` it (or put the lines in their shell profile), then restart Claude Code. The script also sets `CLAUDE_CODE_DISABLE_1M_CONTEXT=1` and `CLAUDE_CODE_MAX_CONTEXT_TOKENS` so gateway ids never get a `[1m]` suffix or a wrong window. Optional, to silence the `unrecognized_model` line: add `"modelOverrides": {"claude-opus-5-5": "think"}` to the human's settings (human edits it).
4b. **Permissions** (only if the human hit "Blocked by auto mode" on `tf-route` or on spawning `tierflow:*` agents): `tf-setup perms` writes `$TF_STATE/permissions.json` with allow-rules (`Bash(tf-route:*)`, `Read(<kit>/**)`, `Agent(tierflow:<role>)`). The human merges them into their own settings; we never edit settings. Say plainly it is unverified that auto mode honors them for agent spawns.
4c. **Launch** (gateway/9router): the terminal `claude` shows a login screen without a token. Tell the human to start Claude Code with `tf-launch` (sets base URL, alias map, no-1M vars and the token from `TF_KEY`/secret-tool; never prints the key). Optional `tf-setup dotenv` writes a key-less `.env`. The desktop app needs the env set in the shell or app config that launches it.
4d. **Known prompts**: a new folder asks "trust this folder" and "read outside working directories" (the human answers; "Yes, but ask again" is the narrow choice). On a gateway, auto mode's safety check can fail with HTTP 400 or block agent spawns: advise Shift+Tab out of auto mode for the run, or `tf-setup perms`. Never answer these for them.
5. **doctor**: run `tf-route --check`, `python3 --version`, `command -v tf-route tf-mission tf-setup tf-launch`, `tf-launch --print`, show hooks mode (`cat $TF_STATE/hooks-mode`). Print fixes only.
6. End with `wrap_up` (if that tool does not exist, a short summary): profile now, what the human must still do (env, restart), at most one question. Remind: remove any time with `tf-setup claude`.
