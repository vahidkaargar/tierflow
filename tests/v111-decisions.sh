# TierFlow 1.11 tf-decisions checks (list, show, outcome, needs, batch, decided today). Runs standalone (bash tests/v111-decisions.sh) or sourced by tests/v111.sh.
# Fake clock (TF_NOW), temp state and repo, stub tf-coord, empty HOME. No network, no claude CLI.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  DC_STANDALONE=1
fi
DC="$(mktemp -d)"
DC_OLD_STATE="${TF_STATE-}"; DC_OLD_HOME="${HOME-}"; DC_OLD_NOW="${TF_NOW-}"; DC_OLD_TZ="${TZ-}"; DC_OLD_TEST="${TF_TEST-}"
DC_OLD_COORD="${TF_COORD_BIN-}"; DC_OLD_REPOS="${TF_DECISIONS_REPOS-}"; DC_OLD_CC="${CLAUDECODE-}"; DC_OLD_VC="${TF_VOICE_CLAUDE-}"
export TF_STATE="$DC/state" HOME="$DC/home" TZ=UTC TF_TEST=1 TF_NOW=1800000000
unset CLAUDECODE TF_DECISIONS_REPOS TF_DECISIONS_LOG TF_DECISIONS_OWNER TF_COORD_DIR
mkdir -p "$TF_STATE" "$HOME"
DB="$D/plugins/tierflow/bin/tf-decisions"
[ -f "$DB" ] && ok || { echo "FAIL: tf-decisions missing"; exit 1; }
FIX="$D/tests/fixtures/v111-decisions/log.jsonl"
[ -f "$FIX" ] && ok || { echo "FAIL: fixture missing"; exit 1; }
# a failing model stub: nothing in these checks may need the voice rewrite
printf '#!/bin/sh\nexit 1\n' > "$DC/voice-stub"; chmod +x "$DC/voice-stub"; export TF_VOICE_CLAUDE="$DC/voice-stub"
R="$DC/repo"; mkdir -p "$R/.tierflow/decisions"; cp "$FIX" "$R/.tierflow/decisions/log.jsonl"
LOG="$R/.tierflow/decisions/log.jsonl"
T(){ (cd "$R" && python3 -I "$DB" "$@"); }
wl(){ awk 'END{print NR}' "$1"; }
pj(){ python3 -I -c 'import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))' "$1"; }

# --- list
out="$(T list)"; eq "$?" "0" "list rc"
has "$out" "d-aaaa111111" "list shows decision a"
has "$out" "d-dddd444444" "list shows decision d"
has "$out" "plain files" "list shows the question"
case "$out" in *"not json"*) echo "FAIL: corrupt line leaked into list"; exit 1;; *) ok;; esac
rows="$(printf '%s\n' "$out" | grep -c '^d-')"; eq "$rows" "5" "list has 5 decisions (outcome line is not a row)"
has "$(printf '%s\n' "$out" | grep '^d-eeee555555')" "bad" "list shows folded outcome bad"
out="$(T list --n 2)"; eq "$(printf '%s\n' "$out" | grep -c '^d-')" "2" "list --n 2"
has "$out" "d-dddd444444" "list --n keeps newest"
out="$(cd "$DC" && python3 -I "$DB" list --project "$R")"; eq "$?" "0" "list --project path rc"
has "$out" "d-aaaa111111" "list --project path"
out="$(cd "$DC" && python3 -I "$DB" list --project nope 2>&1)"; eq "$?" "6" "list unknown project rc"
out="$(T list --json)"; eq "$(printf '%s' "$out" | pj 'len(d)')" "5" "list --json count"
eq "$(printf '%s' "$out" | pj '[x for x in d if x["id"]=="d-eeee555555"][0]["outcome"]')" "bad" "list --json folded outcome"
out="$(T list --n x 2>&1)"; eq "$?" "6" "list bad --n rc"
mkdir -p "$DC/empty/.tierflow"; out="$(cd "$DC/empty" && python3 -I "$DB" list)"; eq "$?" "0" "list empty rc"
has "$out" "No decisions" "list empty says so"

# --- show
out="$(T show d-aaaa111111)"; eq "$?" "0" "show rc"
has "$out" "plain files" "show question"
has "$out" "planner" "show mindset"
has "$out" "0.55" "show confidence"
out="$(T show d-eeee555555)"; has "$out" "bad" "show folded outcome"; has "$out" "was wrong" "show outcome note"
out="$(T show d-nothere 2>&1)"; eq "$?" "3" "show unknown rc"
out="$(T show '../x' 2>&1)"; eq "$?" "6" "show bad id rc"
out="$(T show d-aaaa111111 --json)"; eq "$(printf '%s' "$out" | pj 'd["id"]')" "d-aaaa111111" "show --json"

# --- outcome: append only, never rewrites
cp "$LOG" "$DC/log.before"; before_n="$(wl "$LOG")"
out="$(T outcome d-aaaa111111 good --note 'worked fine')"; eq "$?" "0" "outcome rc"
eq "$(wl "$LOG")" "$((before_n+1))" "outcome adds exactly one line"
python3 -I -c '
import sys
a=open(sys.argv[1],"rb").read(); b=open(sys.argv[2],"rb").read()
sys.exit(0 if b.startswith(a) else 1)' "$DC/log.before" "$LOG" && ok || { echo "FAIL: log prefix changed (not append only)"; exit 1; }
last="$(tail -n 1 "$LOG")"
eq "$(printf '%s' "$last" | pj 'd["id"]')" "d-aaaa111111" "outcome line id"
eq "$(printf '%s' "$last" | pj 'd["outcome"]')" "good" "outcome line value"
eq "$(printf '%s' "$last" | pj 'd["by"]')" "agent" "no TTY -> by agent"
eq "$(printf '%s' "$last" | pj 'd["note"]')" "worked fine" "outcome note"
eq "$(printf '%s' "$last" | pj 'sorted(set(d)&{"mode","verdict","sha","question","chosen"})')" "[]" "outcome line cannot pose as a verify record"
# tf-lease reading rule: a log line for the id with non-null outcome = answered
python3 -I -c '
import json,sys
ok=False
for l in open(sys.argv[1]):
    try: r=json.loads(l)
    except ValueError: continue
    if isinstance(r,dict) and r.get("id")==sys.argv[2] and r.get("outcome") is not None: ok=True
sys.exit(0 if ok else 1)' "$LOG" d-aaaa111111 && ok || { echo "FAIL: tf-lease would not see the outcome"; exit 1; }
# tf-land reading rule: the verify record still matches the exact sha, outcome lines never do
python3 -I -c '
import json,sys,time
n=0
for l in open(sys.argv[1]):
    try: r=json.loads(l)
    except ValueError: continue
    if r.get("mode")=="verify" and r.get("verdict")=="accepted" and r.get("sha")==sys.argv[2] and 1800000000-float(r.get("ts",0))<86400: n+=1
sys.exit(0 if n==1 else 1)' "$LOG" 0123456789abcdef0123456789abcdef01234567 && ok || { echo "FAIL: verify record no longer found once"; exit 1; }
# tf-undo reading rule: lines carry an id, so decision ids stay refusable
out="$(T list)"; has "$(printf '%s\n' "$out" | grep '^d-aaaa111111')" "good" "list folds latest outcome"
T outcome d-aaaa111111 reversed >/dev/null; eq "$?" "0" "second outcome allowed (latest wins)"
has "$(T list | grep '^d-aaaa111111')" "reversed" "latest outcome wins"
n1="$(wl "$LOG")"
T outcome d-nothere good >/dev/null 2>&1; eq "$?" "3" "outcome unknown id rc"
T outcome d-aaaa111111 meh >/dev/null 2>&1; eq "$?" "6" "outcome bad word rc"
T outcome d-aaaa111111 >/dev/null 2>&1; eq "$?" "6" "outcome missing word rc"
T outcome '../x' good >/dev/null 2>&1; eq "$?" "6" "outcome bad id rc"
eq "$(wl "$LOG")" "$n1" "failed outcomes append nothing"
T outcome d-bbbb222222 good --note 'token=abcdef123456 leaked' >/dev/null
case "$(tail -n 1 "$LOG")" in *abcdef123456*) echo "FAIL: secret in note"; exit 1;; *) ok;; esac
# owner label needs a TTY (seam: TF_DECISIONS_OWNER=1 with TF_TEST=1); CLAUDECODE always means agent
TF_DECISIONS_OWNER=1 T outcome d-bbbb222222 bad >/dev/null; eq "$(tail -n 1 "$LOG" | pj 'd["by"]')" "owner" "owner seam -> by owner"
CLAUDECODE=1 TF_DECISIONS_OWNER=1 T outcome d-bbbb222222 good >/dev/null; eq "$(tail -n 1 "$LOG" | pj 'd["by"]')" "agent" "CLAUDECODE -> by agent"
# event written
ev="$(cat "$TF_STATE"/events/*.jsonl 2>/dev/null)"; has "$ev" "tf.decision" "outcome writes an event"
# TF_DECISIONS_LOG seam (shared with tf-lease and tf-undo)
cp "$FIX" "$DC/other.jsonl"
(cd "$DC" && TF_DECISIONS_LOG="$DC/other.jsonl" python3 -I "$DB" outcome d-cccc333333 bad >/dev/null 2>&1); n_off="$?"
[ "$n_off" != "0" ] && ok || { echo "FAIL: log seam honoured without the test marker"; exit 1; }
if [ -f "$D/plugins/tierflow/bin/tf_gate.py" ]; then
  : > "$TF_STATE/.tf-test-marker"
  out="$(cd "$DC" && TF_DECISIONS_LOG="$DC/other.jsonl" python3 -I "$DB" outcome d-cccc333333 bad)"; eq "$?" "0" "log seam outcome rc"
  has "$(tail -n 1 "$DC/other.jsonl")" "d-cccc333333" "log seam appended to seam file"
fi

# --- needs / batch / decided_today (library)
cp "$FIX" "$LOG"
mkdir -p "$TF_STATE/switches/pending" "$TF_STATE/switches/permits" "$TF_STATE/stop"
printf '{"id":"aaaaaaaaaaaa","switch":"merge-main","repo":"%s","remote_url":"u","ref":"refs/heads/main","sha":"s1","why":"push to main","ts":1799999000,"status":"pending","recommend":"approve only if the verify record for this sha is accepted"}\n' "$R" > "$TF_STATE/switches/pending/aaaaaaaaaaaa.json"
printf '{"id":"bbbbbbbbbbbb","switch":"deploy","repo":"%s","remote_url":"u","ref":"r","sha":"s2","why":"deploy","ts":1799999000,"status":"pending","recommend":"x"}\n' "$R" > "$TF_STATE/switches/pending/bbbbbbbbbbbb.json"
printf '{"switch":"deploy","repo":"%s","used":false,"expires":1800009000}\n' "$R" > "$TF_STATE/switches/permits/bbbbbbbbbbbb.json"
printf '{"ts":1799999000,"reason":"loop. Help rounds 3 and 4 come in 1.12.","by":"ladder"}\n' > "$TF_STATE/stop/sess1"
printf '{"ts":1799999000,"reason":"manual stop","by":"owner"}\n' > "$TF_STATE/stop/sess2"
cat > "$DC/lib.py" <<'EOF2'
import importlib.machinery, importlib.util, json, os, sys
ld = importlib.machinery.SourceFileLoader("tfd", sys.argv[1])
sp = importlib.util.spec_from_loader("tfd", ld)
m = importlib.util.module_from_spec(sp)
ld.exec_module(m)
v = importlib.machinery.SourceFileLoader("tfv", os.path.join(os.path.dirname(sys.argv[1]), "tf-voice"))
vs = importlib.util.spec_from_loader("tfv", v)
vm = importlib.util.module_from_spec(vs)
v.exec_module(vm)
now = 1800000000.0
repos = [sys.argv[2]]
what = sys.argv[3]
if what == "needs":
    ns = m.needs(now, repos=repos)
    for x in ns:
        assert set(x) >= {"text", "recommend", "next_if"}, x
        assert isinstance(x["next_if"], dict) and x["next_if"], x
        probs = vm.check(x["text"] + " " + x["recommend"])
        assert probs == [], (probs, x)
    print(json.dumps(ns))
elif what == "today":
    print(json.dumps(m.decided_today(now, repos=repos)))
elif what == "batch":
    r = m.batch(float(sys.argv[4]), repos=repos)
    print(json.dumps(r))
EOF2
LIB(){ python3 -I "$DC/lib.py" "$DB" "$R" "$@"; }
out="$(LIB needs)"; eq "$?" "0" "needs rc (shape + voice rules hold)"
eq "$(printf '%s' "$out" | pj 'len(d)')" "4" "needs: 1 switch + 1 ladder stop + 2 low-confidence calls"
txt="$(printf '%s' "$out" | pj '" | ".join(x["text"] for x in d)')"
has "$txt" "merge" "needs names the merge switch"
has "$txt" "stuck" "needs names the ladder stop"
has "$txt" "sqlite" "needs names low-confidence decision a"
has "$txt" "two modules" "needs names low-confidence decision d"
case "$txt" in *deploy*) echo "FAIL: permitted switch item still listed"; exit 1;; *) ok;; esac
case "$txt" in *"Already judged"*|*"Old question"*) echo "FAIL: judged or old decision listed"; exit 1;; *) ok;; esac
case "$txt" in *"manual stop"*) echo "FAIL: non-ladder stop listed"; exit 1;; *) ok;; esac
eq "$(printf '%s' "$out" | pj '[k for k in d[0]["next_if"]][0] != ""')" "True" "next_if has keys"
out="$(LIB today)"
eq "$(printf '%s' "$out" | pj 'len(d)')" "4" "decided_today: 4 of today (old one out, outcome line not counted)"
eq "$(printf '%s' "$out" | pj 'sorted(set(d[0]))')" "['confidence', 'id', 'label']" "decided_today keys"
has "$out" "files" "decided_today label uses chosen"
# a high-confidence-only repo has no needs
mkdir -p "$DC/calm/.tierflow/decisions"; sed -n 2p "$FIX" > "$DC/calm/.tierflow/decisions/log.jsonl"
rm -rf "$TF_STATE/switches/pending"/* "$TF_STATE/stop"/*
out="$(python3 -I "$DC/lib.py" "$DB" "$DC/calm" needs)"; eq "$out" "[]" "calm repo: no needs"
# missing log: no needs, no crash
out="$(python3 -I "$DC/lib.py" "$DB" "$DC/nowhere" needs)"; eq "$out" "[]" "missing repo: no needs"

# --- batch: stub tf-coord, one batch per 30 min
cat > "$DC/coord-stub" <<'EOF2'
#!/bin/sh
echo "$@" >> "$DC_COORD_LOG"
case "$1" in
  lead) echo "L1" ;;
  flush) if [ -n "$DC_FLUSH_WAIT" ]; then echo "WAIT 20m (2 queued)"; exit 3; fi; echo "LEADS 2 | reply one line each"; exit 0 ;;
esac
EOF2
chmod +x "$DC/coord-stub"; export TF_COORD_BIN="$DC/coord-stub" DC_COORD_LOG="$DC/coord.log"
printf '{"id":"cccccccccccc","switch":"merge-main","repo":"%s","remote_url":"u","ref":"refs/heads/main","sha":"s3","why":"push","ts":1799999000,"status":"pending","recommend":"x"}\n' "$R" > "$TF_STATE/switches/pending/cccccccccccc.json"
: > "$DC/coord.log"
out="$(LIB batch 1800000000)"; eq "$?" "0" "batch rc"
has "$out" "LEADS" "batch returns the flushed text"
eq "$(grep -c '^lead' "$DC/coord.log")" "3" "batch queued one lead per need (1 switch + 2 low-confidence)"
eq "$(grep -c '^flush' "$DC/coord.log")" "1" "batch flushed once"
has "$(grep '^lead' "$DC/coord.log" | head -1)" "--opt" "lead has options"
out="$(LIB batch 1800000600)"; eq "$out" "null" "second batch inside 30 min: nothing"
eq "$(wl "$DC/coord.log")" "4" "no coord calls inside the 30 min window"
out="$(LIB batch 1800001900)"; has "$out" "LEADS" "batch again after 30 min"
eq "$(grep -c '^flush' "$DC/coord.log")" "2" "second window flushed"
# coord says WAIT -> nothing returned, window not consumed for a flush that did not send
: > "$DC/coord.log"; rm -rf "$TF_STATE/decisions"
out="$(DC_FLUSH_WAIT=1 LIB batch 1800000000)"; eq "$out" "null" "coord WAIT -> null"
out="$(LIB batch 1800000100)"; has "$out" "LEADS" "window not used up by a WAIT"
# nothing to ask -> no coord call at all
: > "$DC/coord.log"; rm -rf "$TF_STATE/decisions" "$TF_STATE/switches/pending"/*
out="$(python3 -I "$DC/lib.py" "$DB" "$DC/calm" batch 1800000000)"; eq "$out" "null" "no needs -> null"
eq "$(wl "$DC/coord.log")" "0" "no needs -> no coord calls"
# coord missing -> null, no crash
out="$(TF_COORD_BIN="$DC/nope" LIB batch 1800000000)"; eq "$?" "0" "coord missing rc"; eq "$out" "null" "coord missing -> null"

# --- cli views
out="$(T today --json)"; eq "$?" "0" "today cli rc"; eq "$(printf '%s' "$out" | pj 'len(d)')" "4" "today cli count"
out="$(cd "$R" && TF_DECISIONS_REPOS="$R" python3 -I "$DB" needs --json)"; eq "$?" "0" "needs cli rc"
printf '%s' "$out" | pj 'type(d).__name__' | grep -q list && ok || { echo "FAIL: needs --json not a list"; exit 1; }
out="$(T bogus 2>&1)"; eq "$?" "6" "unknown subcommand rc"
out="$(T 2>&1)"; eq "$?" "6" "no subcommand rc"

# restore
[ -n "$DC_OLD_STATE" ] && export TF_STATE="$DC_OLD_STATE" || unset TF_STATE
[ -n "$DC_OLD_HOME" ] && export HOME="$DC_OLD_HOME"
[ -n "$DC_OLD_NOW" ] && export TF_NOW="$DC_OLD_NOW" || unset TF_NOW
[ -n "$DC_OLD_TZ" ] && export TZ="$DC_OLD_TZ" || unset TZ
[ -n "$DC_OLD_TEST" ] && export TF_TEST="$DC_OLD_TEST" || unset TF_TEST
[ -n "$DC_OLD_COORD" ] && export TF_COORD_BIN="$DC_OLD_COORD" || unset TF_COORD_BIN
[ -n "$DC_OLD_VC" ] && export TF_VOICE_CLAUDE="$DC_OLD_VC" || unset TF_VOICE_CLAUDE
[ -n "$DC_OLD_REPOS" ] && export TF_DECISIONS_REPOS="$DC_OLD_REPOS"
[ -n "$DC_OLD_CC" ] && export CLAUDECODE="$DC_OLD_CC"
unset DC_COORD_LOG
rm -rf "$DC"
[ -n "${DC_STANDALONE-}" ] && echo "v111-decisions: $n checks passed"
true
