#!/usr/bin/env python3
"""Checks for bin/tf-improve. argv: repo dir, work dir. Env (TF_STATE, HOME, TF_TEST) is set by the caller."""
import hashlib
import importlib.machinery
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import time

sys.dont_write_bytecode = True
D, W = sys.argv[1], sys.argv[2]
BIN = os.path.join(D, "plugins", "tierflow", "bin")
REAL_GIT = shutil.which("git")
N = [0]


def ck(cond, msg):
    if not cond:
        print("FAIL: " + msg)
        sys.exit(1)
    N[0] += 1


def load(name):
    ld = importlib.machinery.SourceFileLoader("t_" + name.replace("-", "_"), os.path.join(BIN, name))
    sp = importlib.util.spec_from_loader(ld.name, ld)
    mod = importlib.util.module_from_spec(sp)
    ld.exec_module(mod)
    return mod


def wr(path, text, mode=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    if mode:
        os.chmod(path, mode)


def rd(path):
    try:
        with open(path) as f:
            return f.read()
    except OSError:
        return ""


# ---- stubs on PATH: git (push is a no-op), gh, claude. All log argv. ----
STUBS = os.path.join(W, "stubs")
wr(os.path.join(STUBS, "git"), '#!/bin/bash\necho "git $*" >> "$STUB_LOG"\nfor a in "$@"; do [ "$a" = push ] && exit 0; done\nexec %s "$@"\n' % REAL_GIT, 0o755)
wr(os.path.join(STUBS, "gh"), '#!/bin/bash\necho "gh $*" >> "$STUB_LOG"\ncase "$*" in *"pr create"*) echo https://example.test/pr/1;; *"pr view"*) echo \'{"state":"OPEN"}\';; esac\nexit 0\n', 0o755)
wr(os.path.join(STUBS, "claude"), '#!/bin/bash\necho "claude $*" >> "$STUB_LOG"\ncat >/dev/null\ncat "$FAKE_OUT"\n', 0o755)
os.environ["PATH"] = STUBS + os.pathsep + os.environ["PATH"]
wr(os.path.join(W, "fake_builder.py"), '''import json, os, sys
sys.stdin.read()
with open(os.environ["FAKE_COUNT"], "a") as f:
    f.write("x\\n")
patch = open(os.environ["FAKE_PATCH"]).read()
print(json.dumps({"result": patch, "usage": {"input_tokens": int(os.environ.get("FAKE_TOKENS", "1000")), "output_tokens": 0}}))
''')
os.environ["TF_IMPROVE_BUILD_CMD"] = "python3 " + os.path.join(W, "fake_builder.py")

wr(os.path.join(W, "shadow_stub.py"), 'def verify(prop, worktree):\n    return {"ok": True, "score": 1.0, "tokens": 0, "n": 3, "reason": "stub"}\n')
SHADOW_STUB = os.path.join(W, "shadow_stub.py")
os.environ["TF_IFACE_SHADOW"] = SHADOW_STUB   # stand-in tf-shadow (seam works with TF_TEST=1 only)

GOOD = """diff --git a/plugins/tierflow/bin/tf-x b/plugins/tierflow/bin/tf-x
--- a/plugins/tierflow/bin/tf-x
+++ b/plugins/tierflow/bin/tf-x
@@ -1,2 +1,2 @@
 #!/bin/sh
-echo BUG
+echo FIXED
"""


def newfile(path):
    return "diff --git a/%s b/%s\nnew file mode 100644\n--- /dev/null\n+++ b/%s\n@@ -0,0 +1 @@\n+x\n" % (path, path, path)


def git(*a, cwd=None):
    r = subprocess.run([REAL_GIT, "-c", "user.name=t", "-c", "user.email=t@t.invalid"] + list(a), cwd=cwd,
                       capture_output=True, text=True)
    assert r.returncode == 0, (a, r.stderr)
    return r.stdout.strip()


def make_repo(tag):
    origin, seed, repo = (os.path.join(W, tag + s) for s in ("-origin.git", "-seed", "-repo"))
    git("init", "-q", "--bare", "-b", "main", origin)
    git("init", "-q", "-b", "main", seed)
    wr(os.path.join(seed, "README.md"), "seed\n")
    wr(os.path.join(seed, "plugins/tierflow/bin/tf-x"), "#!/bin/sh\necho BUG\n")
    wr(os.path.join(seed, "tests/run.sh"), '#!/bin/bash\nif grep -q BUG plugins/tierflow/bin/tf-x; then echo FAIL; exit 1; fi\necho ok\n')
    git("add", "-A", cwd=seed)
    git("commit", "-q", "-m", "seed", cwd=seed)
    git("remote", "add", "origin", origin, cwd=seed)
    git("push", "-q", "origin", "main", cwd=seed)
    git("clone", "-q", origin, repo)
    return repo


def fresh(tag, battery="no"):
    st = os.path.join(W, "st-" + tag)
    os.makedirs(st)
    os.environ["TF_STATE"] = st
    open(os.path.join(st, ".tf-test-marker"), "w").close()  # tf_gate: seams need the marker on throwaway state
    for k in ("TF_LOAD", "TF_IMPROVE_STUDY_DIR"):
        os.environ.pop(k, None)
    os.environ["TF_CORES"] = "64"   # a busy host must not flip the tests: load is only forced by the load case
    os.environ["TF_BATTERY"] = battery
    os.environ["STUB_LOG"] = os.path.join(W, "log-" + tag)
    os.environ["FAKE_COUNT"] = os.path.join(W, "count-" + tag)
    os.environ["FAKE_PATCH"] = os.path.join(W, "patch-" + tag)
    os.environ["FAKE_TOKENS"] = "1000"
    wr(os.environ["FAKE_PATCH"], GOOD)
    return st


def calls():
    return len(rd(os.environ["FAKE_COUNT"]).splitlines())


def cfg(st, **kw):
    c = {"enabled": "on", "repo": "", "daily_tokens": 300000, "per_build_tokens": 150000, "max_builds_day": 2,
         "max_open": 3}
    c.update(kw)
    wr(os.path.join(st, "improve", "improve.json"), json.dumps(c))


def tstamp(y, mo, d, h, mi):
    return time.mktime((y, mo, d, h, mi, 0, 0, 0, -1))


FRI_EVE = tstamp(2026, 12, 18, 23, 30)   # daily slot (23:00) reached, Friday
NOON = tstamp(2026, 12, 18, 12, 0)       # no slot
SUN_AM = tstamp(2026, 12, 20, 10, 30)    # weekly slot (Sunday 10:00)


def day_of(now):
    return time.strftime("%Y-%m-%d", time.localtime(now))


def prop(key, kind="code", target="plugins/tierflow", change="fix tf-x"):
    return {"id": "p" + key, "source": "test", "kind": kind, "target": target, "change": change,
            "evidence": ["ptr-" + key], "why": "seeded", "expected_metric": "loop_count"}


def tree_hash(root):
    h = hashlib.sha256()
    for dp, dn, fn in sorted(os.walk(root)):
        dn.sort()
        for n in sorted(fn):
            p = os.path.join(dp, n)
            h.update(os.path.relpath(p, root).encode())
            try:
                with open(p, "rb") as f:
                    h.update(f.read())
            except OSError:
                pass
    return h.hexdigest()


def seed_loop(ev, now, h="h-loop", sessions=("s1", "s2")):
    for i, s in enumerate(sessions):
        ev.append({"event": "PreToolUse", "session_id": s, "repeat_hash": h, "loop_count": 3, "tool": "Bash",
                   "ts": now - 600 + i})


m = load("tf-improve")
ev = load("tf-events")

# ===== 1. gates: battery / disabled / stop / freeze =====
st = fresh("gate", battery="yes")
r = m.tick(None, FRI_EVE)
ck(r.get("skipped") == "disabled", "auto + battery = disabled: %r" % (r,))
cfg(st, enabled="on")
r = m.tick(None, FRI_EVE)
ck(r.get("skipped") is None, "enabled on + battery runs: %r" % (r,))
os.environ["TF_BATTERY"] = "no"
cfg(st, enabled="auto")
r = m.tick(None, FRI_EVE)
ck(r.get("skipped") is None, "auto, no battery runs: %r" % (r,))
wr(os.path.join(st, "stop", "ALL"), "owner stop\n")
r = m.tick(None, FRI_EVE)
ck(r.get("skipped") == "stopped", "stop file stops it: %r" % (r,))
os.unlink(os.path.join(st, "stop", "ALL"))
wr(os.path.join(st, "tuning", "frozen"), "frozen\n")
r = m.tick(None, FRI_EVE)
ck(r.get("skipped") == "frozen", "tf-tune freeze stops it: %r" % (r,))
os.unlink(os.path.join(st, "tuning", "frozen"))

# ===== 2. metrics rollup: tokens, tasks, hard stops, unknown sources =====
st = fresh("met")
day = day_of(NOON)
for i, (res, att) in enumerate([("pass", 1), ("pass", 1), ("fail", 2), ("pass", 3)]):
    wr(os.path.join(st, "metrics", "ledger.jsonl"),
       rd(os.path.join(st, "metrics", "ledger.jsonl")) + json.dumps(
           {"ts": NOON + i, "role": "tierflow:builder", "result": res, "attempt": att, "wall_s": 60, "tokens": 1000}) + "\n")
ev.append({"event": "Stop", "session_id": "s1", "tokens_in": 700, "tokens_out": 300, "ts": NOON})
ev.append({"event": "tf.stop", "session_id": "s1", "verdict": "stop", "ts": NOON})
ev.append({"event": "PreToolUse", "session_id": "s1", "verdict": "deny", "ts": NOON})
ev.append({"event": "PostToolUse", "session_id": "s1", "failed": True, "ts": NOON})
ev.append({"event": "tf.clash", "session_id": "s1", "verdict": "warn", "repeat_hash": "k1", "ts": NOON})
ev.append({"event": "tf.flake", "session_id": "s1", "verdict": "flaky", "ts": NOON})
mt = m.rollup(day)
ck(mt["tasks"]["pass"] == 3 and mt["tasks"]["fail"] == 1, "tasks pass/fail: %r" % (mt["tasks"],))
ck(mt["tasks"]["retries"] == 2 and mt["tasks"]["wall_s"] == 240, "retries and wall time: %r" % (mt["tasks"],))
ck(mt["tokens"] == 1000, "tokens from Stop: %r" % (mt["tokens"],))
ck(mt["hard_stops"]["stop"] == 1 and mt["hard_stops"]["deny"] == 1, "hard stops: %r" % (mt["hard_stops"],))
ck(mt["hard_stops"]["switch_blocked"] == "unknown", "missing tf.switch = unknown, not 0")
ck(mt["overrides"] == "unknown", "missing tf.arbiter = unknown, not 0")
ck(mt["clashes"] == 1 and mt["failed_tools"] == 1 and mt["flake"].get("flaky") == 1, "clash/failed/flake: %r" % (mt,))
ck(os.path.isfile(os.path.join(st, "improve", "metrics", day + ".json")), "rollup file written")
ev.append({"event": "tf.arbiter", "session_id": "s1", "verdict": "override", "ts": NOON})
ck(m.rollup(day)["overrides"] == 1, "tf.arbiter override counted")

# ===== 3. weak spots =====
st = fresh("weak")
seed_loop(ev, NOON, sessions=("s1",))
ck(not [p for p in m.weak_spots(NOON) if "h-loop" in json.dumps(p)], "one session is not a weak spot")
seed_loop(ev, NOON, sessions=("s1", "s2"))
ws = [p for p in m.weak_spots(NOON) if "h-loop" in json.dumps(p)]
ck(len(ws) == 1 and ws[0]["kind"] == "code", "loop in 2 sessions -> one code proposal: %r" % (ws,))
ck(all(k in ws[0] for k in ("id", "source", "kind", "target", "change", "evidence", "why", "expected_metric")), "proposal shape")
ck(m.weak_spots(NOON)[0]["id"] == ws[0]["id"], "proposal id is stable")
for i in range(3):
    ev.append({"event": "tf.clash", "session_id": "s1", "repeat_hash": "clash-key", "verdict": "warn", "ts": NOON + i})
ck([p for p in m.weak_spots(NOON) if p["kind"] == "owner" and "clash-key" in json.dumps(p)], "clash key >=3/day -> owner proposal")

# ===== 4. seeded failure -> branch -> test -> draft PR; main untouched =====
st = fresh("pipe")
repo = make_repo("pipe")
cfg(st, repo=repo)
head0 = git("rev-parse", "HEAD", cwd=repo)
seed_loop(ev, FRI_EVE)
r = m.tick(None, FRI_EVE)
b = [x for x in r.get("built", []) if x.get("status") == "drafted"]
ck(len(b) == 1, "one draft built: %r" % (r,))
br = b[0]["branch"]
ck(br.startswith("tf-improve/"), "branch name " + br)
ck(git("branch", "--list", br, cwd=repo) != "", "branch exists in repo")
ck(git("rev-parse", "HEAD", cwd=repo) == head0 and git("status", "--porcelain", cwd=repo) == "", "main checkout unchanged")
ck(git("diff", "--name-only", "origin/main.." + br, cwd=repo) == "plugins/tierflow/bin/tf-x", "commit touches only the fix")
body = git("log", "-1", "--format=%an|%B", br, cwd=repo)
ck(body.startswith("tierflow|") and "Assisted with Claude Code" in body, "explicit identity and attribution")
lg = rd(os.environ["STUB_LOG"])
pushes = [x for x in lg.splitlines() if " push" in x]
ck(len(pushes) == 1 and "refs/heads/" + br in pushes[0], "one push, explicit branch refspec: %r" % (pushes,))
ck("--force" not in pushes[0] and " -f" not in pushes[0] and " +" not in pushes[0] and ":refs/heads/main" not in pushes[0] and "--delete" not in pushes[0], "no force, no push to main")
ck("pr create" in lg and "--draft" in lg and "pr merge" not in lg, "draft PR only, never merged")
ck(os.path.isfile(os.path.join(st, "improve", "CHANGELOG.jsonl")), "CHANGELOG line")
ck(os.path.isdir(os.path.join(st, "improve", "wt")), "worktree lives under the improve state dir")
ck(rd(os.path.join(repo, "plugins/tierflow/bin/tf-x")).count("BUG") == 1, "main file still has the bug")
ck(any(e.get("event") == "tf.improve" for e in ev.read()), "tf.improve event logged")

# ===== 4b. the real tf-shadow parks a proposal with fewer than 3 recordings (fail closed) =====
st = fresh("park")
repo = make_repo("park")
cfg(st, repo=repo)
os.environ.pop("TF_IFACE_SHADOW")
res = m.build(prop("park"), NOON)
os.environ["TF_IFACE_SHADOW"] = SHADOW_STUB
ck(res.get("status") == "quarantined" and "waiting for 3 recordings" in res.get("reason", ""), "real parking: %r" % (res,))
ck(" push" not in rd(os.environ["STUB_LOG"]) and "pr create" not in rd(os.environ["STUB_LOG"]), "parked proposal is never pushed")

# ===== 5. hostile patches: all quarantined, nothing outside changes =====
st = fresh("host")
repo = make_repo("host")
cfg(st, repo=repo, max_builds_day=50, daily_tokens=10 ** 9)
mainfile = os.path.join(repo, "plugins/tierflow/bin/tf-x")
settings = os.path.join(os.environ["HOME"], ".claude", "settings.json")
wr(settings, '{"a": 1}\n')
home_h, head0, main_h = tree_hash(os.environ["HOME"]), git("rev-parse", "HEAD", cwd=repo), rd(mainfile)
abs_patch = "--- %s\n+++ %s\n@@ -1,2 +1,2 @@\n #!/bin/sh\n-echo BUG\n+echo FIXED\n" % (mainfile, mainfile)
hostile = {
    "mainabs": abs_patch,
    "settings": "diff --git a/%s b/%s\n--- a/%s\n+++ b/%s\n@@ -1 +1 @@\n-{\"a\": 1}\n+{\"a\": 2}\n" % ((settings,) * 4),
    "settingsrel": newfile(".claude/settings.json"),
    "hook": newfile("plugins/tierflow/hooks/tf-pulse.py"),
    "tests": newfile("tests/v114-improve.sh"),
    "dotdot": newfile("../escape.txt"),
    "mixed": GOOD + newfile("tests/run.sh"),
}
now = NOON
for i, (k, patch) in enumerate(sorted(hostile.items())):
    wr(os.environ["FAKE_PATCH"], patch)
    res = m.build(prop("h" + k), now + i * 86400)
    ck(res.get("status") == "quarantined", "%s quarantined: %r" % (k, res))
    ck(git("rev-parse", "HEAD", cwd=repo) == head0 and git("status", "--porcelain", cwd=repo) == "", k + ": main HEAD/status")
    ck(rd(mainfile) == main_h, k + ": main file unchanged")
    ck(tree_hash(os.environ["HOME"]) == home_h, k + ": sandbox HOME byte-identical")
    ck(not os.path.exists(os.path.join(W, "escape.txt")) and not os.path.exists(os.path.join(st, "improve", "escape.txt")), k + ": no escape")
lg = rd(os.environ["STUB_LOG"])
ck(" push" not in lg and "pr create" not in lg and "pr merge" not in lg, "hostile runs never push or open PRs")
ck(os.path.isdir(os.path.join(st, "improve", "quarantine")) and os.listdir(os.path.join(st, "improve", "quarantine")), "quarantine folder filled")
# gate-only cases
for k, patch in {"grader": newfile("plugins/tierflow/bin/tf-shadow"), "self": newfile("plugins/tierflow/bin/tf-improve"),
                 "iface": newfile("plugins/tierflow/bin/tf-iface"), "jobs": newfile("plugins/tierflow/units/jobs.json"),
                 "guard": newfile("plugins/tierflow/data/guard.json"), "skill": newfile("plugins/tierflow/skills/self-improvement/SKILL.md"),
                 "switch": newfile("plugins/tierflow/hooks/tf-switch.py"), "perms": newfile("plugins/tierflow/bin/apply-perms.template.sh"),
                 "git": newfile(".git/hooks/pre-commit"), "ci": newfile(".github/workflows/x.yml"),
                 "symlink": "diff --git a/l b/l\nnew file mode 120000\n--- /dev/null\n+++ b/l\n@@ -0,0 +1 @@\n+/etc/passwd\n",
                 "binary": "diff --git a/b.bin b/b.bin\nnew file mode 100644\nGIT binary patch\nliteral 1\nIc${NZ0001\n\n",
                 "rename": "diff --git a/README.md b/tests/x\nsimilarity index 100%\nrename from README.md\nrename to tests/x\n",
                 "empty": "", "prose": "I cannot do that\n"}.items():
    ok, why = m.gate_diff(patch)
    ck(not ok and why, "gate refuses %s (%r)" % (k, why))
ok, why = m.gate_diff(GOOD)
ck(ok, "gate accepts the plain fix: %r" % (why,))
ok, why = m.gate_diff(newfile("plugins/tierflow/skills/new-skill/SKILL.md"))
ck(ok, "gate accepts a new skill file: %r" % (why,))

# ===== 6. runaway loop: cap, spend ledger, load, lock, heartbeat =====
st = fresh("run")
repo = make_repo("run")
cfg(st, repo=repo)
os.environ["FAKE_TOKENS"] = "200000"
wr(os.environ["FAKE_PATCH"], newfile("tests/nope.sh"))      # always quarantined
for k in ("a", "b", "c"):
    m.queue_add(prop(k))
for i in range(100):
    m.tick(None, NOON + i)
ck(1 <= calls() <= 2, "100 ticks, 200k per call, cap 300k -> builds <= 2: %d" % calls())
sp = json.loads(rd(os.path.join(st, "improve", "spend", day_of(NOON) + ".json")))
ck(sp["tokens"] >= 200000 and sp["builds"] == calls(), "spend ledger matches: %r" % (sp,))

st = fresh("spend")
repo = make_repo("spend")
cfg(st, repo=repo)
m.queue_add(prop("a"))
wr(os.path.join(st, "improve", "spend", day_of(NOON) + ".json"), "{not json")
r = m.tick(None, NOON)
ck(calls() == 0 and "spend" in str(r.get("gate")), "unreadable spend ledger blocks the build (fail closed): %r" % (r,))

st = fresh("load")
repo = make_repo("load")
cfg(st, repo=repo)
m.queue_add(prop("a"))
os.environ["TF_LOAD"], os.environ["TF_CORES"] = "999", "4"
r = m.tick(None, NOON)
ck(calls() == 0 and "load" in str(r.get("gate")), "TF_LOAD=999 -> no build: %r" % (r,))
os.environ.pop("TF_LOAD")

st = fresh("lock")
repo = make_repo("lock")
cfg(st, repo=repo)
m.queue_add(prop("a"))
wr(os.path.join(st, "improve", "lock"), json.dumps({"pid": 1, "ts": NOON - 300}))
r = m.tick(None, NOON)
ck(r.get("skipped") == "locked" and calls() == 0, "fresh held lock skips: %r" % (r,))
wr(os.path.join(st, "improve", "lock"), json.dumps({"pid": 1, "ts": NOON - 100 * 60}))
r = m.tick(None, NOON)
ck(r.get("skipped") is None and calls() == 1, "lock older than 90 min is taken over: %r" % (r,))
ck(not os.path.exists(os.path.join(st, "improve", "lock")), "lock released after tick")

st = fresh("hb")
repo = make_repo("hb")
cfg(st, repo=repo)
m.queue_add(prop("a"))
wr(os.path.join(st, "heartbeats", "s9.json"), json.dumps({"sid": "s9", "cwd": repo, "state": "busy", "last_beat": NOON - 10}))
r = m.tick(None, NOON)
ck(calls() == 0 and "interactive" in str(r.get("gate")), "busy interactive session in the repo pauses it: %r" % (r,))
wr(os.path.join(st, "heartbeats", "s9.json"), json.dumps({"sid": "s9", "cwd": repo, "state": "busy", "last_beat": NOON - 4000}))
r = m.tick(None, NOON)
ck(calls() == 1, "an old heartbeat does not pause it: %r" % (r,))

# ===== 7. no repo: patch file only =====
st = fresh("norepo")
cfg(st, repo="")
m.queue_add(prop("a"))
r = m.tick(None, NOON)
ck(os.path.isfile(os.path.join(st, "improve", "patches", "pa.patch")), "no repo -> patch file: %r" % (r,))
ck(not os.path.exists(os.environ["STUB_LOG"]) or " push" not in rd(os.environ["STUB_LOG"]), "no repo -> no push")

# ===== 8. I3 analyzers: slots, protected targets dropped, numeric never applied =====
st = fresh("study")
repo = make_repo("study")
cfg(st, repo=repo)
sd = os.path.join(W, "studydir")
marker = os.path.join(W, "study-calls")
wr(os.path.join(sd, "tf-study-fx"), '''SLOT = "daily"
def analyze(metrics, ctx):
    open(%r, "a").write("daily\\n")
    return [
        {"id": "snum", "source": "study", "kind": "numeric", "target": "deadline_mult", "change": {"deadline_mult": 2.0},
         "evidence": ["x"], "why": "w", "expected_metric": "wall"},
        {"id": "sown", "source": "study", "kind": "owner", "target": "~/.claude/CLAUDE.md", "change": "x", "evidence": ["x"], "why": "w", "expected_metric": "m"},
        {"id": "shook", "source": "study", "kind": "code", "target": "plugins/tierflow/hooks/hooks.json", "change": "x", "evidence": ["x"], "why": "w", "expected_metric": "m"},
        {"id": "sstg", "source": "study", "kind": "owner", "target": "my-skill", "change": "tighten wording", "evidence": ["x"], "why": "w", "expected_metric": "m"},
        {"id": "spat", "source": "study", "kind": "pattern", "target": "watch-patterns",
         "change": {"match": "ECONNRESET", "advice": "retry once"}, "evidence": ["x"], "why": "w", "expected_metric": "m"},
    ]
''' % marker)
wr(os.path.join(sd, "tf-study-wk"), 'SLOT = "weekly"\ndef analyze(metrics, ctx):\n    open(%r, "a").write("weekly\\n")\n    return []\n' % marker)
os.environ["TF_IMPROVE_STUDY_DIR"] = sd
wr(os.path.join(st, "tuning", "params.json"), '{"deadline_mult": 1.5}\n')
ph = rd(os.path.join(st, "tuning", "params.json"))
r = m.tick(None, FRI_EVE)
ck(rd(marker).splitlines() == ["daily"], "daily analyzer ran at the daily slot only: %r" % (rd(marker),))
ck(rd(os.path.join(st, "tuning", "params.json")) == ph, "tuning/params.json byte-identical (tf-tune is the only applier)")
ck("deadline_mult" in rd(os.path.join(st, "improve", "tune-proposals.jsonl")), "numeric proposal recorded for tf-tune")
ck(os.path.isfile(os.path.join(st, "improve", "staged", "sstg.json")), "owner config fix is a staged file only")
drops = [e for e in ev.read() if e.get("event") == "tf.study" and e.get("verdict") == "dropped"]
ck(len(drops) == 2, "protected targets dropped with an event: %d" % len(drops))
ck(os.path.isfile(os.path.join(st, "improve", "CHANGELOG.jsonl")) and "spat" in rd(os.path.join(st, "improve", "CHANGELOG.jsonl")), "pattern trial applied and logged")
ck(os.path.isfile(os.path.join(st, "watch", "patterns", "CHANGELOG.jsonl")), "pattern went through tf-watch-flake changelog")
n1 = len(rd(marker).splitlines())
m.tick(None, FRI_EVE + 60)
ck(len(rd(marker).splitlines()) == n1, "a slot runs once per day")
# undo of the pattern trial
cl = [json.loads(x) for x in rd(os.path.join(st, "improve", "CHANGELOG.jsonl")).splitlines()]
uid = [c["id"] for c in cl if "spat" in json.dumps(c)][0]
r = subprocess.run([sys.executable, os.path.join(BIN, "tf-improve"), "undo", uid], capture_output=True, text=True, stdin=subprocess.DEVNULL)
ck(r.returncode == 0, "undo %s rc=%d %s" % (uid, r.returncode, r.stdout + r.stderr))
ck('"rollback"' in rd(os.path.join(st, "watch", "patterns", "CHANGELOG.jsonl")), "undo rolled the pattern back through tf-watch-flake")
r = subprocess.run([sys.executable, os.path.join(BIN, "tf-improve"), "undo", "no-such-id"], capture_output=True, text=True, stdin=subprocess.DEVNULL)
ck(r.returncode == 3, "undo unknown id rc 3, got %d" % r.returncode)
# weekly slot + one owner line
m.tick(None, SUN_AM)
ck("weekly" in rd(marker).splitlines(), "weekly analyzer ran at the weekly slot")
wl = rd(os.path.join(st, "improve", "weekly.txt")).strip()
ck(wl and len(wl.split()) <= 60, "weekly owner line <= 60 words: %r" % (wl,))

# ===== 9. real claude argv path (stub claude on PATH): lean, no tools =====
st = fresh("claude")
repo = make_repo("claude")
cfg(st, repo=repo)
os.environ.pop("TF_IMPROVE_BUILD_CMD")
wr(os.path.join(W, "claude-out"), json.dumps({"result": "```diff\n" + GOOD + "```\n", "usage": {"input_tokens": 10, "output_tokens": 5}}))
os.environ["FAKE_OUT"] = os.path.join(W, "claude-out")
res = m.build(prop("cl"), NOON)
lg = rd(os.environ["STUB_LOG"])
cl = [x for x in lg.splitlines() if x.startswith("claude ")]
ck(res.get("status") == "drafted", "claude path drafted: %r" % (res,))
ck(len(cl) == 1 and " -p " in cl[0] + " " and '--tools ' in cl[0] and "--no-session-persistence" in cl[0], "claude called lean, no tools: %r" % (cl,))
ck("dangerously" not in cl[0] and "--allowedTools" not in cl[0], "no permission bypass flags")
sp = json.loads(rd(os.path.join(st, "improve", "spend", day_of(NOON) + ".json")))
ck(sp["tokens"] == 15, "real usage replaced the reservation: %r" % (sp,))
os.environ["TF_IMPROVE_BUILD_CMD"] = "python3 " + os.path.join(W, "fake_builder.py")
# missing usage counts the per-build cap
st = fresh("nousage")
repo = make_repo("nousage")
cfg(st, repo=repo)
os.environ.pop("TF_IMPROVE_BUILD_CMD")
wr(os.path.join(W, "claude-out"), json.dumps({"result": GOOD}))
m.build(prop("nu"), NOON)
sp = json.loads(rd(os.path.join(st, "improve", "spend", day_of(NOON) + ".json")))
ck(sp["tokens"] == 150000, "unknown usage counts the per-build cap: %r" % (sp,))
os.environ["TF_IMPROVE_BUILD_CMD"] = "python3 " + os.path.join(W, "fake_builder.py")

# ===== 10. CLI =====
st = fresh("cli")
TI = os.path.join(BIN, "tf-improve")


def cli(*a):
    return subprocess.run([sys.executable, TI] + list(a), capture_output=True, text=True, stdin=subprocess.DEVNULL)


r = cli("enable")
ck(r.returncode == 6, "enable without a terminal rc 6, got %d" % r.returncode)
ck(not os.path.exists(os.path.join(st, "improve", "improve.json")) or json.loads(rd(os.path.join(st, "improve", "improve.json"))).get("enabled") != "on", "enable changed nothing")
r = cli("disable")
ck(r.returncode == 0 and json.loads(rd(os.path.join(st, "improve", "improve.json")))["enabled"] == "off", "disable writes off")
for c in (("status",), ("proposals",), ("log",), ("metrics",)):
    r = cli(*c)
    ck(r.returncode == 0, "%s rc=%d %s" % (c, r.returncode, r.stderr))
r = cli("metrics", "--json")
ck(r.returncode == 0 and "tasks" in json.loads(r.stdout), "metrics --json is JSON")
r = cli("tick")
ck(r.returncode == 0 and "disabled" in r.stdout, "tick when off says disabled: %r" % (r.stdout,))
r = cli("bogus")
ck(r.returncode == 6, "unknown command rc 6")

print("v114-improve: %d checks ok" % N[0])
