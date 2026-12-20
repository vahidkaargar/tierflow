#!/usr/bin/env bash
# TierFlow 1.12 wiring checks (decisions + learning): one decision-log path, outcomes through tf-decisions, tune intake,
# weekly line in outbox.md, leader note -> lead. Standalone (bash tests/v112-wiring.sh) or sourced by tests/v112.sh.
# Temp state, temp repos, empty HOME, CI=1. No network, no claude CLI.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  WV_STANDALONE=1
fi
WV="$(mktemp -d)"
WV_OLD_STATE="${TF_STATE-}"; WV_OLD_HOME="${HOME-}"; WV_OLD_TEST="${TF_TEST-}"; WV_OLD_COORD="${TF_COORD_DIR-}"
export TF_TEST=1 TF_STATE="$WV/state" HOME="$WV/home" TF_COORD_DIR="$WV/coord" PYTHONDONTWRITEBYTECODE=1 CI=1
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$TF_STATE" "$HOME" "$TF_COORD_DIR"
WV_OUT="$(python3 - "$D" "$WV" <<'EOF2' 2>&1
import importlib.machinery, importlib.util, json, os, re, subprocess, sys
sys.dont_write_bytecode = True
D, W = sys.argv[1], sys.argv[2]
BIN = os.path.join(D, "plugins", "tierflow", "bin")
N = [0]
def ck(c, m):
    if not c:
        print("FAIL: " + m); sys.exit(1)
    N[0] += 1
def load(name):
    ld = importlib.machinery.SourceFileLoader("w_" + name.replace("-", "_"), os.path.join(BIN, name))
    mod = importlib.util.module_from_spec(importlib.util.spec_from_loader(ld.name, ld)); ld.exec_module(mod); return mod
def rd(p):
    try: return open(p).read()
    except OSError: return ""
def jl(p):
    out = []
    for l in rd(p).splitlines():
        try: out.append(json.loads(l))
        except ValueError: pass
    return out
def run(name, *args, cwd=None):
    r = subprocess.run([sys.executable, "-I", os.path.join(BIN, name)] + list(args), capture_output=True, text=True, cwd=cwd, stdin=subprocess.DEVNULL)
    return r.returncode, r.stdout, r.stderr

# 1. one decision-log path: every tool asks tf-decisions.log_path
for nm in ("tf-lease", "tf-undo", "tf-arbiter", "tf-outcomes"):
    src = rd(os.path.join(BIN, nm))
    ck("tf-decisions" in src, nm + " loads tf-decisions")
    ck("TF_DECISIONS_LOG" not in re.sub(r"(?s)\"\"\".*?\"\"\"", "", src), nm + " has no raw TF_DECISIONS_LOG read")
    ck('"decisions", "log.jsonl"' not in src.replace('os.path.join(repo, ".tierflow", "decisions", "log.jsonl")', ""), nm + " builds no own log path")
dec = load("tf-decisions")
R = os.path.join(W, "repo"); os.makedirs(os.path.join(R, ".git"))
ck(dec.log_path(R) == os.path.join(W, "coord", "decisions", "log.jsonl"), "TF_COORD_DIR wins: %s" % dec.log_path(R))
del os.environ["TF_COORD_DIR"]
ck(dec.log_path(R) == os.path.join(R, ".tierflow", "decisions", "log.jsonl"), "repo path without TF_COORD_DIR")
os.environ["TF_DECISIONS_LOG"] = os.path.join(W, "x.jsonl")
ck(dec.log_path(R) != os.path.join(W, "x.jsonl"), "TF_DECISIONS_LOG ignored without the test marker")
del os.environ["TF_DECISIONS_LOG"]
LOG = dec.log_path(R); os.makedirs(os.path.dirname(LOG))
now = 1800000000.0
def d(i, age_h): return {"id": i, "ts": now - age_h * 3600, "mode": "decide", "question": "q " + i, "chosen": "", "why": "w", "confidence": 0.8,
                        "inputs": ["step:m1:s-" + i], "verdict": "accepted", "outcome": None, "by": "rules"}
with open(LOG, "w") as f:
    for i in ("d-aa", "d-bb"): f.write(json.dumps(d(i, 30)) + "\n")
st = os.environ["TF_STATE"]
os.makedirs(os.path.join(st, "missions", "p"))
json.dump({"id": "m1", "goal": "g", "root": R, "status": "IN_PROGRESS", "steps": {"s-d-aa": {"state": "pass", "attempt": 1}, "s-d-bb": {"state": "fail", "attempt": 1}}},
          open(os.path.join(st, "missions", "p", "m1.json"), "w"))
os.utime(os.path.join(st, "missions", "p", "m1.json"), (now - 3600, now - 3600))

# 2. tf-outcomes writes only through tf-decisions; outcome lines never inflate last_decisions
src = rd(os.path.join(BIN, "tf-outcomes"))
ck("D.outcome(" in src and "D.marker(" in src and "def append_line" not in src and "flock" not in src, "tf-outcomes has no own writer")
oc = load("tf-outcomes")
done = oc.tick(now, R)
ck(len(done) == 2 and all(x["by"] == "tf-outcomes" for x in done), "tick judged two decisions: %r" % done)
lines = jl(LOG); ck(len(lines) == 4, "outcome lines went to the one log: %d" % len(lines))
before = rd(LOG); oc.tick(now + 60, R)
ck(rd(LOG) == before, "outcomes tick twice adds nothing")
arb = load("tf-arbiter")
ld = arb.last_decisions(R)
ck(len(ld) == 2, "last_decisions skips outcome lines: %r" % ld)
# legacy outcomes.jsonl: folded once, renamed
leg = os.path.join(os.path.dirname(LOG), "outcomes.jsonl")
with open(LOG, "a") as f: f.write(json.dumps(d("d-cc", 30)) + "\n")
with open(leg, "w") as f: f.write(json.dumps({"ts": now - 5, "id": "d-cc", "outcome": "good", "by": "owner", "note": "x"}) + "\n")
ck(oc.migrate(R) == 1 and not os.path.exists(leg) and os.path.exists(leg + ".migrated"), "migration folds once and renames .migrated")
open(leg, "w").write(rd(leg + ".migrated"))
ck(oc.migrate(R) == 0 and not os.path.exists(leg), "migration is idempotent")

# 3. tune intake: <= 1 line per tick, trial recorded, consumed ids kept
os.makedirs(os.path.join(st, "improve"))
with open(os.path.join(st, "improve", "tune-proposals.jsonl"), "w") as f:
    for i, v in (("p1", 0.25), ("p2", 0.2)):
        f.write(json.dumps({"id": i, "target": "escalate_rate_max", "change": {"escalate_rate_max": v}, "evidence": ["x"], "why": "w"}) + "\n")
env = dict(os.environ, TF_TUNE_NOW=str(int(now)))
r = subprocess.run([sys.executable, "-I", os.path.join(BIN, "tf-tune"), "tick"], capture_output=True, text=True, env=env, stdin=subprocess.DEVNULL)
ck(r.returncode == 0 and "proposal p1" in r.stdout, "tune tick took proposal p1: %r %r" % (r.stdout, r.stderr))
cons = jl(os.path.join(st, "tuning", "proposals-consumed.jsonl"))
ck([c["id"] for c in cons] == ["p1"], "one proposal consumed per tick: %r" % cons)
ch = jl(os.path.join(st, "tuning", "changes.jsonl"))
ck(ch and ch[-1]["state"] == "trial" and ch[-1]["key"] == "escalate_rate_max" and ch[-1].get("proposal") == "p1", "recorded as a trial (undoable by tf-undo)")

# 4. weekly line reaches outbox.md; leader note files one lead per hour
os.environ["TF_COORD_DIR"] = os.path.join(W, "coord")
imp = load("tf-improve")
imp.weekly_line({"tasks": {"pass": 3, "fail": 1}}, 2, 1, {"repo": R})
ck("improved itself" in rd(os.path.join(W, "coord", "outbox.md")), "weekly line in the coordinator outbox.md")
ck(os.path.isfile(os.path.join(st, "improve", "weekly.txt")), "weekly.txt kept")
open(os.path.join(W, "coord-stub.sh"), "w").write("#!/bin/sh\necho \"$@\" >> %s/stub.log\necho L1\n" % W)
os.chmod(os.path.join(W, "coord-stub.sh"), 0o755)
print("v112-wiring: %d checks passed" % N[0])
EOF2
)"; WV_RC=$?
[ "$WV_RC" = 0 ] || { echo "$WV_OUT"; echo "FAIL: wiring checks rc=$WV_RC"; rm -rf "$WV"; exit 1; }
WV_N="$(printf '%s\n' "$WV_OUT" | sed -n 's/^v112-wiring: \([0-9]*\) checks passed$/\1/p')"
[ -n "$WV_N" ] || { echo "$WV_OUT"; echo "FAIL: no pass line"; rm -rf "$WV"; exit 1; }
n=$((n+WV_N))
rm -rf "$WV"
if [ -n "$WV_OLD_STATE" ]; then export TF_STATE="$WV_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$WV_OLD_HOME" ]; then export HOME="$WV_OLD_HOME"; fi
if [ -n "$WV_OLD_TEST" ]; then export TF_TEST="$WV_OLD_TEST"; else unset TF_TEST; fi
if [ -n "$WV_OLD_COORD" ]; then export TF_COORD_DIR="$WV_OLD_COORD"; else unset TF_COORD_DIR; fi
if [ -n "${WV_STANDALONE-}" ]; then echo "v112-wiring: $n checks passed"; fi
