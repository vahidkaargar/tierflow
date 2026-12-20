# tierflow

A Claude Code plugin that sends each part of a task to the cheapest agent that fits.

`/tierflow:run <goal>` plans the work, routes each step to an agent (`scout` and `sprinter` on a fast model, `builder` and `verifier` on the main model, `leader` for hard planning), checks the result and reports. Progress is saved, so it survives `/clear`.

It works with your normal Claude account. There is nothing to configure.

## Requirements

- Claude Code (tested with 2.1.337)
- `python3` 3.9 or newer on your `PATH`
- macOS or Linux. Windows is not supported.
- Claude Code only. It does not install in claude.ai or Cowork.
- Optional, for [cloud steps](#cloud-steps-optional): a GitHub repository, `git`, the GitHub CLI `gh` (signed in), and a Claude plan with [cloud sessions](https://code.claude.com/docs/en/claude-code-on-the-web)

## Install

Type these two commands inside Claude Code:

```text
/plugin marketplace add vahidkaargar/tierflow
/plugin install tierflow@tierflow-kit
```

Then start a new session. Or run the same from a terminal:

```bash
claude plugin marketplace add vahidkaargar/tierflow
```

```bash
claude plugin install tierflow@tierflow-kit
```

### Let Claude install it for you

Paste this into Claude Code:

```text
Install the tierflow plugin for me.
1. Run: python3 --version   (stop and tell me if it is missing or older than 3.9)
2. Run: claude plugin marketplace add vahidkaargar/tierflow
3. Run: claude plugin install tierflow@tierflow-kit
4. Run: claude plugin list   and check that tierflow is listed and enabled.
Do not change any other plugin or setting. If a command fails, show me the exact error and stop.
At the end, tell me to start a new session and try /tierflow:doctor.
```

## First run

1. Start a new session in your project folder.
2. Run `/tierflow:doctor`. It checks the install and changes nothing.
3. Run a small goal, for example:

```text
/tierflow:run add a --version flag and a test for it
```

If Claude Code asks you to trust the folder or to allow a command, read it and answer yourself.

## What the plugin does on your machine

It adds hooks. Please read this before you install.

| Rule | When | Effect |
|---|---|---|
| Agents may not edit Claude settings files | Every session | Blocked |
| The main session may not edit files or run writing commands itself | Only in the session that owns a running mission | Blocked |
| Built-in named `Workflow` runs | Only in the session that owns a running mission | Blocked |
| Generic agent types, wrong model names, untyped workflow scripts, verifier writes | Generic agents and models: during a mission. Verifier writes: whenever the verifier runs | Warning only |

To turn the warnings into blocks:

```bash
echo block > ~/.claude/tierflow/hooks-mode
```

To get out of a mission, run `tf-mission status DONE` (see [Terminal commands](#terminal-commands-optional)), or ask Claude to close it.

It stores missions and logs in `~/.claude/tierflow`.

With the default profile, tierflow's own tools make no network calls. Cloud steps are the exception: they start Claude Code cloud sessions and call GitHub, and only after you said yes for that mission (see [Cloud steps](#cloud-steps-optional)).

## Commands

| Command | What it does |
|---|---|
| `/tierflow:run <goal>` | Plan, route, build and verify a goal |
| `/tierflow:doctor` | Health check with suggested fixes |
| `/tierflow:setup` | Optional: use an external API or 9router |
| `/tierflow:bridge` | Read-only status session for a remote orchestrator, such as Claude Duet |

## Cloud steps (optional)

When cloud sessions work from your repository, tierflow splits a goal's steps between this machine and [Claude Code cloud sessions](https://code.claude.com/docs/en/claude-code-on-the-web). Without them, nothing changes: every step runs here, as before.

How it decides, for each step that can start:

| Stays here | Goes to the cloud |
|---|---|
| Needs Docker, services, e2e runs, a GPU or local data | An independent edit step with a known set of files |
| Other steps wait on it (a cloud result needs a PR, a check and a merge first) | Nothing waits on it |
| Small mechanical steps, checks and questions | Builder-sized work |
| Its files, or the files of a local step it depends on, are not committed and pushed | Its files and its dependencies are on GitHub |

Steps that would edit the same files never run at the same time. A cloud step gets one self-contained brief (plan details included, so an uncommitted plan folder is fine), works on a branch `tf/<mission>/<step>` and opens a draft PR. Back here, tierflow checks the PR merged onto your branch in a separate worktree, one at a time, runs the checks the cloud could not run, and merges only when you say yes.

You are asked once per goal whether cloud steps may run. To change that:

```bash
tf-cloud mode on     # standing yes: do not ask
tf-cloud mode off    # never use the cloud
tf-cloud mode auto   # default: use it when it works, ask once per goal
```

`tf-cloud check` says whether it works here and why not. The usual reason is an unpushed branch: cloud sessions clone what is on GitHub, so push first. Parallel cloud sessions: `TF_CLOUD_MAX` (default 3).

`tf-cloud dispatch` also works from a non-interactive coordinator session. `claude --cloud` refuses to start without a terminal and has no non-interactive cloud start, so without a TTY tierflow runs it inside a pseudo-terminal, waits for the session id or the `claude.ai/code` URL, then stops the launcher (the cloud session lives on the server). It gives up after `TF_CLOUD_LAUNCH_TIMEOUT` seconds (default 90) and exits 4 with the last output lines; the step then stays to run here. `tf-coord digest` adds one `CLOUD:` line (running, todo and done cloud steps, up to 3 ids with their PR) when the mission has cloud steps.

Cloud briefs are lean by default: the worker runs only the tests for its own files, tails long output, keeps the PR body short and ends its session once the draft PR is open, without watching CI. Set `TF_CLOUD_LEAN=0` to drop those lines.

The worker also writes `WORKER-VERIFIED: yes|no` in the PR body (and adds the label `tf:verified` when it can). `tf-cloud poll` records it. A local session that ran the checks itself marks a PR with `tf-cloud verified <step|#PR> [yes|no]`.

If `<repo>/.tierflow/fast-verify.md` exists, every cloud brief ends with its first 12 lines under `Verification policy:`; without the file the brief is unchanged. `tf-coord rules show` prints `fast_verify=on|off` from `coord-rules.json` (off when the key is absent).

## Model tiers (optional)

By default each agent's role file picks its model, and nothing uses Opus. To pick the model by the kind of work instead:

```bash
tf-setup model-tiers duet    # plan, specs and review: opus. implementation: sonnet. test runs, lint fixes, log summaries: haiku
tf-setup model-tiers custom --review sonnet   # change any kind: --plan --review --impl --verify --mech
tf-setup model-tiers off     # back to the default
```

With tiers on, `tf-route` prints `model=` and `kind=` for each task, and the orchestrator passes that model to the subagent. A wide mechanical change (many files, "across the repo") gets Sonnet instead of Haiku. When a check fails, the retry goes up one tier per failure (`tf-route --fails 1 "<task>"`), never past Opus. Opus costs the most, so `duet` is worth it when plans and reviews decide most of the outcome.

## Bridge mode for a remote orchestrator (Claude Duet)

A remote orchestrator, such as Claude Duet, works best as a manager that asks short questions. Bridge mode gives it a cheap session that answers them without reading transcripts or logs.

1. On the machine with the project, start Claude Code on Sonnet in the project folder (for remote access: `claude remote-control`).
2. Run `/tierflow:bridge`. The session loads nothing and replies "Bridge ready."
3. The orchestrator asks; the bridge answers in 10 lines or fewer from these read-only commands:

| Command | Prints |
|---|---|
| `tf-bridge report` | 10 lines max: state counts, merge-ready, held, blocked, decisions needed, free to start |
| `tf-bridge status` | One line per task (state, local or cloud, PR, local verify, worker verified, gate) and per open PR. Saved to `~/.claude/tierflow/bridge/<project>.txt`; `--cached` prints the saved copy |
| `tf-bridge prs [--base B]`, `tf-bridge pr <N>` | Open PRs, one line each |
| `tf-bridge log -n 5` | Recent commits |

Add `--repo owner/name` to read another repository's PRs. For a PR held on another item, put `GATE: <ids>` in its body or add the label `tf:held`. The bridge never edits, merges, deploys or starts cloud sessions; it sends such requests back to the orchestrator.

## Coordinator mode: leader, coordinator, workers (1.4)

Three roles keep the remote orchestrator cheap:

- **Leader** (Claude Duet or another remote session): only decides.
- **Coordinator** (a Sonnet Claude Code session in the project, `/tierflow:coord`): starts, retries, routes and merges work by rule, and asks the leader only for leads.
- **Workers**: subagents, cloud sessions and other Claude Code sessions.

The coordinator asks `tf-coord decide <kind>` before each action. By default it decides start, retry (up to `retry_max`), route, merge order, merge of a worker-verified PR, label, rebase, nudge and requeue itself. Deploy, spec, security and conflicting gates are always leads, and so is anything that mentions release, production, secrets or auth, and any kind the rules file does not list. Edit `.tierflow/coord-rules.json` (`tf-coord rules init` writes it) to change the rest.

| Command | Does |
|---|---|
| `tf-coord decide <kind> "<line>" [--attempt N]` | `SELF` (rc 0) or `LEAD` (rc 10) |
| `tf-coord did <kind> "<what>"` | Logs a decision it made itself to `.tierflow/decisions.log` |
| `tf-coord lead --kind K --ctx ".." --opt A --opt B --rec 1 [--due T] [--impact ..] [--detail-file F] [--urgent]` | Queues a lead; a repeat inside `dedup_hours` prints `dup <id>` |
| `tf-coord flush [--force]` | The batch due for the leader, or `WAIT <n>m` while the ping cap (`ping_min`, default 30) holds. Urgent leads skip the wait |
| `tf-coord pull` | All unanswered leads, for a leader that pulls |
| `tf-coord answer "L3 ok; L4 2 note"` | Records the leader's one-line replies |
| `tf-coord digest` | Status in `report_lines` (default 5) lines |
| `tf-coord tail -n 40` | Caps worker output from stdin |

A lead block is six lines and about 400 tokens at most:

```
L3|gate-fail|due 23:00|M4 blocked
#240 acceptance rc=1 after rebase on #239
1) retry on opus* 2) hold #240 3) drop #240
ref .tierflow/leads/L3.md
```

**Monitor tick (1.6).** `tf-coord tick --apply` is one pass of the coordinator's loop, 8 lines at most: it polls cloud PRs (the same code as `tf-cloud poll`), retries failed or stuck cloud steps (`TF_CLOUD_STUCK_MIN`, default 90 minutes with no PR) up to `retry_max` and then queues one `gate-fail` lead, and starts the next eligible cloud steps up to the free slots. It prints `LOCAL-HEAVY: LAUNCH|WAIT` for a local step marked `--needs heavy` (`tf-budget load --heavy`: load average below cores+2 and 3500 MB free; `tf-launch --heavy` runs the same check and exits 10 on WAIT) and `TRAIN: #PR ...` when every gate in `train_gates` is `pass` (`tf-coord gate <id> pass|fail|show`). It never merges, never deploys, never launches local work and reads no transcript or log; a step with `--kind deploy` only ever becomes a lead. `tf-coord digest` adds a `LOCAL:` line next to the `CLOUD:` line.

The leader replies with one line per lead: `<id> <pick|ok> [note]`, where `ok` takes the recommended option (`*`). Full detail stays on the coordinator's machine under `.tierflow/` (git-ignored); the leader gets only the ref.

**Sending leads is optional.** If the coordinator session has a tool that messages the leader's chat, it sends each flushed batch there. Otherwise batches go to `.tierflow/outbox.md` and the leader asks for them ("leads?" -> `tf-coord pull`). See [the leader guide](plugins/tierflow/skills/coord/leader.md).

## Session budget policy (1.5, on by default)

Every new session or subagent loads a large fixed context (system prompt, plugins, MCP tools, skills, CLAUDE.md) before it does anything. `tf-budget` keeps that cost down. The policy lives in `~/.claude/tierflow/budget.json`; `tf-budget off` switches it off.

| Command | What it does |
|---|---|
| `tf-budget check session [--parallel] [--free N]` | `REUSE` (rc 0): send the work to a running session. `SPAWN` (rc 10) only for parallel work with no free session |
| `tf-budget check subagent [--read-heavy] [--result-lines N]` | `ALLOW model=haiku` (rc 0) for big read-heavy work with a result of 30 lines or fewer; otherwise `INLINE` (rc 11) |
| `tf-budget batch` | stdin items, grouped by `key:` or `key/`; one line per session, a chain in a row (6 items max) |
| `tf-budget lean [--args] [--keep p1,p2]` | flags for a lean start: no MCP servers, no skills or slash commands, every plugin off except `--keep` |
| `tf-launch --lean` | starts `claude` with those flags |
| `tf-budget record before` or `after`, `tf-budget report` | logs a start's token count from `claude -p ... --output-format json`, and prints the saving |

Measured once in a repository with its own CLAUDE.md, `claude -p "ok"` on Haiku: 50,904 input tokens (cache creation 37,139 + cache read 13,763 + 2) normally, 35,235 lean: 15,669 fewer (31%), and the call cost fell from $0.0076 to $0.0037. An interactive session with many plugins and MCP servers starts higher, so it saves more. The coordinator, bridge and run skills read the policy before they start a session or a subagent.

## Placement, measured budgets and self-tuning (1.7)

**Where each task runs.** `tf-route` adds `place=local|cloud why=<rule>` to every line, with the model and effort for
that side. Deploy, secrets, Docker, e2e, GPU, host daemons and local data stay here (`why=hard:<word>`); small edits stay
here because a cloud session costs more to start (`small`); long or CPU-heavy work that needs only the repository goes to
the cloud (`heavy`), and so does builder work when this machine's heavy slots are full (`busy`). Pass what you know:
`--files`, `--needs`, `--est-min`. `--no-place` prints the 1.6 line.

**Same toolbox on both sides.** `tf-doctor init` writes `.tierflow/capabilities.json` (what each side has, which checks
are fast, which tests map to which paths), `worker-rules.md` (the cloud worker's contract) and `bootstrap.sh` (installs
the kit in a cloud session, checks toolchains, runs setup). Review and commit them. `tf-doctor parity` compares this
machine, the capability file and the newest cloud receipt. `.tierflow/.gitignore` is a whitelist: local data stays out.

**Lean handoff.** With the rules committed, a cloud brief is 12 lines and points to repo files. The worker runs the fast
checks before it pushes and returns a branch, a draft PR and a small receipt file
`.tierflow/receipts/<mission>/<step>.json`. `tf-cloud receipt <step>` reads it with the diff stat; nobody reads a
transcript. A blocker comes back in the receipt, never as a question. `tf-cloud train --apply` merges every
worker-verified draft onto one local worktree, so the local side checks the combined tip once.

**Measure, don't cap.** `tf-metrics` keeps a ledger (`~/.claude/tierflow/metrics/ledger.jsonl`) of every subagent (from
the SubagentStop hook: tokens, model, turns, wall time, result, step), mission step, cloud receipt and watched job. It
holds no task text. `tf-metrics stats`, `estimate`, `deadline "<cmd>"` and `anomalies` (hidden caps inside tools,
deadline-bound jobs, turn caps, lost jobs) read it. `tf-budget forecast` and the `BUDGET:` digest line compare what a
mission spent with the forecasts made when its steps started; `over` is an alert, never a stop.

**Self-tuning.** `tf-tune tick` judges open trials (kept, or rolled back when the numbers got worse) and applies at most one
small, bounded change per pass to the routing and budget numbers or a learned routing override. It runs by itself from
`tf-coord tick` (hourly) and from SessionStart (every 6 hours, detached). It can never touch hooks, permissions, settings,
the coordinator's lead and merge rules, cloud mode, secrets or deploy. `tf-tune log` shows every change,
`tf-tune rollback <id>` undoes one, `tf-tune freeze` stops it.

**Recovery.** `tf-coord tick` takes back a cloud step that went silent (no PR and no commit for `cloud_stuck_min`) and asks
for a local rerun, and reports watched jobs lost to a reboot once.

| Command | Does |
|---|---|
| `tf-doctor probe \| parity \| init \| tests --files a,b` | Toolbox on both sides |
| `tf-metrics stats \| estimate \| deadline \| anomalies \| ingest-watch` | The ledger |
| `tf-tune show \| fit \| tick \| log \| rollback <id> \| freeze` | The tuner |
| `tf-cloud receipt <step>`, `tf-cloud train [--apply] [--half 1\|2]` | Receipts and the merge train |
| `tf-budget forecast` | Spent vs forecast |

Design: [spec](docs/specs/2026-12-15-tierflow-1.7-placement-and-self-tuning.md), [plan](docs/plans/2026-12-15-tierflow-1.7-plan.md).

## Human steps, JADE gate and self-improvement (1.8)

**Human steps.** When a mission step needs a person (a login, a click, a decision), the run skill writes a short card from
`skills/run/human-steps.md`: what to do, what you should see, and how to reply. It never asks for a secret in chat.

**JADE gate.** If the `jev` decision tool is installed, `tf-mission` can check a "done" claim against raw evidence before it
accepts it. Only exit code 0 counts as yes. The gate is `auto` (on when `jev` exists), `on` or `off`. Set it in
`$TF_STATE/jade.json`, for example `{"gate": "off"}`. Without `jev`, nothing changes.
Under `gate=on`, `tf-cloud land`, `poll` and `verified` are refused (rc 6, before any GitHub call): cloud steps are not supported yet; set the gate to `auto` or `off`. A step counts as closed for `status DONE` only when it is `pass`, or `done` with `--merged yes` and `--verify pass`.

**Self-improvement.** `tf-tune rule add` saves a short learned rule for later runs. A rule must be one of a few fixed
forms (prefer builder or sprinter for a plan, impl or mech task, split or check briefs for those kinds, a tool is missing
or available here; never for review or verify work, and never about `jev`, `jade` or a `tf-*` tool). It needs evidence
(stored redacted), passes the same gate, and can be removed again. `tf-doctor probe` lists the tools, MCP servers and plugins on this machine, so the run skill
knows what it can use. The probe never runs them.

| Command | Does |
|---|---|
| `tf-jade available \| verify \| choice` | Asks `jev` and returns its exit code |
| `tf-mission step ... --evidence F` | Closes a step with a raw evidence file, checked by the gate |
| `tf-mission status DONE --evidence F` | Closes the mission the same way |
| `$TF_STATE/jade.json` | Gate setting: `auto`, `on` or `off` |
| `tf-tune rule add \| remove \| list` | Learned rules, with evidence |
| `tf-doctor probe` | Tools, MCP servers and plugins on this machine |

Design: [spec](docs/specs/2026-12-17-tierflow-1.8-human-steps-jade-self-improve.md), [plan](docs/plans/2026-12-17-tierflow-1.8-plan.md).

## Watch service and live advisor (1.9)

Claude Code sessions lose time on background work they cannot see well: a task that ends without a "done" notice, a wrapper that reports success while a step failed, a left-over process, an agent that sleeps on the wrong file. `tf-watchd` is a small service that runs next to Claude Code. It tracks background work, tells the owning session in one line when something is wrong, and does a short fixed list of safe stops. It uses only the Python standard library and sends nothing over the network.

**What a session sees.** When there is news for that session, the hook adds one line (at most 240 characters, most severe first, "+N more: tf-watch advise" when there is more). Otherwise it is silent. Run `tf-watch advise` for full detail. Subagents see nothing.

**The 12 patterns.** The service reads the tail of each task log and matches these cases. The rules live in `plugins/tierflow/watch/patterns.json`.

| Pattern | What it means |
|---|---|
| `rc-mask` | The job exited 0 but a step inside it failed (`STEP=x RC=1`) |
| `test-fail` | A test failed: first failing test and `file:line` for pytest, node --test, vitest, jest |
| `lost-supervisor` | The process that supervised a job died; the job state is unknown |
| `dead-session` | The session is gone but its task finished or still runs; result goes to the hand-off note |
| `wrong-file` | You poll a file that stays empty while the real log is elsewhere |
| `sleep-poll` | A sleep loop where `tf-watch wait` would do |
| `monitor-churn` | The same file was watched again and again |
| `escaped-fixture` | A job left processes behind (a test without cleanup) |
| `leader-only-stop` | The group leader is dead but members still run |
| `silent-output` | Output goes to a different file than the one you follow |
| `stillborn-agent` | A subagent never started working |
| `exit-marker-missing` | A task ended but the harness lost its notice |

Learned or tuned patterns only give advice. They never act.

**Safe stops (fixed in code, never learned).** The service only signals:
1. a process whose parent is init and whose Claude Code session is gone;
2. a process that appeared during a `tf-watch run` job and outlived it;
3. a `tail -F` or until-loop watcher whose session is gone or whose log has been quiet for twice its limit;
4. a task started with `--safe-kill` that is past its deadline or silence limit.

Each stop re-checks the process start time, sends SIGTERM, waits 10 seconds, then SIGKILL. It never touches a process of a live session, an unregistered pid, or its own group. Every stop is written to `actions.jsonl` (cap 50 per day). A stuck notice is advice only: the AI triage below never stops anything.

**Commands.**

| Command | Does |
|---|---|
| `tf-watch run [--safe-kill] [--deadline S] [--silence S] -- cmd` | Run a command as a tracked job; one notice when it ends |
| `tf-watch wait <id> --max 300` | Wait in the foreground: rc 0 done, 10 failed, 11 stuck, lost or killed, 12 cap reached |
| `tf-watch status` / `tf-watch advise` | One line per task / full advice |
| `tf-watch reap <pid>... [--yes]` | Stop listed leftovers (prints the plan without `--yes`) |
| `tf-watch check` | Health gate: rc 0 ok, 3 not installed, 4 broken (one line per problem) |

Use `tf-watch check` in a health gate or a cron check. A silent log is not health.

**Install and uninstall.** `install.sh` links the commands but does not start the service. Enable it with `tf-watch-svc install --yes` (a systemd user unit on Linux, a LaunchAgent on macOS). Without `--yes` it only shows the plan. Remove it with `tf-watch-svc uninstall --yes`; the state under `$TF_STATE/watch/` is kept. Check with `tf-watch-svc status`. The service never runs `loginctl enable-linger`; it prints a hint instead.

**AI triage is off by default.** When a task is unclear (quiet past half its limit, but CPU still moving), the service can ask an OpenAI-compatible endpoint for a verdict. It only runs when you set `TF_WATCH_LLM_URL` and a key (`TF_WATCH_KEY` or `TF_WATCH_KEY_CMD`). The input is the last lines of the log, masked and cut to 2 KB. Limits: 20 calls a day, one per task per 30 minutes. The verdict is added to the later stuck notice as plain text. It never starts a stop. Desktop alerts for stuck, lost or killed work go to the system journal and, when a desktop session exists, to `notify-send` (Linux) or the notification centre (macOS).

Design: [spec](docs/specs/2026-12-19-tierflow-1.9-watchd-advisor.md), [plan](docs/plans/2026-12-19-tierflow-1.9-plan.md).

## Code index checks (1.9)

Scouts and builders find code faster with a code index (`codebase-memory-mcp`, `graphify`). A missing or stale index makes them miss files, so 1.9 checks it.

- `tf-doctor index [--repo R] [--json] [--save]` checks that both servers are registered (config files only, no network) and that each has an index for the repo. It reports the commit and languages indexed, an index older than `HEAD`, and languages the index misses. It prints one line per problem with the fix, and returns rc 4 when there is a problem. `--save` writes `$TF_STATE/index-status/<repo>.json`.
- At session start the hook reads that file when it is less than 6 hours old, or runs `tf-doctor index --save` with a 2 second limit. It adds one line only when there is a problem: `tierflow: code index problem: <first problem and fix> (+N more: tf-doctor index)`. When all is well, it is silent.
- `tf-doctor arch [--repo R] [--write]` writes a short architecture summary (60 lines or fewer) to `.tierflow/ARCHITECTURE.md`.
- Scouts end their receipt with `CONFIDENCE: high|low (reason)`. With no index they search with a bounded grep across all languages present and report `CONFIDENCE: low (no index)`. A worktree made by `tf-cloud` gets the untracked `_plan/` folder as a read-only link.

## Optional: other model providers

Run `/tierflow:setup`. You do not need this with a normal Claude account.

| Profile | For | What you need |
|---|---|---|
| `claude` (default) | Claude subscription or API | Nothing |
| `gateway` | An OpenAI-compatible API, for example openrouter.ai | Base URL, model names, and your key in `TF_KEY` |
| `9router` | Free providers through a local [9router](https://www.npmjs.com/package/9router) | 9router running, with combos `tf-fast`, `tf-main`, `tf-deep` |

With `gateway` or `9router`, the text of your tasks is sent to that provider to choose a tier. Common secrets and email addresses are removed first, but do not rely on that for sensitive data.

tierflow never stores your key and never edits your Claude settings. It writes a script that you read and run yourself.

## Foundations (1.10)

**Install in one command.** `curl -fsSL https://raw.githubusercontent.com/vahidkaargar/tierflow/main/install.sh | bash -s -- --yes`. It adds the plugin, links the commands, links `~/.tierflow` to the state folder and starts the watch service. It asks nothing it can decide itself. Nothing it does is final: `--dry-run` shows every step and changes nothing.

**Laptops.** On a laptop (a battery is found) no background service starts. Hooks and on-demand commands still work. To opt in, run `./install.sh --services`.

**One status line and one page.** `tierflow status` shows jobs running, what waits on you and today's budget. `tierflow now` lists what needs you (with a recommended answer), what is running and what finished. `tierflow open` writes the same as a local page with no scripts. The short names `tf status` and `tf now` work too, unless another program already uses `tf` on your machine: then use `tierflow`.

**Status line in Claude Code.** The installer never edits your Claude settings. It prints one line for you to run: `bash ~/.claude/tierflow/apply-perms.sh`. It adds narrow allow rules and, only if you have no status line yet, `tierflow status --line`. It keeps a backup and `--restore` undoes it.

**Kill switch.** `tf-stop --all` halts every worker: each tool call checks a stop file first, so work stops within a minute. `tf-stop <session>` stops one session. `tf-stop --status` shows what is stopped. Only you can resume: `tf-stop --resume` needs a terminal and a typed word, and agents cannot clear a stop file. This stops accidents. It does not stop a determined bypass by someone who controls your account.

**Event log.** Hooks write one line per event to `~/.tierflow/events/YYYY-MM-DD.jsonl` (no tool input text, only hashes). `tf-events tail`, `tf-events replay <workflow>` and `tf-events summary` read it. The tool and session hooks stay on even with `--no-hooks`, because the kill switch needs them.

**Guard rules.** `tf-watch-guard scan` flags a stalled or hung worker, a loop (the same failing step 3 times, or 80% of its tokens used with no new commit: it stops the session) and goal drift. `tf-supervisor check` restarts the watch service if it stops and gives up after 3 restarts in an hour.

**Flake learning.** When a test fails, `tf-watch-flake` re-runs that one test 5 times in its own detached worktree, only when the machine is idle. `tf-watch-flake mark <finding> right|wrong` teaches it. Learned rules start in trial and never add actions.

**Mindset skills.** `builder-mindset`, `bug-hunter`, `system-design`, `decisions` and `self-improvement` are small skills the agents load. `tf init` walks you through the first run, one step per message.

## Switches, learning, running it all, workspace check (1.11 to 1.14)

**Hard-stop switches (1.11).** Seven switches guard merge to main, merge to an integration branch, deploy, delete, force-push, wiping logs and spending. All are on until you turn one off. A hook (`tf-switch.py`) checks every Bash, edit and MCP call; if it cannot run, the call is blocked (exit 2). `tierflow switch show` reads them. Only you change them, in a terminal: `tierflow switch <name> on|off`, `tierflow switch preset careful|normal|autopilot`. `tierflow init preset` goes through the same gate. If the hook breaks and blocks everything, disable the plugin in Claude Code, fix it, enable it again.

**Learning (1.12).** `tierflow registry` (reuse before build), `tierflow undo [list|show|<id>]` (undo a self-change), `tierflow voice` and `tierflow walk` (plain-words messages and walkthroughs). Help rounds 3 and 4 follow rounds 1 and 2 before a stuck job is stopped.

**Running it all (1.13).** `tierflow fleet`, `tierflow health`, `tierflow wallet`, `tierflow accept`. `tierflow now` and `tierflow open` show machines and units too. `tierflow mcp` prints one `claude mcp add` line that registers the arbiter server; you run it. The Fable model is for the leader thread only.

**Workspace check (1.14).** `tierflow inventory scan` lists what is in your workspace; `tierflow clashes` sorts overlaps with TierFlow into four kinds; `tierflow takeover` replaces an old copy after your yes; `tierflow improve status` shows the improvement unit. Nothing is removed without your yes.

**Permissions.** `tf-setup perms` writes allow rules for the read-only commands and deny rules for the owner-only ones (switch changes, `tf-land`, `tf-takeover apply`, `tf-improve enable`, `tf-stop --resume`). `tf-undo <id>` has no deny rule (a prefix rule cannot allow `list` and `show` and deny the rest): it asks. The script `apply-perms.sh` merges both lists add-only after a backup; you run it. TierFlow never edits your settings.

Details: `docs/specs` and `docs/plans`. Live probes against a real Claude Code are listed at the end of the 1.14 spec.

## Real lock (1.15)

1.11 to 1.14 kept the switch state in your own account, so an agent that runs as you could edit it. 1.15 adds an optional real lock. The decision point moves to a Claude Code managed hook (code in `/usr/local/libexec/tierflow`, owned by root) and the state moves to root-owned files. The user account cannot write them. Nothing here is installed by `install.sh`.

- **Owner-run install.** You run `sudo bash lock/install-lock.sh` yourself, in your own terminal. The default is a dry run that prints every command and the sha256 of every file. `--apply` makes the change and `--uninstall` reverses it. No agent runs it, and no tool in this repo calls `sudo`.
- **What the lock is.** Only two things: the managed hook and the root-owned files under the lock folder. Changes go through `sudo tf-lockctl`, which needs root and a terminal where you type a shown word (and your passphrase, if you set one).
- **Honest labels.** Everything else is a guard rail: it helps you and is not a barrier. That covers `tf-switch`, `tf-fable`, `tf-land`, `tf-lease`, `tf-stop`, `tf-takeover` and the Fable daily count (the count log is append-only, but enforcement of the count is advisory). Owner actions in locked mode need a short-lived token from `sudo tf-lockctl prove <action>`.
- **Still open.** Classifier evasion by encoded shell or binaries, nested `claude --bare` runs, a password you type for a prompt an agent triggered, and root compromise are residual risks. Live probes P1 to P9 (spec section 12) are yours to run. Remote branch protection stays the backstop.
- **Also in 1.15.** A test-mode fix for macOS: `bash tests/run.sh` under `env -i` (no `TMPDIR`) now finds the per-user temp folder.

Details and the threat table: `docs/specs/2026-12-19-tierflow-1.15-real-lock.md`.

## Terminal commands (optional)

Inside Claude Code, the `tf-*` tools work right after the plugin install. To use `tf-launch`, `tf-mission`, `tf-route`, `tf-setup`, `tf-cloud`, `tf-bridge`, `tf-coord`, `tf-budget`, `tf-metrics`, `tf-tune`, `tf-doctor`, `tf`, `tierflow`, `tf-stop`, `tf-events`, `tf-watch-guard`, `tf-watch-flake` and `tf-supervisor` in your own terminal too, run the installer:

```bash
curl -fsSL https://raw.githubusercontent.com/vahidkaargar/tierflow/main/install.sh | bash -s -- --yes
```

This runs a script from the internet. Read [install.sh](install.sh) first if you prefer. It copies the kit to `~/.local/share/tierflow`, links the commands into `~/.local/bin` and installs the plugin if it is not installed.

From a clone: `./install.sh`. Options: `--yes`, `--dry-run`, `--scope user|project`, `--no-hooks`, `--services`, `--no-services`, `--doctor`, `--uninstall`.

## Update

```bash
claude plugin marketplace update tierflow-kit
```

```bash
claude plugin update tierflow@tierflow-kit
```

If you used the installer, run it again too, so the terminal commands match the plugin.

## Uninstall

```bash
claude plugin uninstall tierflow@tierflow-kit
```

```bash
claude plugin marketplace remove tierflow-kit
```

If you used the installer, run `~/.local/share/tierflow/install.sh --uninstall` instead. Your missions and profile stay in `~/.claude/tierflow`.

## Troubleshooting

| Problem | Fix |
|---|---|
| `/tierflow:run` is unknown | Start a new session, then check `claude plugin list` |
| `tf-route: command not found` inside Claude Code | Check that the plugin is enabled and update Claude Code |
| A terminal `claude` shows a login screen on a gateway | Start it with `tf-launch` |
| Auto mode blocks `tf-route` or agent starts | Run `tf-setup perms`, review the file it writes, then run it. Or leave auto mode |
| "this mission belongs to another running session" | Leave it. Start your own with a new goal |
| Cloud steps never start | Run `tf-cloud check`. Push your branch, install and sign in to `gh`, or check that your plan has cloud sessions |

## Known limits

- The hooks stop mistakes. They are not a security boundary: an agent that runs arbitrary code can get around them.
- A mission that was not touched for 6 hours no longer blocks anything.
- Two desktop windows on the same project have not been tested by hand.
- Token savings depend on the task. Small tasks can cost more than doing them directly.

## Development

```bash
bash tests/run.sh
```

## License

[MIT](LICENSE)
