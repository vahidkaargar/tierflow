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
