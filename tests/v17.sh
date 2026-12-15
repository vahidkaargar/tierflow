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
mktr(){ # file nTurns model
  : > "$1"; printf '{"type":"user","timestamp":"2026-12-15T10:00:00.000Z","message":{"role":"user","content":"Brief line 1\\nline 2\\nline 3"}}\n' >> "$1"
  i=0; while [ $i -lt "$2" ]; do i=$((i+1)); printf '{"type":"assistant","timestamp":"2026-12-15T10:%02d:00.000Z","message":{"id":"m%s","model":"%s","usage":{"input_tokens":10,"output_tokens":5,"cache_read_input_tokens":100}}}\n' $((i<59?i:59)) "$i" "$3" >> "$1"; done; }
mktr "$V/t1.jsonl" 3 claude-sonnet-4-5-20250929
c0="$(lcount)"
printf '%s' "{\"agent_type\":\"tierflow:builder\",\"agent_transcript_path\":\"$V/t1.jsonl\",\"last_assistant_message\":\"STEP: S4 | RESULT: done\\nFILES: a\"}" | python3 -I "$H" subagent-stop
eq "$(lcount)" "$((c0+1))" "hook writes one ledger row"
row="$(tail -n 1 "$LEDGER")"
for kv in '"src": "hook"' '"model": "sonnet"' '"turns": 3' '"wall_s": 180' '"result": "pass"' '"step": "S4"' '"brief_lines": 3' '"tokens": 345' '"side": "local"'; do has "$row" "$kv" "hook row $kv"; done
mktr "$V/t2.jsonl" 40 claude-haiku-4-5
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

# ---- T8-T10 handoff: lean brief, receipts, train, reclaim, lost jobs ----
export GIT_CONFIG_GLOBAL="$TF_STATE/gitconfig" TF_PROJECT=p4 TF_CLOUD_CMD="$CL/fake-claude" TF_LOAD=0.1 TF_CORES=8 TF_AVAIL_MB=9000
B2="$V/bare2.git"; W2="$V/app2"; G="$V/gh"; mkdir -p "$G/prs" "$G/rc" "$G/br"
git config --global url."$B2".insteadOf https://github.com/acme/app2.git
git init -q --bare "$B2"; git init -q "$W2"
( cd "$W2" && mkdir -p src docs && for f in a b c d; do echo "$f" > src/$f.py; done && echo plan > docs/plan.md && git add -A && git commit -qm init \
  && git remote add origin https://github.com/acme/app2.git && git push -qu origin main )
cat > "$G/fake-gh" <<GH
#!/bin/sh
G="$G"
GH
cat >> "$G/fake-gh" <<'GH'
a="$*"
case "$a" in
  *"pulls?head="*) b="${a#*head=acme:}"; b="${b%%&*}"; s="$(basename "$b" | sed 's/-r[0-9]*$//')"; cat "$G/prs/$s.json" 2>/dev/null || echo '[]';;
  *"/contents/.tierflow/receipts/"*) f="${a##*/}"; f="${f%%\?*}"; s="${f%.json}"; [ -f "$G/rc/$s.json" ] && cat "$G/rc/$s.json" || { echo '{"message":"Not Found"}'; exit 1; };;
  *"/files"*) echo '[{"filename":"src/a.py","additions":3,"deletions":1}]';;
  *"/branches/"*) s="$(basename "${a##*/branches/}" | sed 's/-r[0-9]*$//')"; [ -f "$G/br/$s.json" ] && cat "$G/br/$s.json" || { echo '{"message":"Branch not found"}'; exit 1; };;
  *search/issues*) echo '{"items":[]}';;
  *"pulls?state=open"*) echo '[]';;
  *labels*) echo '[]';;
  *) echo '{}';;
esac
GH
chmod +x "$G/fake-gh"; export TF_GH="$G/fake-gh"
C2(){ ( cd "$W2" && python3 -I "$D/plugins/tierflow/bin/tf-cloud" "$@" 2>&1 ); }
M2(){ ( cd "$W2" && python3 -I "$D/plugins/tierflow/bin/tf-mission" "$@" 2>&1 ); }
K2(){ ( cd "$W2" && TF_COORD_DIR="$V/coord4" python3 -I "$D/plugins/tierflow/bin/tf-coord" "$@" 2>&1 ); }
mid="$(basename "$(M2 new "p4 mission")" .json)"; M2 cloud on >/dev/null
M2 step S1 todo --agent tierflow:builder --files src/a.py --accept "pytest -q tests/test_a.py" --note "fix a" >/dev/null
lg="$(C2 brief S1)"
has "$lg" "This message is your whole brief" "no committed rules: legacy brief"
# commit the contract files
( cd "$W2" && python3 -I "$D/plugins/tierflow/bin/tf-doctor" init >/dev/null && git add -A .tierflow && git commit -qm rules && git push -q )
bf="$(C2 brief S1)"
[ "$(printf '%s\n' "$bf" | wc -l | tr -d ' ')" -le 12 ] && ok || { echo "FAIL: lean brief over 12 lines: $bf"; exit 1; }
[ "${#bf}" -le 2000 ] && ok || { echo "FAIL: lean brief over 2000 chars"; exit 1; }
has "$bf" "read .tierflow/worker-rules.md" "lean brief points to the rules file"
has "$bf" "bash .tierflow/bootstrap.sh" "lean brief runs the bootstrap"
has "$bf" ".tierflow/receipts/$mid/S1.json" "lean brief names the receipt path"
has "$bf" "Accept: pytest -q tests/test_a.py" "lean brief keeps the acceptance command"
has "$bf" "Ask nothing" "no back-and-forth"
M2 step S2 todo --agent tierflow:builder --files src/b.py --note "fix b" --detail "$(printf 'x%.0s' $(seq 1 500))" >/dev/null
has "$(C2 brief S2)" "This message is your whole brief" "long detail without a ref: legacy brief"
M2 step S2 todo --agent tierflow:builder --files src/b.py --note "fix b" --detail "" --detail-ref docs/plan.md >/dev/null
has "$(C2 brief S2)" "Detail file: docs/plan.md" "detail ref in the lean brief"
M2 step S3 todo --agent tierflow:builder --files src/c.py --note "fix c" >/dev/null
M2 step S4 todo --agent tierflow:builder --files src/d.py --note "fix d" >/dev/null
for s in S1 S2 S3; do C2 dispatch "$s" >/dev/null; done
eq "$(M2 show --json | python3 -I -c 'import json,sys;s=json.load(sys.stdin)["steps"];print(s["S1"]["brief"],s["S1"]["state"])')" "lean doing" "dispatch records the brief kind"
# PRs: S1 with a receipt file, S2 body only, S3 blocked
pr(){ printf '[{"number":%s,"state":"open","draft":true,"html_url":"https://github.com/acme/app2/pull/%s","head":{"ref":"tf/%s/%s"},"body":"%s","labels":[],"created_at":"2026-12-15T10:00:00Z"}]' "$1" "$1" "$mid" "$2" "$3" > "$G/prs/$2.json"; }
rcpt(){ python3 -I -c 'import base64,json,sys; print(json.dumps({"content": base64.b64encode(sys.argv[1].encode()).decode(), "encoding":"base64"}))' "$2" > "$G/rc/$1.json"; }
pr 11 S1 'STEP: S1 | RESULT: done'; rcpt S1 "{\"v\":1,\"mission\":\"$mid\",\"step\":\"S1\",\"result\":\"done\",\"verified\":\"yes\",\"checks\":[{\"cmd\":\"npm run lint\",\"rc\":0}],\"files\":[\"src/a.py\"],\"model\":\"sonnet\",\"turns\":12,\"wall_min\":34,\"env\":{\"python\":\"3.12.3\",\"tierflow\":\"1.7.0\"}}"
pr 12 S2 'STEP: S2 | RESULT: done\nWORKER-VERIFIED: no'
pr 13 S3 'STEP: S3 | RESULT: blocked'; rcpt S3 "{\"v\":1,\"step\":\"S3\",\"result\":\"blocked\",\"verified\":\"no\",\"blocker\":\"needs the vault service\"}"
c0="$(lcount)"; po="$(C2 poll)"
has "$po" "S1 cloud pr=https://github.com/acme/app2/pull/11" "poll finds S1"
eq "$(M2 show --json | python3 -I -c 'import json,sys;s=json.load(sys.stdin)["steps"];print(s["S1"]["state"],s["S1"]["wverified"],s["S2"]["state"],s["S3"]["state"])')" "done yes done blocked" "poll reads receipts: verified, body-only, blocked"
has "$(M2 show --json)" "needs the vault service" "blocker text kept on the step"
cr="$(grep '"src": "cloud"' "$LEDGER" | grep '"step": "S1"' | tail -n 1)"
for kv in '"receipt": "file"' '"result": "pass"' '"wall_s": 2040' '"model": "sonnet"' '"brief": "lean"' '"side": "cloud"'; do has "$cr" "$kv" "cloud ledger row $kv"; done
has "$(grep '"src": "cloud"' "$LEDGER" | grep '"step": "S2"' | tail -n 1)" '"receipt": "body"' "body-only receipt measured"
[ -f "$TF_STATE/cloud-probes/$mid-S1.json" ] && ok || { echo "FAIL: cloud probe not saved"; exit 1; }
C2 poll >/dev/null; eq "$(grep '"src": "cloud"' "$LEDGER" | grep -c '"step": "S1"')" "1" "a second poll adds no row"
rv="$(C2 receipt S1)"; has "$rv" "result=done verified=yes" "receipt command"; has "$rv" "files=1 +3 -1" "receipt shows the diff stat"
[ "$(printf '%s\n' "$rv" | wc -l | tr -d ' ')" -le 8 ] && ok || { echo "FAIL: receipt over 8 lines"; exit 1; }
# T9 merge train: S1 and S4 verified (S4 conflicts with S1), S2 not verified
br(){ ( cd "$W2" && git switch -q -c "tf/$mid/$1" main && printf '%s\n' "$3" > "$2" && git commit -qam "$1" && git push -q origin "tf/$mid/$1" && git switch -q main ); }
br S1 src/a.py "a from S1"; br S4 src/a.py "a from S4"; br S2 src/b.py "b from S2"
M2 step S4 done --where cloud --pr https://github.com/acme/app2/pull/14 --branch "tf/$mid/S4" --worker-verified yes --accept "true" >/dev/null
M2 step S2 done --where cloud --pr https://github.com/acme/app2/pull/12 --branch "tf/$mid/S2" --worker-verified no >/dev/null
tp="$(C2 train)"; has "$tp" "TRAIN-PLAN prs=#11 #14" "train plan lists verified drafts in order"; no "$tp" "#12" "unverified draft not in the train"
ta="$(C2 train --apply)"
has "$ta" "TRAIN-STAGED" "train staged"; has "$ta" "prs=#11" "first PR merged"; has "$ta" "dropped=#14" "conflicting PR dropped"
has "$ta" "accept=pytest -q tests/test_a.py" "train prints the acceptance commands"
tpath="$(printf '%s' "$ta" | sed -n 's/.*path=\([^ ]*\).*/\1/p')"
eq "$(cat "$tpath/src/a.py")" "a from S1" "combined tip has S1's change"
has "$(C2 train --apply --half 2)" "prs=#14" "second half stages the rest"
C2 train --clean >/dev/null; [ ! -d "$tpath" ] && ok || { echo "FAIL: train worktree left"; exit 1; }
# T10 tick: reclaim a silent cloud step, keep a slow one, LOST jobs, TRAIN-DUE
old=$(( $(date +%s) - 4*3600 ))
M2 step R1 doing --agent tierflow:builder --where cloud --files docs/r1.md --cloud-session session_R1 --branch "tf/$mid/R1" --attempt 1 --started $old >/dev/null
M2 step R2 doing --agent tierflow:builder --where cloud --files docs/r2.md --cloud-session session_R2 --branch "tf/$mid/R2" --attempt 1 --started $old >/dev/null
printf '{"name":"x","commit":{"commit":{"committer":{"date":"%s"}}}}' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$G/br/R2.json"
t="$(K2 tick)"
has "$t" "RECLAIM? R1" "silent step found (dry)"; no "$t" "R2" "a step with recent commits is slow, not silent"
t="$(K2 tick --apply)"
has "$t" "RECLAIM R1 -> local" "silent step reclaimed"
eq "$(M2 show --json | python3 -I -c 'import json,sys;s=json.load(sys.stdin)["steps"]["R1"];print(s["state"],s["where"])')" "fail local" "reclaimed step runs here next"
has "$(grep '"step": "R1"' "$LEDGER" | tail -n 1)" '"result": "lost"' "reclaim measured as lost"
has "$(C2 split)" "R1 local" "split places the reclaimed step here"
mkdir -p "$TF_STATE/watch"; now=$(( $(date +%s) * 1000 ))
printf '{"tasks":{"gate-z1":{"task":"gate-z1","pid":999999999,"start":"1","cmd":"npm run gate","deadline":3600,"startedAt":%s,"lastOutput":%s}}}' $((now-3600000)) $((now-600000)) > "$TF_STATE/watch/registry.json"
has "$(K2 tick)" "LOST gate-z1 -> rerun" "lost job reported once"
no "$(K2 tick)" "LOST gate-z1" "lost job not repeated"
printf '{"train_due_drafts": 2}' > "$TF_STATE/tuning/params.json"
has "$(K2 tick)" "TRAIN-DUE" "many unverified drafts make the train due"
rm -f "$TF_STATE/tuning/params.json" "$TF_STATE/watch/registry.json"
[ "$(K2 tick | wc -l | tr -d ' ')" -le 8 ] && ok || { echo "FAIL: tick over 8 lines"; exit 1; }
M2 status DONE >/dev/null
unset GIT_CONFIG_GLOBAL TF_PROJECT TF_CLOUD_CMD TF_GH TF_LOAD TF_CORES TF_AVAIL_MB

# ---- T11 tuner loop ----
TL="$TF_STATE/metrics/ledger.jsonl"; cp "$TL" "$V/ledger.bak"
rm -f "$TL" "$TF_STATE/tuning/changes.jsonl" "$TF_STATE/tuning/params.json" "$TF_STATE/tuning/overrides.json"
NOW=$(date +%s)
addrow(){ python3 -I -c "$PYL"'import json; t=L(sys.argv[1]); t.append(json.loads(sys.argv[2]))' "$D/plugins/tierflow/bin/tf-metrics" "$1"; }
# deadline-bound family: 3 timeouts and 3 passes -> false timeouts 50%
for i in 1 2 3; do addrow "{\"ts\":$((NOW-1000)),\"src\":\"watch\",\"cmd_family\":\"npm run test:v1\",\"result\":\"timeout\",\"wall_s\":2400,\"deadline_s\":2400}"; done
for i in 1 2 3; do addrow "{\"ts\":$((NOW-1000)),\"src\":\"watch\",\"cmd_family\":\"npm run test:v1\",\"result\":\"pass\",\"wall_s\":1700}"; done
has "$(TT fit)" "deadline_mult 1.5 -> 1.875" "fit proposes a bounded step up"
eq "$(TT show | grep '^deadline_mult=' | cut -d' ' -f1)" "deadline_mult=1.5" "fit changes nothing"
tk="$(TF_TUNE_NOW=$NOW TT tick)"; has "$tk" "TUNE trial c1 deadline_mult 1.5->1.875" "tick applies one change"
has "$(TT show)" "deadline_mult=1.875" "param written"
no "$(TF_TUNE_NOW=$NOW TT tick)" "deadline_mult" "no second change for an open trial"
# after the change, timeouts get worse -> rollback
for i in 1 2 3 4 5 6 7 8; do addrow "{\"ts\":$((NOW+100)),\"src\":\"watch\",\"cmd_family\":\"npm run test:v1\",\"result\":\"timeout\",\"wall_s\":2400}"; done
addrow "{\"ts\":$((NOW+100)),\"src\":\"watch\",\"cmd_family\":\"npm run test:v1\",\"result\":\"pass\",\"wall_s\":1700}"
has "$(TF_TUNE_NOW=$((NOW+200)) TT tick)" "TUNE rolled back c1 deadline_mult" "worse metric rolls back"
has "$(TT show)" "deadline_mult=1.5 " "old value restored"
has "$(TT log)" "c1" "log lists the change"; has "$(TT log)" "rolled-back" "log shows the state"
# a kept change
rm -f "$TL" "$TF_STATE/tuning/changes.jsonl" "$TF_STATE/tuning/params.json"
for i in 1 2 3; do addrow "{\"ts\":$((NOW-1000)),\"src\":\"watch\",\"cmd_family\":\"make e2e\",\"result\":\"timeout\",\"wall_s\":600}"; done
for i in 1 2 3; do addrow "{\"ts\":$((NOW-1000)),\"src\":\"watch\",\"cmd_family\":\"make e2e\",\"result\":\"pass\",\"wall_s\":500}"; done
TF_TUNE_NOW=$NOW TT tick >/dev/null
for i in $(seq 1 9); do addrow "{\"ts\":$((NOW+100)),\"src\":\"watch\",\"cmd_family\":\"make e2e\",\"result\":\"pass\",\"wall_s\":500}"; done
has "$(TF_TUNE_NOW=$((NOW+200)) TT tick)" "TUNE kept c1" "better metric keeps the change"
# frozen: nothing applied
rm -f "$TF_STATE/tuning/changes.jsonl" "$TF_STATE/tuning/params.json"; TT freeze >/dev/null
eq "$(TF_TUNE_NOW=$NOW TT tick)" "TUNE frozen" "frozen tuner applies nothing"
[ ! -e "$TF_STATE/tuning/changes.jsonl" ] || [ ! -s "$TF_STATE/tuning/changes.jsonl" ] && ok || { echo "FAIL: frozen tuner wrote a change"; exit 1; }
TT unfreeze >/dev/null
# routing overrides: sprinter bucket escalating 4 of 6 -> builder
rm -f "$TL" "$TF_STATE/tuning/changes.jsonl"
for r in escalate escalate escalate fail pass pass; do addrow "{\"ts\":$((NOW-500)),\"src\":\"hook\",\"role\":\"tierflow:sprinter\",\"kind\":\"mech\",\"size\":\"m\",\"side\":\"local\",\"result\":\"$r\"}"; done
has "$(TF_TUNE_NOW=$NOW TT tick)" "ovr:tierflow:sprinter|mech|m|local" "override proposed and applied"
has "$(cat "$TF_STATE/tuning/overrides.json")" '"role": "tierflow:builder"' "override file written"
has "$(cd "$V" && python3 -I "$D/plugins/tierflow/bin/tf-route" --size m 'rename the FOO constant' 2>&1)" "ovr=c1" "tf-route follows the learned override"
# forbidden keys never written, whatever the ledger says
python3 -I -c "$PYL"'
import json, os, random
t = L(sys.argv[1])
for k in ("hooks-mode", "retry_max", "train_gates", "enabled", "ALWAYS_LEAD", "ovr:tierflow:verifier|verify|s|local", "ovr:tierflow:leader|plan|s|local"):
    try:
        (t.set_override(k[4:], {"role": "tierflow:sprinter"}) if k.startswith("ovr:") else t.set_param(k, 1))
        sys.exit("allowed " + k)
    except t.Forbidden:
        pass
try:
    t.set_override("tierflow:builder|impl|s|local", {"role": "tierflow:sprinter"}); sys.exit("impl downgrade allowed")
except t.Forbidden:
    pass
random.seed(7)
m = t._metrics()
roles = ["tierflow:sprinter", "tierflow:builder", "tierflow:verifier", "tierflow:leader", "tierflow:scout"]
for i in range(50):
    os.remove(m.LEDGER) if os.path.exists(m.LEDGER) else None
    for j in range(40):
        m.append({"ts": 1, "src": random.choice(["hook", "mission", "cloud", "watch"]), "role": random.choice(roles),
                  "kind": random.choice(["mech", "impl", "verify", "plan"]), "size": random.choice("sml"), "side": random.choice(["local", "cloud"]),
                  "result": random.choice(["pass", "fail", "escalate", "capped", "lost", "timeout"]), "wall_s": random.randint(1, 9000),
                  "cmd_family": random.choice(["a", "b"])})
    for key, new, why, met in t.proposals(m.rows(), t.load_params()):
        assert t.allowed_key(key), key
        if key.startswith("ovr:"):
            assert key.split("|")[0][4:] in ("tierflow:sprinter", "tierflow:builder"), key
print("ok")' "$D/plugins/tierflow/bin/tf-tune" >/dev/null && ok || { echo "FAIL: tuner allowed a forbidden change"; exit 1; }
rm -f "$TL" "$TF_STATE/tuning/changes.jsonl" "$TF_STATE/tuning/overrides.json" "$TF_STATE/tuning/params.json"

# ---- T12 forecasts ----
BG(){ ( cd "$V" && TF_PROJECT=v17f python3 -I "$D/plugins/tierflow/bin/tf-budget" "$@" 2>&1 ); }
MF(){ ( cd "$V" && TF_PROJECT=v17f python3 -I "$D/plugins/tierflow/bin/tf-mission" "$@" 2>&1 ); }
fm="$(basename "$(MF new "forecast mission")" .json)"
MF step F1 todo --agent tierflow:builder >/dev/null; MF step F2 todo --agent tierflow:sprinter >/dev/null; MF step F3 doing --agent tierflow:builder >/dev/null
has "$(MF show --json)" '"fc_tokens"' "doing stores the forecast made at start"
f="$(BG forecast)"; has "$f" "BUDGET: spent 0" "forecast line"; has "$f" "open fc p50" "forecast p50"; has "$f" " ok" "under forecast: ok"
addrow "{\"src\":\"hook\",\"mission\":\"$fm\",\"role\":\"tierflow:builder\",\"tokens\":90000000,\"result\":\"pass\"}"
rc=0; f="$(BG forecast)" || rc=$?; has "$f" " over" "overspend is an alert"; eq "$rc" "0" "an alert never fails"
dg="$(cd "$V" && TF_PROJECT=v17f TF_COORD_DIR="$V/coordf" python3 -I "$D/plugins/tierflow/bin/tf-coord" digest 2>&1)"
has "$dg" "BUDGET:" "digest carries the budget line"
nl1="$(python3 -I -c 'import json,sys;print(sum(1 for x in json.load(open(sys.argv[1]))["leads"].values() if x["kind"]=="budget"))' "$V/coordf/leads.json")"
eq "$nl1" "1" "one budget lead"
( cd "$V" && TF_PROJECT=v17f TF_COORD_DIR="$V/coordf" python3 -I "$D/plugins/tierflow/bin/tf-coord" digest >/dev/null 2>&1 )
eq "$(python3 -I -c 'import json,sys;print(sum(1 for x in json.load(open(sys.argv[1]))["leads"].values() if x["kind"]=="budget"))' "$V/coordf/leads.json")" "1" "no second budget lead the same day"
MF status DONE >/dev/null

# ---- T13 invisible runs ----
rm -f "$TF_STATE/tuning/last-run.txt" "$V/tuned"
t0=$(date +%s%N)
printf '{"session_id":"sx"}' | TF_TUNE_CMD="sleep 2; touch $V/tuned" python3 -I "$H" session-start
t1=$(date +%s%N); [ $(( (t1-t0)/1000000 )) -lt 1500 ] && ok || { echo "FAIL: session-start waited for the tuner"; exit 1; }
sleep 3; [ -e "$V/tuned" ] && ok || { echo "FAIL: session-start did not start the tuner"; exit 1; }
rm -f "$V/tuned"
printf '{"session_id":"sx"}' | TF_TUNE_CMD="touch $V/tuned" python3 -I "$H" session-start; sleep 1
[ ! -e "$V/tuned" ] && ok || { echo "FAIL: tuner started again inside 6 hours"; exit 1; }
cp "$V/ledger.bak" "$TL"

# ---- T14 docs and install ----
RM="$(cat "$D/README.md")"
for w in tf-metrics tf-tune tf-doctor "place=" "tf-cloud train" "receipt"; do has "$RM" "$w" "README documents $w"; done
has "$(grep '^CMDS=' "$D/install.sh")" "tf-metrics tf-tune tf-doctor" "installer links the new commands"
has "$(cat "$D/plugins/tierflow/skills/run/routing.md")" "place=" "routing.md documents place="
has "$(cat "$D/plugins/tierflow/skills/coord/SKILL.md")" "RECLAIM" "coord skill knows RECLAIM"
has "$(cat "$D/plugins/tierflow/skills/run/cloud.md")" "tf-cloud train" "cloud.md uses the train"
has "$(cat "$D/plugins/tierflow/skills/doctor/SKILL.md")" "tf-doctor parity" "doctor runs parity"
