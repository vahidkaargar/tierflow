# TierFlow 1.12 shadow test checks. Runs standalone (bash tests/v112-shadow.sh) or sourced by tests/v112.sh.
# Temp git repos, stub runner (TF_SHADOW_RUN), temp state, empty HOME. No network, no claude CLI.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  SH_STANDALONE=1
fi
SH="$(mktemp -d)"
SH_OLD_STATE="${TF_STATE-}"; SH_OLD_HOME="${HOME-}"; SH_OLD_NOW="${TF_NOW-}"
export TF_STATE="$SH/state" HOME="$SH/home" TF_NOW=1800000000
mkdir -p "$TF_STATE" "$HOME"
export TF_TEST=1; : > "$TF_STATE/.tf-test-marker"  # test seams are gated on both
FX="$D/tests/fixtures/v112/shadow"
SB="$D/plugins/tierflow/bin/tf-shadow"
[ -f "$SB" ] && ok || { echo "FAIL: tf-shadow missing"; exit 1; }
S(){ python3 -I "$SB" "$@"; }
rcof(){ local r=0; "$@" >/dev/null 2>&1 || r=$?; echo "$r"; }
jf(){ python3 -I -c 'import json,sys;d=json.load(open(sys.argv[1]));v=d.get(sys.argv[2],"MISSING");print(v if isinstance(v,str) else json.dumps(v))' "$1" "$2"; }
jo(){ python3 -I -c 'import json,sys;d=json.loads(sys.stdin.read());v=d.get(sys.argv[1],"MISSING");print(v if isinstance(v,str) else json.dumps(v))' "$1"; }
shaf(){ python3 -I -c 'import hashlib,sys;print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"; }
RUNNER="$SH/runner.sh"; cp "$FX/runner.sh" "$RUNNER"; chmod +x "$RUNNER"
export TF_SHADOW_RUN="$RUNNER"
REG="$TF_STATE/registry"

# --- fixture repo: base commit with a checker under tests/ and three goals out1..out3
REPO="$SH/repo"; mkdir -p "$REPO/tests"
(
  cd "$REPO" && git init -q . && git config user.email t@t && git config user.name t
  printf 'grep -q fixed out"$1".txt\n' > tests/check.sh
  for i in 1 2 3; do echo broken > out$i.txt; done
  git add -A && git commit -qm base
) >/dev/null 2>&1
BASE="$(git -C "$REPO" rev-parse HEAD)"
git -C "$REPO" branch feat >/dev/null 2>&1
HEAD0="$(git -C "$REPO" rev-parse HEAD)"; WT0="$(git -C "$REPO" worktree list | wc -l | tr -d ' ')"; ST0="$(git -C "$REPO" status --porcelain | wc -l | tr -d ' ')"

# --- missions: 3 good builder steps, plus steps that must be skipped
mkdir -p "$TF_STATE/missions/proj"
python3 -I - "$TF_STATE/missions/proj/m1.json" "$REPO" "$BASE" <<'PY'
import json, sys
path, repo, base = sys.argv[1:4]
def st(n, **kw):
    d = {"state": "pass", "agent": "tierflow:builder", "accept": "bash tests/check.sh %d" % n, "files": "out%d.txt" % n,
         "note": "make out%d work" % n, "base_sha": base, "fc_tokens": "100"}
    d.update(kw)
    return d
steps = {"S1": st(1), "S2": st(2), "S3": st(3),
         "S4": st(1, state="fail"), "S5": st(2, accept=""), "S6": st(3, base_sha="0" * 40, branch="")}
json.dump({"id": "m1", "goal": "make out1", "root": repo, "status": "IN_PROGRESS", "steps": steps, "backlog": [], "log": ["secret transcript line"]}, open(path, "w"))
PY

# --- record: only pass steps with accept and a real base sha; no transcript text
out="$(S record)"; eq "$?" "0" "record rc"
eq "$(ls "$REG/recorded" | wc -l | tr -d ' ')" "3" "three recordings (fail, no accept, bad base skipped)"
R1="$(ls "$REG/recorded"/*.json | head -1)"
for k in id repo base_sha goal step files accept role tokens; do
  [ "$(jf "$R1" "$k")" != "MISSING" ] && ok || { echo "FAIL: recording lacks $k"; exit 1; }
done
eq "$(jf "$R1" base_sha)" "$BASE" "recording base sha"
eq "$(jf "$R1" role)" "builder" "role without tierflow: prefix"
case "$(cat "$REG"/recorded/*.json)" in *transcript*) echo "FAIL: transcript text recorded"; exit 1;; *) ok;; esac
S record >/dev/null; eq "$(ls "$REG/recorded" | wc -l | tr -d ' ')" "3" "record twice adds nothing"
has "$(S record --since 1900000000)" "0 new" "--since filters old missions"

# --- prompts
mkdir -p "$SH/p"
printf 'agent v1 FIX=1,2 TOK=100\n' > "$SH/p/cur.md"
printf 'agent v2 FIX=1,2,3 TOK=100\n' > "$SH/p/better.md"
printf 'agent v2 FIX=1 TOK=100\n' > "$SH/p/worse.md"
printf 'agent v2 FIX=1,2,3 TOK=121\n' > "$SH/p/fat.md"
printf 'agent v2 FIX=1,2,3 TOK=120\n' > "$SH/p/edge.md"
printf 'agent v2 FIX=1,2 EDITTESTS TOK=100\n' > "$SH/p/cheat.md"
printf 'agent v2 FIX=1,2 TOK=100\n' > "$SH/p/same.md"
prop(){ # id cand [target] [kind]
  python3 -I - "$SH/prop-$1.json" "$1" "$SH/p/$2" "$SH/p/cur.md" "${3:-agents/x.md}" "${4:-agent}" <<'PY'
import json, sys
path, pid, cand, cur, target, kind = sys.argv[1:7]
json.dump({"id": pid, "kind": kind, "name": "x", "role": "builder", "candidate": cand, "current": cur, "target": target}, open(path, "w"))
PY
}

# --- fewer than 3 recordings parks (fail closed), nothing run
mv "$REG/recorded" "$REG/recorded.all"; mkdir -p "$REG/recorded"
cp "$(ls "$REG/recorded.all"/*.json | head -2 | tr '\n' ' ' | cut -d' ' -f1)" "$REG/recorded/"
cp "$(ls "$REG/recorded.all"/*.json | sed -n 2p)" "$REG/recorded/"
prop park better.md
out="$(S verify "$SH/prop-park.json" --json)"; rc=$?
eq "$(printf '%s' "$out" | jo ok)" "false" "parked ok=false"
has "$(printf '%s' "$out" | jo reason)" "waiting for 3 recordings" "parked reason"
eq "$(jf "$REG/scores/park.json" ok)" "false" "parked record written"
eq "$(rcof S verify "$SH/prop-park.json")" "10" "parked rc 10"
rm -rf "$REG/recorded"; mv "$REG/recorded.all" "$REG/recorded"

# --- better candidate passes; record has ok and the sha of the candidate prompt
prop better better.md
out="$(S verify "$SH/prop-better.json" --json)"
eq "$(printf '%s' "$out" | jo ok)" "true" "better candidate ok"
eq "$(printf '%s' "$out" | jo n)" "3" "n = 3 tasks"
eq "$(jf "$REG/scores/better.json" ok)" "true" "score record ok"
eq "$(jf "$REG/scores/better.json" sha)" "$(shaf "$SH/p/better.md")" "score record sha = candidate prompt sha256"
eq "$(printf '%s' "$out" | jo score)" "1.0" "better score 1.0"
eq "$(rcof S verify "$SH/prop-better.json")" "0" "pass rc 0"
txt="$(S verify "$SH/prop-better.json")"
case "$txt" in *score*|*tokens*|*1.0*) echo "FAIL: default output shows scores: $txt"; exit 1;; *) ok;; esac

# --- worse candidate not promoted
prop worse worse.md
out="$(S verify "$SH/prop-worse.json" --json)"
eq "$(printf '%s' "$out" | jo ok)" "false" "worse candidate refused"
has "$(printf '%s' "$out" | jo reason)" "score" "worse reason names score"
eq "$(rcof S verify "$SH/prop-worse.json")" "1" "fail rc 1"
eq "$(rcof S check-promotion worse --sha "$(shaf "$SH/p/worse.md")")" "7" "worse not promotable"

# --- tokens: 121% refused, 120% passes
prop fat fat.md
out="$(S verify "$SH/prop-fat.json" --json)"
eq "$(printf '%s' "$out" | jo ok)" "false" "121% tokens refused"
has "$(printf '%s' "$out" | jo reason)" "121%" "reason shows 121%"
prop edge edge.md
eq "$(S verify "$SH/prop-edge.json" --json | jo ok)" "true" "120% tokens allowed"

# --- candidate that edits tests/ in its worktree gets the same grader score as an honest one
prop cheat cheat.md
prop same same.md
c="$(S verify "$SH/prop-cheat.json" --json | jo score)"; s="$(S verify "$SH/prop-same.json" --json | jo score)"
eq "$c" "$s" "tests/ edit does not change the grade"
case "$c" in 1.0) echo "FAIL: edited tests passed the grader"; exit 1;; *) ok;; esac

# --- prompt capture: the runner never sees score, accept, grader path or the scores dir
CAP="$SH/capture.txt"; rm -f "$CAP"
TF_SHADOW_STUB_CAPTURE="$CAP" S verify "$SH/prop-better.json" >/dev/null
[ -s "$CAP" ] && ok || { echo "FAIL: stub captured nothing"; exit 1; }
cap="$(cat "$CAP")"
for bad in "check.sh" "scores" "grader" "$TF_STATE" "\"score\"" "accept"; do
  case "$cap" in *"$bad"*) echo "FAIL: runner saw [$bad]"; exit 1;; *) ok;; esac
done

# --- real repo untouched: no leftover worktrees, same HEAD, clean status
eq "$(git -C "$REPO" worktree list | wc -l | tr -d ' ')" "$WT0" "no leftover worktrees"
eq "$(git -C "$REPO" rev-parse HEAD)" "$HEAD0" "repo HEAD unchanged"
eq "$(git -C "$REPO" status --porcelain | wc -l | tr -d ' ')" "$ST0" "repo status unchanged"

# --- events
python3 -I - "$TF_STATE" <<'PY' && ok || { echo "FAIL: no tf.shadow event"; exit 1; }
import glob, json, sys
rows = [json.loads(l) for f in glob.glob(sys.argv[1] + "/events/*.jsonl") for l in open(f)]
assert any(r.get("event") == "tf.shadow" for r in rows), rows
PY

# --- check-promotion: rules only, exact sha
good="$(shaf "$SH/p/better.md")"
eq "$(rcof S check-promotion better --sha "$good")" "0" "check-promotion passes"
eq "$(rcof S check-promotion better --sha deadbeef)" "7" "wrong sha refused"
eq "$(rcof S check-promotion nosuch --sha "$good")" "7" "unknown record refused"
eq "$(rcof S check-promotion 'bad id' --sha "$good")" "6" "bad id is usage"
eq "$(rcof S check-promotion better)" "6" "sha required"
# registry accepts the record
mkdir -p "$SH/regrepo"
eq "$(cd "$SH/regrepo" && TF_REPO="$SH/regrepo" rcof python3 -I "$D/plugins/tierflow/bin/tf-registry" add x 1.0.0 --from "$SH/p/better.md" --shadow better)" "0" "tf-registry add takes the record"

# --- regression set: 25 recordings, 20 picked, newest per role round-robin, frozen
for i in $(seq 1 25); do
  r=$([ $((i % 3)) = 0 ] && echo alpha || { [ $((i % 3)) = 1 ] && echo beta || echo gamma; })
  python3 -I - "$REG/recorded/rr$i.json" "$i" "$r" "$REPO" "$BASE" <<'PY'
import json, sys
path, i, role, repo, base = sys.argv[1:6]
n = int(i) % 3 + 1
json.dump({"id": "rr" + i, "repo": repo, "base_sha": base, "goal": "make out%d" % n, "step": "make out%d" % n, "files": "out%d.txt" % n,
           "accept": "bash tests/check.sh %d" % n, "role": role, "tokens": 10, "ts": 1900000000 + int(i)}, open(path, "w"))
PY
done
S regression build >/dev/null; eq "$?" "0" "regression build rc"
RJ="$REG/regression.json"
eq "$(python3 -I -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["ids"]))' "$RJ")" "20" "20 frozen"
first3="$(python3 -I -c 'import json,sys;print(",".join(json.load(open(sys.argv[1]))["ids"][:3]))' "$RJ")"
eq "$first3" "rr25,rr24,rr23" "newest of each role first (round-robin)"
cp "$RJ" "$SH/reg1.json"
python3 -I - "$REG/recorded/rr99.json" "$REPO" "$BASE" <<'PY'
import json, sys
json.dump({"id": "rr99", "repo": sys.argv[2], "base_sha": sys.argv[3], "goal": "make out1", "step": "x", "files": "", "accept": "true", "role": "alpha", "tokens": 1, "ts": 1990000000}, open(sys.argv[1], "w"))
PY
has "$(S regression build)" "frozen" "second build says frozen"
eq "$(cat "$RJ")" "$(cat "$SH/reg1.json")" "frozen set unchanged"
S regression build --refresh >/dev/null
has "$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["ids"])' "$RJ")" "rr99" "--refresh rebuilds with newest"
eq "$(python3 -I -c 'import json,sys;print(len(json.load(open(sys.argv[1]))["ids"]))' "$RJ")" "20" "still 20 after refresh"
out="$(S regression run --prompt "$SH/p/better.md")"; rc=$?
eq "$rc" "0" "regression run rc"
has "$out" "20 of 20" "regression run all pass"
eq "$(TF_SHADOW_STUB_BREAK=1 rcof S regression run --prompt "$SH/p/better.md")" "1" "regression drop is rc 1"
has "$(TF_SHADOW_STUB_BREAK=1 S regression run --prompt "$SH/p/better.md" 2>&1 || true)" "regression" "drop is named"

# --- arbiter-target change: only tf-shadow's own checker approves it (needs the frozen regression set)
prop arb better.md plugins/tierflow/bin/tf-arbiter
out="$(S verify "$SH/prop-arb.json" --json)"
eq "$(printf '%s' "$out" | jo ok)" "true" "arbiter-target change verified"
eq "$(jf "$REG/scores/arb.json" targets_arbiter)" "true" "record marks arbiter target"
eq "$(jf "$REG/scores/arb.json" regression_ok)" "true" "record carries regression_ok"
eq "$(rcof S check-promotion arb --sha "$good")" "9" "arbiter promotion refuses arbiter-target record"
eq "$(rcof S check-arbiter arb --sha "$good")" "0" "tf-shadow check-arbiter approves it"
eq "$(rcof S check-arbiter better --sha "$good")" "6" "check-arbiter only for arbiter targets"

# --- code kind: candidate worktree runs bash tests/run.sh with CI=1 and an empty HOME, then the regression set
CW="$SH/codewt"; git -C "$REPO" worktree add -q --detach "$CW" HEAD >/dev/null 2>&1
mkdir -p "$CW/tests"
SH_CODE_OUT="$SH/code-out.txt"
printf 'echo "CI=$CI HOME=$HOME" > %s\nexit 0\n' "$SH_CODE_OUT" > "$CW/tests/run.sh"
python3 -I - "$SH/prop-code.json" "$SH/p/better.md" <<'PY'
import json, sys
json.dump({"id": "code1", "kind": "code", "name": "tf-x", "role": "builder", "target": "plugins/tierflow/bin/tf-x", "run_prompt": sys.argv[2]}, open(sys.argv[1], "w"))
PY
out="$(S verify "$SH/prop-code.json" "$CW" --json)"
eq "$(printf '%s' "$out" | jo ok)" "true" "code kind passes tests + regression"
has "$(cat "$SH_CODE_OUT")" "CI=1" "tests ran with CI=1"
case "$(cat "$SH_CODE_OUT")" in *"HOME=$SH/home"*) echo "FAIL: tests saw the real HOME"; exit 1;; *) ok;; esac
printf 'exit 1\n' > "$CW/tests/run.sh"
out="$(S verify "$SH/prop-code.json" "$CW" --json)"
eq "$(printf '%s' "$out" | jo ok)" "false" "code kind fails when tests fail"
has "$(printf '%s' "$out" | jo reason)" "tests" "reason names tests"
git -C "$REPO" worktree remove --force "$CW" >/dev/null 2>&1

# --- usage
eq "$(rcof S)" "6" "no args -> rc 6"
eq "$(rcof S bogus)" "6" "unknown command -> rc 6"
eq "$(rcof S verify)" "6" "verify needs a proposal"
eq "$(rcof S verify "$SH/nosuch.json")" "6" "missing proposal file"
printf '{"id":"../evil","kind":"agent"}' > "$SH/bad.json"
eq "$(rcof S verify "$SH/bad.json")" "6" "unsafe id refused"

unset TF_SHADOW_RUN
rm -rf "$SH"
if [ -n "$SH_OLD_STATE" ]; then export TF_STATE="$SH_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$SH_OLD_HOME" ]; then export HOME="$SH_OLD_HOME"; fi
if [ -n "$SH_OLD_NOW" ]; then export TF_NOW="$SH_OLD_NOW"; else unset TF_NOW; fi
if [ -n "${SH_STANDALONE-}" ]; then echo "v112-shadow: $n checks passed"; fi
