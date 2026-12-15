# TierFlow 1.7 checks. Sourced by tests/run.sh (uses its D, TF_STATE, ok, eq, has). No network, no claude CLI.
TM(){ python3 -I "$D/plugins/tierflow/bin/tf-metrics" "$@" 2>&1; }
TT(){ python3 -I "$D/plugins/tierflow/bin/tf-tune" "$@" 2>&1; }
no(){ case "$1" in *"$2"*) echo "FAIL: $3: [$1] has [$2]"; exit 1;; *) ok;; esac; }
V="$TF_STATE/v17"; mkdir -p "$V"
PYL='import importlib.machinery as m, importlib.util as u, sys
def L(p):
    l = m.SourceFileLoader("x", p); s = u.spec_from_loader("x", l); mod = u.module_from_spec(s); l.exec_module(mod); return mod
'
LEDGER="$TF_STATE/metrics/ledger.jsonl"
lcount(){ [ -f "$LEDGER" ] && grep -c . "$LEDGER" || echo 0; }

# ---- T1 params core (tf-tune) ----
s="$(TT show)"
for k in cloud_min_minutes small_edit_max_files cloud_stuck_min deadline_mult cloud_start_tokens min_samples \
         escalate_rate_max capped_rate_max budget_alert_ratio train_due_drafts; do has "$s" "$k=" "tf-tune show lists $k"; done
has "$s" "deadline_mult=1.5" "default deadline_mult"
mkdir -p "$TF_STATE/tuning"; printf '{"deadline_mult": 99, "hooks-mode": "off", "cloud_stuck_min": "x"}' > "$TF_STATE/tuning/params.json"
s="$(TT show)"
has "$s" "deadline_mult=3.0" "out-of-bounds value clamped on read"
has "$s" "cloud_stuck_min=90" "bad type falls back to default"
no "$s" "hooks-mode" "unknown keys are ignored"
rm "$TF_STATE/tuning/params.json"
for k in hooks-mode retry_max ALWAYS_LEAD train_gates enabled cloud-mode self lead; do
  rc=0; python3 -I -c "$PYL"'t=L(sys.argv[1])
try:
    t.set_param(sys.argv[2], 1, "test"); sys.exit(0)
except t.Forbidden:
    sys.exit(7)' "$D/plugins/tierflow/bin/tf-tune" "$k" || rc=$?
  eq "$rc" "7" "set_param refuses $k"
done
python3 -I -c "$PYL"'t=L(sys.argv[1]); print(t.set_param("deadline_mult", 2.0, "test"))' "$D/plugins/tierflow/bin/tf-tune" >/dev/null
has "$(TT show)" "deadline_mult=2.0" "set_param writes an allowed key"
rm -f "$TF_STATE/tuning/params.json"
eq "$(TT freeze)" "frozen" "freeze"; [ -e "$TF_STATE/tuning/frozen" ] && ok || { echo "FAIL: no frozen file"; exit 1; }
eq "$(TT unfreeze)" "unfrozen" "unfreeze"; [ ! -e "$TF_STATE/tuning/frozen" ] && ok || { echo "FAIL: frozen file left"; exit 1; }

# ---- T2 ledger (tf-metrics) ----
has "$(TM cmd-family 'bash -c eval "$(bash scripts/toolbox/env.sh)" && nice -n 10 node scripts/quality/mutation.mjs --area arbiter-core --changed')" \
    "node scripts/quality/mutation.mjs" "family strips env, nice and flags"
eq "$(TM cmd-family 'bash -c nice -n 10 npm run test:v1; echo RC=$?')" "npm run test:v1" "family of npm script"
eq "$(TM cmd-family 'TOKEN=abc123 npm test')" "npm test" "family drops env assignments"
has "$(TM estimate --role tierflow:leader)" "src=prior" "estimate falls back to priors"
has "$(TM estimate --role leader)" "n=0" "prior has n=0"
# a registry with the shape of the Contextum watcher's
NOWMS=$(( $(date +%s) * 1000 )); M=60000
job(){ # name startMin durTenthsOfMin code timedOut deadlineS cmd [noexit]
  local s=$(( NOWMS - 600*M + $2*M )); local e=$(( s + $3*M/10 ))
  if [ "${8:-}" = noexit ]; then printf '"%s":{"task":"%s","pid":999999999,"start":"1","cmd":"%s","deadline":%s,"startedAt":%s,"lastOutput":%s}' "$1" "$1" "$7" "$6" "$s" "$e"
  else printf '"%s":{"task":"%s","pid":999999999,"start":"1","cmd":"%s","deadline":%s,"startedAt":%s,"lastOutput":%s,"exit":{"code":%s,"signal":null,"timedOut":%s,"at":%s}}' "$1" "$1" "$7" "$6" "$s" "$e" "$4" "$5" "$e"; fi; }
{ printf '{"tasks":{'
  job v1a 0 400 124 true 2400 'npm run test:v1'; printf ,
  job v1b 50 400 124 true 2400 'npm run test:v1'; printf ,
  job v1c 100 220 0 false 5400 'bash -c nice -n 10 npm run test:v1; echo RC=$?'; printf ,
  job v1d 130 280 0 false 5400 'npm run test:v1'; printf ,
  job m1 200 200 1 false 3000 'node scripts/quality/mutation.mjs --area relay'; printf ,
  job m2 230 201 1 false 3000 'node scripts/quality/mutation.mjs --area pipeline'; printf ,
  job m3 260 199 1 false 3000 'node scripts/quality/mutation.mjs --area watchdog'; printf ,
  job z1 300 300 0 false 3600 'bash /tmp/x/z1r5.sh' noexit
  printf '}}'; } > "$V/registry.json"
has "$(TM ingest-watch "$V/registry.json")" "ingested 8" "ingest-watch reads every job"
c1="$(lcount)"; has "$(TM ingest-watch "$V/registry.json")" "ingested 0" "ingest-watch is idempotent"; eq "$(lcount)" "$c1" "no duplicate rows"
an="$(TM anomalies)"
has "$an" "CAP? node scripts/quality/mutation.mjs" "hidden cap found"
has "$an" "~20m" "hidden cap names its wall time"
has "$an" "TIMEOUT-VAR npm run test:v1" "deadline-bound family with passes reported"
has "$an" "LOST 1" "lost job reported"
[ "$(printf '%s\n' "$an" | wc -l | tr -d ' ')" -le 5 ] && ok || { echo "FAIL: anomalies over 5 lines"; exit 1; }
dl="$(TM deadline 'npm run test:v1')"; has "$dl" "deadline=" "deadline suggestion"
sec="$(printf '%s' "$dl" | sed -n 's/.*deadline=\([0-9]*\)s.*/\1/p')"; [ "$sec" -gt 1680 ] && [ $((sec % 300)) = 0 ] && ok || { echo "FAIL: deadline $sec not above 28 min or not 5-min rounded"; exit 1; }
rc=0; TM deadline 'make nothing' >/dev/null || rc=$?; eq "$rc" "3" "deadline without data rc 3"
st="$(TM stats --by src)"; has "$st" "watch" "stats groups by src"; has "$st" "n=8" "stats counts rows"
# priors -> ledger once enough rows exist
for i in 1 2 3 4 5 6; do python3 -I -c "$PYL"'t=L(sys.argv[1]); t.append({"src":"hook","role":"tierflow:sprinter","model":"haiku","side":"local","tokens":1000*int(sys.argv[2]),"wall_s":60,"result":"pass"})' "$D/plugins/tierflow/bin/tf-metrics" "$i"; done
e="$(TM estimate --role tierflow:sprinter --model haiku --side local)"
has "$e" "src=ledger" "estimate uses the ledger with enough rows"; has "$e" "n=6" "estimate n"
has "$(TM estimate --role tierflow:sprinter --model haiku --effort high --side local)" "src=ledger" "estimate backs off to a wider bucket"
python3 -I -c "$PYL"'t=L(sys.argv[1]); t.append({"src":"hook","note":"x"*10, "text":"secret"})' "$D/plugins/tierflow/bin/tf-metrics"
no "$(tail -n 1 "$LEDGER")" "secret" "ledger keeps only schema fields"

# ---- T3 SubagentStop hook enrichment ----
tr(){ # file nTurns model stepline
  : > "$1"; printf '{"type":"user","timestamp":"2026-12-15T10:00:00.000Z","message":{"role":"user","content":"Brief line 1\\nline 2\\nline 3"}}\n' >> "$1"
  i=0; while [ $i -lt "$2" ]; do i=$((i+1)); printf '{"type":"assistant","timestamp":"2026-12-15T10:%02d:00.000Z","message":{"id":"m%s","model":"%s","usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":100}}}\n' $((i<59?i:59)) "$i" "$3" >> "$1"; done; }
tr "$V/t1.jsonl" 3 claude-sonnet-4-5-20250929
c0="$(lcount)"
printf '%s' "{\"agent_type\":\"tierflow:builder\",\"agent_transcript_path\":\"$V/t1.jsonl\",\"last_assistant_message\":\"STEP: S4 | RESULT: done\\nFILES: a\"}" | python3 -I "$H" subagent-stop
eq "$(lcount)" "$((c0+1))" "hook writes one ledger row"
row="$(tail -n 1 "$LEDGER")"
for kv in '"src": "hook"' '"model": "sonnet"' '"turns": 3' '"wall_s": 180' '"result": "pass"' '"step": "S4"' '"brief_lines": 3' '"tokens": 345' '"side": "local"'; do has "$row" "$kv" "hook row $kv"; done
tr "$V/t2.jsonl" 40 claude-haiku-4-5
printf '%s' "{\"agent_type\":\"tierflow:builder\",\"agent_transcript_path\":\"$V/t2.jsonl\",\"last_assistant_message\":\"I was still working on\"}" | python3 -I "$H" subagent-stop
has "$(tail -n 1 "$LEDGER")" '"result": "capped"' "builder at maxTurns without receipt is capped"
printf '%s' "{\"agent_type\":\"tierflow:sprinter\",\"agent_transcript_path\":\"$V/t1.jsonl\",\"last_assistant_message\":\"ESCALATE: needs builder - two steps\"}" | python3 -I "$H" subagent-stop
has "$(tail -n 1 "$LEDGER")" '"result": "escalate"' "escalation recorded"
printf '%s' "{\"agent_type\":\"tierflow:verifier\",\"agent_transcript_path\":\"$V/t1.jsonl\",\"last_assistant_message\":\"VERDICT: FAIL\\nSTEP: S9 -> FAIL\"}" | python3 -I "$H" subagent-stop
has "$(tail -n 1 "$LEDGER")" '"result": "fail"' "verifier FAIL recorded"
# dispatch effort joins the stop row through the brief
printf '%s' '{"tool_name":"Agent","tool_input":{"subagent_type":"tierflow:builder","effort":"high","prompt":"Brief line 1\nline 2\nline 3"}}' | python3 -I "$H" pre-agent >/dev/null
printf '%s' "{\"agent_type\":\"tierflow:builder\",\"agent_transcript_path\":\"$V/t1.jsonl\",\"last_assistant_message\":\"STEP: S5 | RESULT: done\"}" | python3 -I "$H" subagent-stop
has "$(tail -n 1 "$LEDGER")" '"effort": "high"' "effort joined from the dispatch"
printf 'not json\n{"type":"assistant"' > "$V/bad.jsonl"
rc=0; printf '%s' "{\"agent_type\":\"tierflow:builder\",\"agent_transcript_path\":\"$V/bad.jsonl\",\"last_assistant_message\":\"x\"}" | python3 -I "$H" subagent-stop || rc=$?
eq "$rc" "0" "broken transcript: hook exits 0"
python3 -I -c 'import json,sys
with open(sys.argv[1],"w") as f:
    f.write(json.dumps({"type":"user","timestamp":"2026-12-15T10:00:00Z","message":{"content":"b"}})+"\n")
    for i in range(12000): f.write(json.dumps({"type":"assistant","timestamp":"2026-12-15T10:01:00Z","message":{"id":"m%d"%i,"model":"claude-sonnet","usage":{"input_tokens":1,"output_tokens":1}},"pad":"x"*400})+"\n")' "$V/big.jsonl"
t0=$(date +%s%N); printf '%s' "{\"agent_type\":\"tierflow:builder\",\"agent_transcript_path\":\"$V/big.jsonl\",\"last_assistant_message\":\"STEP: S1 | RESULT: done\"}" | python3 -I "$H" subagent-stop; t1=$(date +%s%N)
[ $(( (t1-t0)/1000000 )) -lt 3000 ] && ok || { echo "FAIL: hook too slow on a 5 MB transcript"; exit 1; }
has "$(tail -n 1 "$TF_STATE/hook-log.jsonl")" '"tokens": 24000' "hook-log keeps tokens"

# ---- T4 mission rows ----
MP(){ ( cd "$V" && TF_PROJECT=v17 python3 -I "$D/plugins/tierflow/bin/tf-mission" "$@" ); }
MP new "ledger mission" >/dev/null
c0="$(lcount)"
MP step S1 doing --agent tierflow:builder >/dev/null
MP step S1 pass --note ok >/dev/null
eq "$(lcount)" "$((c0+1))" "doing->pass writes one mission row"
row="$(tail -n 1 "$LEDGER")"; has "$row" '"src": "mission"' "mission row src"; has "$row" '"result": "pass"' "mission row result"; has "$row" '"wall_s": ' "mission row wall"
has "$row" '"role": "tierflow:builder"' "mission row role"
MP step S1 doing >/dev/null
has "$(tail -n 1 "$LEDGER")" '"rework": 1' "reopening a pass step is rework"
chmod 000 "$TF_STATE/metrics"; rc=0; MP step S1 fail >/dev/null 2>&1 || rc=$?; chmod 755 "$TF_STATE/metrics"
eq "$rc" "0" "ledger write failure never fails tf-mission"
MP status DONE >/dev/null

# ---- T5 capability file and .tierflow whitelist ----
DR(){ python3 -I "$D/plugins/tierflow/bin/tf-doctor" "$@" 2>&1; }
R5="$V/repo5"; mkdir -p "$R5/.tierflow"; ( cd "$R5" && git init -q . )
printf '*\n' > "$R5/.tierflow/.gitignore"
( cd "$R5" && TF_COORD_DIR= python3 -I "$D/plugins/tierflow/bin/tf-coord" digest >/dev/null 2>&1 || true )
has "$(cat "$R5/.tierflow/.gitignore")" "!capabilities.json" "old * gitignore rewritten to the whitelist"
has "$(cat "$R5/.tierflow/.gitignore")" "!receipts/**" "whitelist keeps receipts"
( cd "$R5" && touch .tierflow/leads.json .tierflow/capabilities.json .tierflow/worker-rules.md && mkdir -p .tierflow/receipts/m1 && touch .tierflow/receipts/m1/S1.json )
st5="$(cd "$R5" && git status --porcelain --untracked-files=all)"
has "$st5" ".tierflow/capabilities.json" "capabilities.json can be committed"
has "$st5" ".tierflow/receipts/m1/S1.json" "receipts can be committed"
no "$st5" "leads.json" "local data stays ignored"
printf 'custom\n' > "$R5/.tierflow/.gitignore"
( cd "$R5" && python3 -I "$D/plugins/tierflow/bin/tf-coord" digest >/dev/null 2>&1 || true )
eq "$(cat "$R5/.tierflow/.gitignore")" "custom" "custom gitignore kept"
rm -rf "$R5/.tierflow"
eq "$(cd "$R5" && python3 -I -c "$PYL"'d=L(sys.argv[1]); c=d.caps(); print(c["local"]["heavy_slots"], c["cloud"]["docker"], c["cloud"]["model_flag"], c["fast_checks"])' "$D/plugins/tierflow/bin/tf-doctor")" "1 False False []" "caps defaults without a file"
mkdir -p "$R5/.tierflow"; printf '{"local":{"heavy_slots":2},"cloud":{"docker":"yes","setup":["npm ci"]},"fast_checks":["npm run lint"],"test_map":{"src/":"npm test -- {files}"}}' > "$R5/.tierflow/capabilities.json"
eq "$(cd "$R5" && python3 -I -c "$PYL"'d=L(sys.argv[1]); c=d.caps(); print(c["local"]["heavy_slots"], c["cloud"]["docker"], c["cloud"]["setup"], c["fast_checks"])' "$D/plugins/tierflow/bin/tf-doctor")" "2 False ['npm ci'] ['npm run lint']" "caps merges a file, wrong types fall back"

# ---- T6 tf-doctor ----
pj="$(DR probe --json)"
for k in '"tierflow"' '"python"' '"git"' '"boot_id"' '"cores"' '"docker"'; do has "$pj" "$k" "probe has $k"; done
has "$(DR probe)" "tierflow=" "probe text form"
eq "$(cd "$R5" && DR tests --files src/a.ts,src/b.ts,docs/x.md)" "npm test -- src/a.ts src/b.ts" "mapped tests for changed files"
rm -rf "$R5/.tierflow"
o="$(cd "$R5" && DR init)"
for f in capabilities.json worker-rules.md bootstrap.sh .gitignore; do has "$o" "wrote .tierflow/$f" "init writes $f"; [ -s "$R5/.tierflow/$f" ] && ok || { echo "FAIL: $f empty"; exit 1; }; done
has "$(cd "$R5" && DR init)" "kept .tierflow/worker-rules.md" "init never overwrites"
bash -n "$R5/.tierflow/bootstrap.sh" && ok || { echo "FAIL: bootstrap syntax"; exit 1; }
bs="$(cat "$R5/.tierflow/bootstrap.sh")"
no "$bs" "read -s" "bootstrap reads no secret"; no "$bs" "TOKEN" "bootstrap has no token"; no "$bs" "__TF_VERSION__" "bootstrap version filled in"
[ "$(grep -c . "$R5/.tierflow/worker-rules.md")" -le 60 ] && ok || { echo "FAIL: worker-rules over 60 lines"; exit 1; }
has "$(cat "$R5/.tierflow/worker-rules.md")" "RESULT" "worker rules carry the receipt schema"
python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$R5/.tierflow/capabilities.json" && ok || { echo "FAIL: capabilities.json not JSON"; exit 1; }
# bootstrap runs offline: no kit download (TF_BOOTSTRAP_OFFLINE), toolchain check, setup, probe line
printf '{"toolchains":{"python3":"*","no-such-tool-xyz":"*"},"cloud":{"setup":["echo setup-ran > %s/setup.txt"]}}' "$V" > "$R5/.tierflow/capabilities.json"
bo="$(cd "$R5" && PATH="$D/plugins/tierflow/bin:$PATH" TF_BOOTSTRAP_OFFLINE=1 bash .tierflow/bootstrap.sh 2>&1)"; rc=$?
eq "$rc" "0" "bootstrap exits 0"; has "$bo" "BOOTSTRAP missing=no-such-tool-xyz" "bootstrap lists missing toolchains"
has "$(cat "$V/setup.txt")" "setup-ran" "bootstrap runs cloud setup"
# parity: local probe vs a cloud probe found in a receipt
printf '{"toolchains":{"python":"*","git":"*"}}' > "$R5/.tierflow/capabilities.json"
lp="$(cd "$R5" && python3 -I -c 'import json,sys; print(json.loads(sys.stdin.read())["python"])' <<< "$pj")"
mkdir -p "$R5/.tierflow/receipts/m1"; printf '{"v":1,"step":"S1","env":{"python":"%s","git":"1.0.0","tierflow":"0.9.0"}}' "$lp" > "$R5/.tierflow/receipts/m1/S1.json"
rc=0; pa="$(cd "$R5" && DR parity)" || rc=$?
eq "$rc" "1" "parity drift rc 1"; has "$pa" "ok python" "parity ok line"; has "$pa" "drift git" "parity drift line"; has "$pa" "drift tierflow" "parity checks the kit version"
printf '{"v":1,"step":"S1","env":{"python":"%s"}}' "$lp" > "$R5/.tierflow/receipts/m1/S1.json"
has "$(cd "$R5" && DR parity || true)" "missing cloud git" "parity: missing on the cloud side"
rm -rf "$R5/.tierflow/receipts"
has "$(cd "$R5" && DR parity || true)" "no cloud probe" "parity without cloud data"

# ---- T7 placement in tf-route ----
RP(){ ( cd "$V" && TF_LOAD=0.1 TF_CORES=8 TF_AVAIL_MB=9000 python3 -I "$D/plugins/tierflow/bin/tf-route" "$@" 2>&1 ); }
has "$(RP --cloud yes 'deploy the api to staging')" "place=local why=hard:deploy" "deploy stays local"
has "$(RP --cloud yes 'rotate the secret in config')" "place=local why=hard:secret" "secrets stay local"
has "$(RP --cloud yes --needs docker 'fix the image build')" "place=local why=hard:docker" "a need the cloud lacks stays local"
has "$(RP --cloud yes 'run mutation tests on all packages and fix survivors')" "place=cloud why=heavy" "heavy repo-only work goes to the cloud"
has "$(RP --cloud no 'run mutation tests on all packages and fix survivors')" "place=local why=hard:no-cloud" "no cloud: local"
has "$(RP --cloud yes 'rename FOO to BAR')" "place=local why=small" "small edit stays local"
has "$(RP --cloud yes --files a.py,b.py 'fix login bug')" "place=local why=small" "two-file fix stays local"
has "$(RP --cloud yes --est-min 45 --files src/,tests/ 'implement the export command')" "place=cloud why=heavy" "long estimate goes to the cloud"
has "$(RP --cloud yes 'summarize foo.py')" "place=local why=hard:role" "read-only roles stay local"
has "$(RP --cloud yes 'fix login bug')" "place=local why=default" "default local"
has "$(cd "$V" && TF_LOAD=50 TF_CORES=2 TF_AVAIL_MB=9000 python3 -I "$D/plugins/tierflow/bin/tf-route" --cloud yes --files src/,tests/,docs/ 'implement the export command' 2>&1)" "place=cloud why=busy" "busy machine sends builder work to the cloud"
has "$(RP --cloud yes --side local 'run mutation tests on all packages and fix survivors')" "place=local why=forced" "--side forces"
# multi-step never goes to a sprinter
has "$(RP 'rename foo in a.py then update the docs in b.md')" "role=tierflow:builder" "multi-step -> builder"
has "$(RP 'rename FOO to BAR')" "role=tierflow:sprinter" "single mechanical step stays sprinter"
has "$(RP '1) bump the version 2) fix the changelog')" "role=tierflow:builder" "numbered steps -> builder"
# model and effort per side
has "$(TF_TIERS=duet RP --cloud yes --side cloud 'rename FOO to BAR')" "model=sonnet" "cloud lifts mech to sonnet"
has "$(TF_TIERS=duet RP --cloud yes --side local 'rename FOO to BAR')" "model=haiku" "local mech stays haiku"
has "$(RP --cloud yes --side cloud 'rename FOO to BAR')" "effort=medium" "cloud effort at least medium"
has "$(RP --cloud yes --side cloud 'fix login bug')" "model=sonnet" "cloud names a model even with tiers off"
# old output on request, byte for byte
eq "$(RP --no-place 'fix login bug')" '1 tier=main role=tierflow:builder effort=medium src=rules reason="default"' "--no-place keeps the 1.6 line"
# learned overrides
mkdir -p "$TF_STATE/tuning"; printf '{"buckets":{"tierflow:sprinter|mech|s|local":{"role":"tierflow:builder","id":"c7"},"tierflow:builder|impl|s|local":{"split":true,"id":"c8"}}}' > "$TF_STATE/tuning/overrides.json"
o="$(RP 'rename FOO to BAR')"; has "$o" "role=tierflow:builder" "override bumps the bucket"; has "$o" "ovr=c7" "override is shown"
has "$(RP 'fix login bug')" "split=yes" "override marks a split"
printf '{"buckets":{"tierflow:verifier|verify|s|local":{"role":"tierflow:sprinter","id":"c9"},"tierflow:builder|impl|s|local":{"role":"tierflow:sprinter","id":"c10"}}}' > "$TF_STATE/tuning/overrides.json"
no "$(RP --role verifier 'check the build')" "ovr=c9" "a verifier is never moved down"
no "$(RP 'fix login bug')" "ovr=c10" "impl work is never moved down to a sprinter"
rm -f "$TF_STATE/tuning/overrides.json"
# capability file adds local-only words
mkdir -p "$V/.tierflow"; printf '{"local_only":["hostd"]}' > "$V/.tierflow/capabilities.json"; ( cd "$V" && git init -q . 2>/dev/null || true )
has "$(RP --cloud yes 'run mutation tests for hostd on all packages')" "place=local why=hard:hostd" "capability local_only word"
rm -rf "$V/.tierflow"
