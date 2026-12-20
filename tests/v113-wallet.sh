#!/usr/bin/env bash
# TierFlow 1.13 context wallet checks (bin/tf-wallet). Runs standalone or sourced by tests/v113.sh.
# Temp state, no network, no claude CLI. Pass with an empty HOME and CI=1.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  WLC_STANDALONE=1
fi
WLC="$(mktemp -d)"
WLC_OLD_STATE="${TF_STATE-}"; WLC_OLD_HOME="${HOME-}"; WLC_OLD_TEST="${TF_TEST-}"
export TF_TEST=1 TF_STATE="$WLC/state" HOME="$WLC/home" PYTHONDONTWRITEBYTECODE=1
mkdir -p "$TF_STATE" "$HOME"; : > "$TF_STATE/.tf-test-marker"
[ -f "$D/plugins/tierflow/bin/tf-wallet" ] && ok || { echo "FAIL: tf-wallet missing"; exit 1; }

cat > "$WLC/t.py" <<'PYEOF'
import importlib.machinery
import importlib.util
import json
import os
import re
import subprocess
import sys
import time

D, W = sys.argv[1], sys.argv[2]
CLI = os.path.join(D, "plugins/tierflow/bin/tf-wallet")
STATE = os.environ["TF_STATE"]
R = os.path.join(W, "repo")
n = 0


def check(cond, msg):
    global n
    if not cond:
        print("FAIL: " + msg)
        sys.exit(1)
    n += 1


def wal(args, env=None):
    e = dict(os.environ)
    e.update(env or {})
    p = subprocess.run([sys.executable, CLI] + args, stdin=subprocess.DEVNULL, capture_output=True, env=e, timeout=60)
    return p.returncode, p.stdout.decode(), p.stderr.decode()


def git(*a):
    p = subprocess.run(["git", "-c", "user.name=t", "-c", "user.email=t@example.test", "-c", "commit.gpgsign=false"] + list(a),
                       cwd=R, capture_output=True, text=True, timeout=30)
    if p.returncode != 0:
        print("git %s: %s" % (a, p.stderr))
        sys.exit(1)
    return p.stdout.strip()


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def tokens(text):
    return -(-len(text) // 4)


def mission(steps, goal="Ship the ledger export"):
    write(os.path.join(STATE, "missions", "proj", "wf1.json"), json.dumps(
        {"id": "wf1", "goal": goal, "path": "A", "status": "IN_PROGRESS", "steps": steps, "backlog": [], "log": []}))


def pointers(text):
    out = []
    in_p = False
    for ln in text.splitlines():
        if ln.startswith("## "):
            in_p = ln.strip() == "## Pointers"
            continue
        if in_p and ln.startswith("- "):
            out.append(ln[2:].strip())
    return out


def pointers_exist(text):
    ps = pointers(text)
    for p in ps:
        m = re.fullmatch(r"(.+):(\d+)", p)
        if not m:
            return False
        f = os.path.join(R, m.group(1))
        if not os.path.isfile(f) or not 1 <= int(m.group(2)) <= max(1, len(open(f, errors="replace").read().splitlines())):
            return False
    return bool(ps)


# --- fixtures: a repo on main with two files, a mission, one decision, one open lead
os.makedirs(R)
git("init", "-q", "-b", "main")
write(os.path.join(R, "src/export.py"), "".join("line %d\n" % i for i in range(1, 41)))
write(os.path.join(R, "src/util.py"), "a = 1\nb = 2\n")
git("add", "src/export.py", "src/util.py")
git("commit", "-q", "-m", "first")
write(os.path.join(R, "src/export.py"), "".join("line %d\n" % i for i in range(1, 41)) + "extra tail\n")
git("add", "src/export.py")
git("commit", "-q", "-m", "second")
SHA1 = git("rev-parse", "main")
mission({"S1": {"state": "pass", "agent": "tierflow:builder", "note": "done fine", "files": "src/util.py"},
         "S2": {"state": "doing", "agent": "tierflow:builder", "note": "token=sk-abcdefabcdef123456 leaked?", "files": "src/export.py,src/gone.py,src/"},
         "S3": {"state": "todo", "agent": "-", "note": ""}})
DLOG = os.path.join(W, "dlog.jsonl")
write(DLOG, json.dumps({"id": "d-1", "ts": 1799996400.0, "mode": "decide", "question": "Use sqlite or plain files for the cache?",
                         "chosen": "files", "confidence": 0.55, "verdict": "accepted", "outcome": None}) + "\nnot json {\n")
COORD = os.path.join(W, "coord")
write(os.path.join(COORD, "leads.json"), json.dumps({"next": 3, "last_flush": 0, "leads": {
    "L1": {"id": "L1", "kind": "scope", "ctx": ["Should the export include deleted rows?"], "opts": ["yes", "no"], "state": "open", "sent": 0, "at": 1, "key": "k"},
    "L2": {"id": "L2", "kind": "scope", "ctx": ["ANSWERED-QUESTION-TEXT"], "opts": ["yes"], "state": "answered", "sent": 1, "at": 1, "key": "k2"}}}))
ENV = {"TF_DECISIONS_LOG": DLOG, "TF_COORD_DIR": COORD}
WF = os.path.join(R, ".tierflow/wallet/wf1.md")

# --- build
rc, out, err = wal(["build", "wf1", "--repo", R], ENV)
check(rc == 0 and os.path.isfile(WF), "build: rc 0 and the wallet file exists (rc %s %s)" % (rc, err))
text = open(WF).read()
check(tokens(text) <= 1500, "wallet within 1,500 tokens (%d)" % tokens(text))
check("Ship the ledger export" in text, "goal present")
check(re.search(r"S1\W+pass", text) and re.search(r"S2\W+doing", text) and re.search(r"S3\W+todo", text), "step states present")
check("Use sqlite or plain files" in text, "last decision present, one line")
check("Should the export include deleted rows?" in text and "ANSWERED-QUESTION-TEXT" not in text, "open question present, answered one not")
check("sk-abcdefabcdef123456" not in text and "***" in text, "secret in a step note is masked")
check(SHA1 in text.splitlines()[0], "header names the default-branch sha")
check(pointers_exist(text), "every pointer is path:line and exists (%r)" % pointers(text))
ps = pointers(text)
check("src/gone.py" not in " ".join(ps) and not any(p.startswith("src/:") for p in ps), "pointers to missing files or folders dropped")
check(any(p.startswith("src/export.py:") for p in ps) and any(p.startswith("src/util.py:") for p in ps), "step files and recent hunks give pointers")
leftover = [f for f in os.listdir(os.path.dirname(WF)) if f != "wf1.md"]
check(leftover == [], "no temp files left beside the wallet")
rc, out, err = wal(["show", "wf1", "--repo", R], ENV)
check(rc == 0 and out == text, "show prints the wallet file")
rc, out, err = wal(["show", "nope", "--repo", R], ENV)
check(rc == 2, "show of a missing wallet: rc 2")

# --- bad names and bad input
for bad in ("../x", "a/b", "", ".hidden", "x" * 80, "a b"):
    rc, out, err = wal(["build", bad, "--repo", R], ENV)
    check(rc == 6, "workflow name %r refused: rc 6" % bad)
check(not os.path.exists(os.path.join(R, ".tierflow/x.md")) and not os.path.exists(os.path.join(W, "x.md")), "no file written outside the wallet dir")
rc, out, err = wal(["build", "nosuch", "--repo", R], ENV)
check(rc == 6 and not os.path.exists(os.path.join(R, ".tierflow/wallet/nosuch.md")), "unknown workflow: rc 6, no file")
rc, out, err = wal(["build", "wf1", "--repo", os.path.join(W, "not-a-repo")], ENV)
check(rc == 6, "folder that is not a repo: rc 6")

# --- size cap: a huge mission still fits and keeps real pointers
steps = {"S%d" % i: {"state": "doing", "agent": "tierflow:builder", "note": ("long note %d " % i) * 30, "files": "src/export.py,src/util.py"} for i in range(1, 400)}
mission(steps, goal="G" * 5000)
rows = "".join(json.dumps({"id": "d-%d" % i, "ts": 1799996400.0 + i, "mode": "decide", "question": "Question number %d " % i + "q" * 400,
                           "chosen": "x", "confidence": 0.5, "verdict": "accepted", "outcome": None}) + "\n" for i in range(60))
write(DLOG, rows)
rc, out, err = wal(["build", "wf1", "--repo", R], ENV)
big = open(WF).read()
check(rc == 0 and tokens(big) <= 1500, "huge mission: wallet still <= 1,500 tokens (%d)" % tokens(big))
check(pointers_exist(big), "huge mission: pointers still exist")
check(all(len(l) < 400 for l in big.splitlines()), "no runaway line")

# --- tick rebuilds only when the default-branch sha moves
mission({"S1": {"state": "pass", "agent": "x", "note": "ok", "files": "src/util.py"}})
write(DLOG, "")
rc, out, err = wal(["build", "wf1", "--repo", R], ENV)
before = open(WF).read()
rc, out, err = wal(["tick", "--repo", R, "--json"], ENV)
check(rc == 0 and json.loads(out) == [] and open(WF).read() == before, "tick with no change rebuilds nothing")
write(os.path.join(R, "src/util.py"), "a = 1\nb = 2\nc = 3\n")
git("add", "src/util.py")
git("commit", "-q", "-m", "third")
SHA2 = git("rev-parse", "main")
git("checkout", "-q", "-b", "feature")
write(os.path.join(R, "src/util.py"), "a = 1\nb = 2\nc = 3\nd = 4\n")
git("add", "src/util.py")
git("commit", "-q", "-m", "feature work")
rc, out, err = wal(["tick", "--repo", R, "--json"], ENV)
after = open(WF).read()
check(rc == 0 and json.loads(out) == ["wf1"], "tick after the default branch moved rebuilds wf1 (%s)" % out)
check(SHA2 in after.splitlines()[0] and SHA1 not in after.splitlines()[0], "rebuilt wallet header carries the new default-branch sha")
rc, out, err = wal(["tick", "--repo", R, "--json"], ENV)
check(json.loads(out) == [], "second tick: nothing to do")
write(os.path.join(R, ".tierflow/wallet/bad name.md"), "junk")
write(os.path.join(R, ".tierflow/wallet/orphan.md"), "<!-- tf-wallet v1 workflow=orphan sha=0000 built=1 -->\n")
rc, out, err = wal(["tick", "--repo", R, "--json"], ENV)
check(rc == 0 and "bad name" not in out and open(os.path.join(R, ".tierflow/wallet/bad name.md")).read() == "junk", "tick skips bad names and files it cannot rebuild, rc 0")

# --- library: tick(now) is importable
ld = importlib.machinery.SourceFileLoader("tfw_t", CLI)
sp = importlib.util.spec_from_loader(ld.name, ld)
mod = importlib.util.module_from_spec(sp)
ld.exec_module(mod)
check(callable(getattr(mod, "tick", None)) and callable(getattr(mod, "build", None)), "library exposes tick and build")
git("checkout", "-q", "main")
git("commit", "-q", "--allow-empty", "-m", "fourth")
os.environ.update(ENV)
done = mod.tick(time.time(), [R])
check(done == ["wf1"] or "wf1" in done, "tick(now, repos) rebuilds after a new commit on main")

# --- no server-socket code
bad = ["bi" + "nd(", "lis" + "ten(", "socket" + "server", "http." + "server"]
for f in (CLI, os.path.join(D, "tests/v113-wallet.sh")):
    txt = open(f).read()
    check(not any(b in txt for b in bad), "no server-socket code in " + os.path.basename(f))

print("CHECKS %d" % n)
PYEOF

rc=0; out="$(python3 "$WLC/t.py" "$D" "$WLC" 2>&1)" || rc=$?
case "$out" in *"CHECKS "*) cnt="${out##*CHECKS }"; cnt="${cnt%%[!0-9]*}";; *) cnt=0;; esac
if [ "$rc" != 0 ]; then echo "$out"; fi
eq "$rc" "0" "wallet driver"
i=0; while [ "$i" -lt "${cnt:-0}" ]; do ok; i=$((i+1)); done

export TF_STATE="$WLC_OLD_STATE" HOME="$WLC_OLD_HOME" TF_TEST="$WLC_OLD_TEST"
rm -rf "$WLC"
[ -n "${WLC_STANDALONE-}" ] && echo "v113-wallet: $n checks passed"
true
