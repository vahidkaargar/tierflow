# TierFlow 1.10 flake learning checks. Runs standalone (bash tests/v110-flake.sh) or sourced by tests/v110.sh.
# Uses a temp git repo with a counter-based flaky node test. No network, no claude CLI. Needs git and node.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  FL_STANDALONE=1
fi
if ! command -v git >/dev/null 2>&1 || ! command -v node >/dev/null 2>&1; then
  echo "v110-flake: SKIP (git or node missing)"
  if [ -n "${FL_STANDALONE-}" ]; then echo "v110-flake: $n checks passed"; fi
  return 0 2>/dev/null || exit 0
fi
WS="$(mktemp -d)"
FL_OLD_STATE="${TF_STATE-}"; FL_OLD_TEST="${TF_TEST-}"
export TF_TEST=1 TF_STATE="$WS/state"
mkdir -p "$TF_STATE/watch/tasks"
FL="$D/plugins/tierflow/bin/tf-watch-flake"
W="$TF_STATE/watch"; FD="$W/flake"; RES="$FD/results.jsonl"; QUE="$FD/queue.jsonl"
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
export TF_PROBE=leak

cat > "$WS/drv.py" <<'PYEOF'
import importlib.machinery, importlib.util, json, os, sys, types
def load(p, n):
    l = importlib.machinery.SourceFileLoader(n, p)
    s = importlib.util.spec_from_loader(n, l)
    m = importlib.util.module_from_spec(s)
    l.exec_module(m)
    return m
st = os.environ["TF_STATE"]
fl = load(sys.argv[1], "tfl")
def load_task(tid):
    try:
        with open(os.path.join(st, "watch", "tasks", tid + ".json")) as f:
            return json.load(f)
    except Exception:
        return None
core = types.SimpleNamespace(FINDINGS=os.path.join(st, "watch", "findings.jsonl"), load_task=load_task)
c = sys.argv[2]
if c == "tick":
    fl.tick(core, float(sys.argv[3]))
elif c == "weight":
    print(fl.weight(int(sys.argv[3]), int(sys.argv[4]), float(sys.argv[5]) if len(sys.argv) > 5 else 1.0))
elif c == "pat":
    adv = load(os.path.join(os.path.dirname(sys.argv[1]), "tf-watch-advise"), "tfa")
    p = adv.load_patterns().get(sys.argv[3])
    print("none" if p is None else "%s %s" % (p.get("mode"), p.get("weight")))
elif c == "sig":
    print(fl.sig8(sys.argv[3]))
PYEOF
cat > "$WS/pj.py" <<'PYEOF'
import json, sys
with open(sys.argv[1]) as f:
    txt = f.read()
if sys.argv[1].endswith("l"):
    d = [json.loads(x) for x in txt.splitlines() if x.strip()]
else:
    d = json.loads(txt)
print(eval(sys.argv[2], {"d": d}))
PYEOF
DRV(){ python3 -I "$WS/drv.py" "$FL" "$@"; }
PJ(){ python3 -I "$WS/pj.py" "$@"; }
NOW=1700000000

# repo: commit A (flaky test) dated before the job start, commit B (always passes) dated after
R="$WS/repo"; mkdir -p "$R"
G(){ git -C "$R" "$@"; }
G init -q
mk(){ # $1 = failing condition
cat > "$R/flaky.test.js" <<JSEOF
const test = require('node:test');
const fs = require('fs');
test('flaky thing', () => {
  fs.appendFileSync('$WS/probe', (process.env.TF_PROBE || 'none') + ':' + process.env.CI + '\n');
  let n = 0;
  try { n = +fs.readFileSync('$WS/counter', 'utf8'); } catch (e) {}
  fs.writeFileSync('$WS/counter', String(n + 1));
  if ($1) throw new Error('boom');
});
JSEOF
}
mk "n + 1 === 1 || n + 1 === 3"
G add flaky.test.js
GIT_AUTHOR_DATE="2020-01-01T00:00:00 +0000" GIT_COMMITTER_DATE="2020-01-01T00:00:00 +0000" G commit -q -m A
CA="$(G rev-parse HEAD)"
mk "false"
G add flaky.test.js
GIT_AUTHOR_DATE="2021-01-01T00:00:00 +0000" GIT_COMMITTER_DATE="2021-01-01T00:00:00 +0000" G commit -q -m B
CB="$(G rev-parse HEAD)"
START=1590969600   # 2020-06-01: between A and B
HEAD0="$(G rev-parse HEAD)"

# tasks and findings (the finding line carries the test)
printf '{"id":"tk1","cwd":"%s","startedAt":%s,"sid":"s1"}\n' "$R" "$START" > "$W/tasks/tk1.json"
printf '{"id":"tk2","cwd":"%s","startedAt":%s,"sid":"s1","head":"%s"}\n' "$R" "$START" "$CB" > "$W/tasks/tk2.json"
LINE='node test failed: flaky thing (flaky.test.js:3), 0.1s; run it alone first; log x.log'
FIND(){ # seq task pattern line
  printf '{"seq":%s,"ts":1,"id":"%s","sid":"s1","pattern":"%s","severity":2,"line":"%s"}\n' "$1" "$2" "$3" "$4" >> "$W/findings.jsonl"; }
waitres(){ i=0; while [ "$i" -lt 300 ]; do c=0; [ -f "$RES" ] && c=$(wc -l < "$RES"); [ "$((c+0))" -ge "$1" ] && return 0; sleep 0.2; i=$((i+1)); done; return 1; }
LAUNCH(){ TF_LOAD=0 TF_AVAIL_MB=99999 TF_CORES=4 DRV tick "$NOW"; }

# usage and path safety
rc=0; python3 -I "$FL" bogus >/dev/null 2>&1 || rc=$?
eq "$rc" "6" "usage rc"
rc=0; python3 -I "$FL" run ../evil >/dev/null 2>&1 || rc=$?
eq "$rc" "6" "run refuses a path-like id"

# S1: heavy load -> WAIT, finding queued, nothing runs
FIND 1 tk1 test-fail "tk1: $LINE"
FIND 2 tk1 rc-mask "tk1: not a test finding"
TF_LOAD=999 DRV tick "$NOW"
eq "$(wc -l < "$QUE" | tr -d ' ')" "1" "one queue row (rc-mask ignored)"
sleep 1
[ ! -e "$RES" ] && ok || { echo "FAIL: ran under TF_LOAD=999"; exit 1; }
eq "$(G worktree list | wc -l | tr -d ' ')" "1" "no worktree under load"
eq "$(PJ "$FD/state.json" 'list(d["items"].values())[0]["status"]')" "queued" "item waits"

# S2: lock held by a running job -> tick skipped
python3 -I -c 'import fcntl,os,sys,time
fd=os.open(sys.argv[1],os.O_RDWR|os.O_CREAT);fcntl.flock(fd,2);open(sys.argv[2],"w").write("1");time.sleep(8)' "$FD/lock" "$WS/held" &
HP=$!
i=0; while [ ! -e "$WS/held" ] && [ "$i" -lt 50 ]; do sleep 0.1; i=$((i+1)); done
LAUNCH
sleep 1
[ ! -e "$RES" ] && ok || { echo "FAIL: tick ran while lock held"; exit 1; }
kill "$HP" 2>/dev/null; wait "$HP" 2>/dev/null || true

# S3: free lock + LAUNCH -> detached run; flaky 2/5 at commit A (rev-list fallback, no head)
rm -f "$WS/counter" "$WS/probe"
LAUNCH
waitres 1 && ok || { echo "FAIL: no result row"; exit 1; }
eq "$(PJ "$RES" 'd[0]["verdict"]')" "flaky" "verdict flaky"
eq "$(PJ "$RES" 'd[0]["fails"]')" "2" "fails 2"
eq "$(PJ "$RES" 'd[0]["k"]')" "2/5" "k/5"
eq "$(PJ "$RES" 'd[0]["commit"]')" "$CA" "commit by rev-list fallback"
eq "$(cat "$WS/counter")" "5" "five sequential runs"
eq "$(sort -u "$WS/probe")" "none:1" "run env: no session env, CI=1"
eq "$(G rev-parse HEAD)" "$HEAD0" "live HEAD unchanged"
eq "$(G status --porcelain | wc -l | tr -d ' ')" "0" "live tree clean"
eq "$(G worktree list | wc -l | tr -d ' ')" "1" "worktrees back to one"
n_wt=0; [ -d "$FD/wt" ] && n_wt="$(ls "$FD/wt" | wc -l | tr -d ' ')"
eq "$n_wt" "0" "wt folder empty"
SIG="$(DRV sig 'flaky thing')"
LF="$W/patterns/learned-flake.json"
eq "$(PJ "$LF" 'd[0]["id"]')" "flaky-$SIG" "learned id"
eq "$(PJ "$LF" 'd[0]["mode"]')" "trial" "learned mode trial"
eq "$(PJ "$LF" 'd[0]["weight"]')" "0.5" "learned weight 0.5"
eq "$(PJ "$LF" 'd[0]["kind"]')" "log" "learned kind"
eq "$(PJ "$LF" 'd[0]["advice"]')" "known flaky (2/5): re-run it alone before fixing" "learned advice"
eq "$(PJ "$LF" '"action" in d[0]')" "False" "learned entry has no action"
eq "$(DRV pat "flaky-$SIG")" "trial 0.5" "engine loads it as trial"

# dedupe: same project+test+commit is not queued twice
FIND 3 tk1 test-fail "tk1: $LINE"
LAUNCH
sleep 1
eq "$(wc -l < "$QUE" | tr -d ' ')" "1" "dedupe"
eq "$(wc -l < "$RES" | tr -d ' ')" "1" "no second run"

# S4: head recorded -> commit B, passes 0/5; counts as a right verdict
rm -f "$WS/counter"
FIND 4 tk2 test-fail "tk2: $LINE"
LAUNCH
waitres 2 && ok || { echo "FAIL: no second result"; exit 1; }
eq "$(PJ "$RES" 'd[1]["verdict"]')" "passes" "verdict passes"
eq "$(PJ "$RES" 'd[1]["commit"]')" "$CB" "commit from head field"
eq "$(PJ "$W/pattern-stats.json" 'd["flaky-'"$SIG"'"]["confirmed"]')" "1" "confirmed 1"
eq "$(PJ "$LF" 'd[0]["weight"]')" "0.6" "weight 0.5+0.1"
eq "$(G worktree list | wc -l | tr -d ' ')" "1" "worktrees back to one after 2nd"

# weight math (shipped base 1.0)
eq "$(DRV weight 0 0)" "1.0" "w 0/0"
eq "$(DRV weight 5 0)" "1.5" "w 5/0"
eq "$(DRV weight 30 0)" "2.0" "w clamp hi"
eq "$(DRV weight 0 3)" "0.4" "w 0/3"
eq "$(DRV weight 2 1)" "1.0" "w 2/1"
eq "$(DRV weight 0 10)" "0.0" "w clamp lo"
eq "$(DRV weight 1 0 0.5)" "0.6" "w learned base"

# S6: mark wrong x3 in trial -> off; rollback restores trial
FIND 10 tk1 "flaky-$SIG" "flaky"
FIND 11 tk1 "flaky-$SIG" "flaky"
FIND 12 tk1 "flaky-$SIG" "flaky"
rc=0; python3 -I "$FL" mark 10 wrong >/dev/null 2>&1 || rc=$?
eq "$rc" "0" "mark rc"
eq "$(PJ "$LF" 'd[0]["weight"]')" "0.4" "weight after 1 wrong (0.6-0.2)"
eq "$(PJ "$LF" 'd[0]["mode"]')" "trial" "still trial after 1"
python3 -I "$FL" mark 11 wrong >/dev/null; python3 -I "$FL" mark 12 wrong >/dev/null
eq "$(PJ "$LF" 'd[0]["mode"]')" "off" "off after 3 wrong"
eq "$(DRV pat "flaky-$SIG")" "off 0.0" "engine sees mode off"
eq "$(PJ "$W/pattern-stats.json" 'd["flaky-'"$SIG"'"]["false"]')" "3" "false 3"
out="$(python3 -I "$FL" patterns log 2>&1)"
has "$out" "flaky-$SIG" "log shows id"
python3 -I "$FL" patterns rollback "flaky-$SIG" >/dev/null
eq "$(PJ "$LF" 'd[0]["mode"]')" "trial" "rollback restores trial"
CLOG="$W/patterns/CHANGELOG.jsonl"
eq "$(PJ "$CLOG" 'd[-1]["op"]')" "rollback" "changelog has rollback"
rc=0; python3 -I "$FL" mark 9999 right >/dev/null 2>&1 || rc=$?
eq "$rc" "3" "mark unknown finding rc"
rc=0; python3 -I "$FL" mark 10 maybe >/dev/null 2>&1 || rc=$?
eq "$rc" "6" "mark bad verdict rc"

# S7: promote trial -> active at confirmed>=5, precision>=0.8
python3 -I -c 'import json,sys
p=sys.argv[1]; d=json.load(open(p))
d.append({"id":"flaky-abcd1234","kind":"log","match":"abcd","advice":"known flaky (1/5): re-run it alone before fixing","mode":"trial","weight":0.5})
json.dump(d,open(p,"w"))' "$LF"
for s in 20 21 22 23 24; do FIND $s tk1 flaky-abcd1234 "x"; done
for s in 20 21 22 23; do python3 -I "$FL" mark $s right >/dev/null; done
eq "$(DRV pat flaky-abcd1234)" "trial 0.9" "4 right: still trial"
python3 -I "$FL" mark 24 right >/dev/null
eq "$(DRV pat flaky-abcd1234)" "active 1.0" "5 right: active"

# S8: shipped test-fail marked wrong x3 -> weight 0.4 < 0.5 -> trial; override only, no action
for s in 30 31 32; do FIND $s tk1 test-fail "x"; python3 -I "$FL" mark $s wrong >/dev/null; done
eq "$(DRV pat test-fail)" "trial 0.4" "shipped demoted to trial"
eq "$(PJ "$LF" '[x for x in d if x["id"]=="test-fail"][0].get("action")')" "None" "override has no action"
eq "$(PJ "$LF" 'sorted([x["id"] for x in d]) == sorted(["flaky-'"$SIG"'", "flaky-abcd1234", "test-fail"])')" "True" "ids in learned file"

rm -rf "$WS"
if [ -n "$FL_OLD_STATE" ]; then export TF_STATE="$FL_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$FL_OLD_TEST" ]; then export TF_TEST="$FL_OLD_TEST"; else unset TF_TEST; fi
unset GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL TF_PROBE
if [ -n "${FL_STANDALONE-}" ]; then echo "v110-flake: $n checks passed"; fi
