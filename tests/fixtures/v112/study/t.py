#!/usr/bin/env python3
"""Checks for bin/tf-outcomes, bin/tf-study-daily, bin/tf-study-weekly. argv: repo dir, work dir.
Env (TF_TEST=1, TF_STATE, HOME, CI) is set by the caller. No network, no claude CLI."""
import hashlib
import importlib.machinery
import importlib.util
import json
import os
import re
import subprocess
import sys
import time

sys.dont_write_bytecode = True
D, W = sys.argv[1], sys.argv[2]
BIN = os.path.join(D, "plugins", "tierflow", "bin")
N = [0]
DAY = 86400.0


def ck(cond, msg):
    if not cond:
        print("FAIL: " + msg)
        sys.exit(1)
    N[0] += 1


def load(name):
    p = os.path.join(BIN, name)
    ck(os.path.isfile(p), name + " exists")
    ld = importlib.machinery.SourceFileLoader("t_" + name.replace("-", "_"), p)
    mod = importlib.util.module_from_spec(importlib.util.spec_from_loader(ld.name, ld))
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


def jl(path):
    out = []
    for line in rd(path).splitlines():
        try:
            out.append(json.loads(line))
        except ValueError:
            pass
    return out


def ap(path, rec):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "a") as f:
        f.write(json.dumps(rec) + "\n")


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


def tstamp(y, mo, d, h, mi):
    return time.mktime((y, mo, d, h, mi, 0, 0, 0, -1))


FRI_AM = tstamp(2026, 12, 18, 9, 0)
FRI_EVE = tstamp(2026, 12, 18, 23, 30)
SUN_AM = tstamp(2026, 12, 20, 10, 30)
FIX = os.path.join(D, "tests", "fixtures", "v112", "study")
SHAPE = {"id", "source", "kind", "target", "change", "evidence", "why", "expected_metric"}
ID_RE = re.compile(r"^[a-z0-9][a-z0-9-]{0,40}$")


def fresh(tag):
    st = os.path.join(W, "st-" + tag)
    os.makedirs(st)
    os.environ["TF_STATE"] = st
    for k in ("TF_IMPROVE_STUDY_DIR", "TF_LOAD"):
        os.environ.pop(k, None)
    os.environ["TF_CORES"] = "64"
    os.environ["TF_BATTERY"] = "no"
    return st


ev = load("tf-events")

# ===== 0. static: no timer, no daemon, no second loop =====
for nm in ("tf-outcomes", "tf-study-daily", "tf-study-weekly"):
    src = rd(os.path.join(BIN, nm))
    ck(src.startswith("#!/usr/bin/env python3"), nm + " has a python3 shebang")
    ck(os.access(os.path.join(BIN, nm), os.X_OK), nm + " is executable")
    ck(not re.search(r"time\.sleep|threading|import sched|crontab|launchctl|systemd-run|while True", src),
       nm + " has no timer, no sleep and no loop")

dly, wkl, outc = load("tf-study-daily"), load("tf-study-weekly"), load("tf-outcomes")
ck(getattr(dly, "SLOT", None) == "daily", "daily analyzer SLOT")
ck(getattr(wkl, "SLOT", None) == "weekly", "weekly analyzer SLOT")


def seed_loop(st, now, h, sessions, count=3, tool="Bash"):
    for i, s in enumerate(sessions):
        ev.append({"event": "PreToolUse", "session_id": s, "repeat_hash": h, "loop_count": count, "tool": tool,
                   "ts": now - 600 + i})


def seed_ledger(st, now, role, ago_days, n, tokens, result="pass"):
    for i in range(n):
        ap(os.path.join(st, "metrics", "ledger.jsonl"),
           {"ts": now - ago_days * DAY - i * 60, "src": "mission", "role": role, "tokens": tokens, "result": result})


# ===== 1. daily analyzer: proposals from a seeded repeat loop =====
st = fresh("daily")
seed_loop(st, FRI_EVE, "abcdef0123456789", ("s1", "s2"))
seed_loop(st, FRI_EVE, "one000session0000", ("s9",))                    # one session only: no proposal
seed_loop(st, FRI_EVE, "low0count0000000", ("s3", "s4"), count=2)       # loop_count 2: no proposal
seed_loop(st, FRI_EVE - 3 * DAY, "oldloop000000000", ("s5", "s6"))       # outside the window: no proposal
for i, rnd in enumerate((1, 3, 4)):                                       # help ladder state, rounds 3 and 4 count
    wr(os.path.join(st, "help", "key%d.json" % i), json.dumps({"sid": "s1", "key": "key%d" % i, "round": rnd,
                                                                "line": "same call again", "started": FRI_EVE - 900}))
seed_ledger(st, FRI_EVE, "builder", 0.1, 3, 5000, result="fail")
seed_ledger(st, FRI_EVE, "scout", 0.1, 3, 500, result="pass")
ctx = {"now": FRI_EVE, "state_dir": st, "repo": ""}
before = tree_hash(st)

# audit hook: any write, rename, delete, spawn or connect while an analyzer runs is a failure
WRITES, ACTIVE = [], [False]
WATCH = ("os.mkdir", "os.rename", "os.replace", "os.remove", "os.rmdir", "os.truncate", "os.symlink", "os.link",
         "os.utime", "os.chmod", "shutil.rmtree", "shutil.copyfile", "shutil.move", "subprocess.Popen", "socket.connect",
         "os.system", "os.exec", "os.posix_spawn", "os.fork")


def hook(name, args):
    if not ACTIVE[0]:
        return
    if name == "open":
        mode, flags = args[1], args[2]
        if (isinstance(mode, str) and any(c in mode for c in "wax+")) or \
                (isinstance(flags, int) and flags & (os.O_WRONLY | os.O_RDWR | os.O_CREAT | os.O_APPEND | os.O_TRUNC)):
            WRITES.append((name, str(args[0])))
    elif name in WATCH:
        WRITES.append((name, str(args[0]) if args else ""))


sys.addaudithook(hook)
ACTIVE[0] = True
open(os.path.join(W, "control.txt"), "w").close()      # control: the hook really sees a write
ck(len(WRITES) == 1, "audit hook sees a control write: %r" % (WRITES,))
del WRITES[:]
props = dly.analyze({}, ctx)
ACTIVE[0] = False
ck(not WRITES, "daily analyze() wrote nothing: %r" % (WRITES,))
ck(tree_hash(st) == before, "state tree byte-identical after daily analyze()")
ck(isinstance(props, list) and props, "daily analyze() returns proposals")
for p in props:
    ck(set(p) == SHAPE, "proposal has the tf-improve shape: %r" % sorted(p))
    ck(ID_RE.match(p["id"]) and isinstance(p["evidence"], list) and p["evidence"], "proposal id and evidence: %r" % p["id"])
pats = [p for p in props if p["kind"] == "pattern"]
ck(len(pats) == 1, "one trial pattern for the one repeated loop: %r" % [(p["kind"], p["id"]) for p in props])
pt = pats[0]
ck(isinstance(pt["change"], dict) and set(pt["change"]) == {"match", "advice"}, "pattern change is {match, advice}")
ck(re.compile(pt["change"]["match"]).search("loop key abcdef012345 again"), "pattern match finds the loop hash")
ck(len(pt["change"]["advice"]) <= 200 and "\n" not in pt["change"]["advice"], "advice is one short line")
ck("repeat_hash:abcdef0123456789" in pt["evidence"] and "sessions:2" in pt["evidence"], "pattern evidence pointers: %r" % pt["evidence"])
gd = [p for p in props if p["kind"] == "guidance"]
ck(gd and all(p["target"] == "$TF_STATE/arbiter/guidance.md" for p in gd), "guidance targets guidance.md: %r" % [p["target"] for p in gd])
ck(any("help" in json.dumps(p["evidence"]) for p in gd), "a guidance note from help rounds 3 and 4")
ck(any("builder" in json.dumps(p) for p in gd), "a guidance note from yesterday's failed builder steps")
ck(not any("oldloop" in json.dumps(p) or "one000" in json.dumps(p) or "low0count" in json.dumps(p) for p in props),
   "other hashes made no proposal")
ck(dly.analyze({}, ctx) == props, "analyze() is deterministic")
st_q = fresh("daily-quiet")
ck(dly.analyze({}, {"now": FRI_EVE, "state_dir": st_q, "repo": ""}) == [], "quiet day: no proposals")
ck(dly.analyze({}, {"now": FRI_EVE, "state_dir": os.path.join(W, "nosuch"), "repo": ""}) == [], "missing state: no proposals, no raise")
ck(dly.analyze(None, None) == [], "bad ctx: no raise")

# ===== 2. end to end: seeded loop -> trial pattern after one daily slot, through tf-improve's real loader =====
st = fresh("e2e")
imp = load("tf-improve")
wr(os.path.join(W, "stub_builder.py"), 'import sys, json\nsys.stdin.read()\nprint(json.dumps({"result": "", "usage": {"input_tokens": 1, "output_tokens": 0}}))\n')
os.environ["TF_IMPROVE_BUILD_CMD"] = "python3 " + os.path.join(W, "stub_builder.py")
wr(os.path.join(st, "improve", "improve.json"), json.dumps({"enabled": "on", "repo": "", "daily_tokens": 300000,
                                                           "per_build_tokens": 150000, "max_builds_day": 2, "max_open": 3,
                                                           "daily_at": "23:00", "weekly_at": "10:00"}))
seed_loop(st, FRI_EVE, "feedface12345678", ("sa", "sb"))
pat_log = os.path.join(st, "watch", "patterns", "CHANGELOG.jsonl")
learned = os.path.join(st, "watch", "patterns", "learned-flake.json")
imp.tick(None, FRI_AM)
ck(not os.path.exists(learned), "before the daily slot: no pattern")
r = imp.tick(None, FRI_EVE)
ck(isinstance(r, dict) and "skipped" not in r, "tf-improve tick ran: %r" % (r,))
ents = json.loads(rd(learned) or "[]")
mine = [e for e in ents if "feedface" in e.get("match", "")]
ck(len(mine) == 1, "one learned pattern from the seeded loop: %r" % (ents,))
ck(mine[0]["mode"] == "trial" and mine[0]["kind"] == "log" and mine[0]["weight"] <= 0.5, "it is a trial pattern: %r" % (mine[0],))
ck(any(c.get("op") == "create" and c.get("id") == mine[0]["id"] for c in jl(pat_log)), "tf-watch-flake change log has the create line")
icl = jl(os.path.join(st, "improve", "CHANGELOG.jsonl"))
ck(any(c.get("op") == "pattern" and c.get("pattern") == mine[0]["id"] for c in icl), "tf-improve change log has the pattern line (undo id)")
ck(any(x["id"].startswith("loop-") for x in imp.queue_all() if x["kind"] == "pattern"), "queued by the study analyzer, kind pattern")
n1 = len(ents)
imp.tick(None, FRI_EVE + 120)
ck(len(json.loads(rd(learned))) == n1, "a second tick the same day adds nothing (one slot per day)")
imp.tick(None, FRI_EVE + DAY - 1200)
ck(len(json.loads(rd(learned))) == n1, "the same loop seen by the next daily slot is not proposed twice")
ck(sum(1 for x in imp.queue_all() if x["kind"] == "pattern") == 1, "one pattern in the queue")
del os.environ["TF_IMPROVE_BUILD_CMD"]

# ===== 3. outcomes =====
st = fresh("outcomes")
R = os.path.join(W, "repo-out")
dec = os.path.join(R, ".tierflow", "decisions")
NOW = FRI_EVE


def decision(did, age_h, verdict="accepted", question=None, sha="", inputs=()):
    return {"id": did, "ts": NOW - age_h * 3600.0, "mode": "decide", "stage": "", "question": question or ("q " + did),
            "options": [], "chosen": "", "why": "w", "confidence": 0.8, "inputs": list(inputs), "mindset": "skeptic",
            "verdict": verdict, "reversible": True, "revisit_trigger": "", "sha": sha, "outcome": None, "by": "rules"}


rows = [decision("d-good", 30, inputs=["step:m1:s-good"]),
        decision("d-bad", 30, inputs=["step:m1:s-bad"]),
        decision("d-retry", 30, inputs=["step:m1:s-retry"]),
        decision("d-permit", 30, verdict="needs work", sha="c0ffee1234567"),
        decision("d-first", 40, verdict="accepted", question="same question"),
        decision("d-second", 30, verdict="needs work", question="same question"),
        decision("d-young", 2, inputs=["step:m1:s-good"]),
        decision("d-noevidence", 30),
        decision("d-owner", 30)]
for r_ in rows:
    ap(os.path.join(dec, "log.jsonl"), r_)
LEGACY = os.path.join(dec, "outcomes.jsonl")
ap(LEGACY, {"ts": NOW - 3600, "id": "d-owner", "outcome": "reversed", "by": "owner", "note": "no"})
mp = os.path.join(st, "missions", "proj", "m1.json")
wr(mp, json.dumps({"id": "m1", "goal": "g", "root": R, "status": "IN_PROGRESS", "steps": {
    "s-good": {"state": "pass", "accept": "true", "attempt": 1},
    "s-bad": {"state": "fail", "accept": "true", "attempt": 1},
    "s-retry": {"state": "pass", "accept": "true", "attempt": 2}}}))
os.utime(mp, (NOW - 3600, NOW - 3600))
wr(os.path.join(st, "switches", "permits", "abc123abc123.json"), json.dumps(
    {"switch": "push", "repo": R, "sha": "c0ffee1234567", "by": "owner", "used": False, "ts": NOW - 7200}))
logb = rd(os.path.join(dec, "log.jsonl"))
res = outc.tick(NOW)
ck(not os.path.exists(LEGACY) and os.path.isfile(LEGACY + ".migrated"), "old outcomes.jsonl folded in and renamed .migrated")
by = {}
for o in jl(os.path.join(dec, "log.jsonl")):
    if "mode" in o or o.get("outcome") is None:
        continue
    by.setdefault(o["id"], []).append(o)
ck(by["d-good"][-1]["outcome"] == "good", "later step pass = good: %r" % by.get("d-good"))
ck(by["d-bad"][-1]["outcome"] == "bad", "later step fail = bad")
ck(by["d-retry"][-1]["outcome"] == "bad", "step passed only on a retry = bad")
ck(by["d-permit"][-1]["outcome"] == "reversed" and by["d-permit"][-1]["by"] == "tf-outcomes", "owner allow-once against needs work = override")
ck(by["d-first"][-1]["outcome"] == "reversed", "second opinion flipped the verdict = override")
ck("d-second" not in by, "the flipping second opinion itself is untouched")
ck("d-young" not in by, "a decision under 24 h old is left alone")
ck("d-noevidence" not in by, "no evidence = no guess, outcome stays open")
ck(rd(os.path.join(dec, "log.jsonl")).startswith(logb), "the decision log is never rewritten, only appended")
ov = [e for e in ev.read() if e.get("event") == "tf.arbiter" and e.get("verdict") == "override"]
ck(sorted(e.get("repeat_hash") for e in ov) == ["d-first", "d-owner", "d-permit"], "override events: %r" % [e.get("repeat_hash") for e in ov])
for o in by["d-good"] + by["d-permit"]:
    ck({"ts", "id", "outcome", "by", "note"} <= set(o), "outcome line fields: %r" % sorted(o))
h1 = tree_hash(st) + tree_hash(R)
n_ev = len(list(ev.read()))
outc.tick(NOW + 60)
ck(tree_hash(st) + tree_hash(R) == h1 and len(list(ev.read())) == n_ev, "a second tick changes nothing (idempotent)")
open(LEGACY, "w").write(rd(LEGACY + ".migrated"))      # old file reappears: folding it again adds nothing
h2 = tree_hash(os.path.join(R, ".tierflow", "decisions", "log.jsonl")) if False else rd(os.path.join(dec, "log.jsonl"))
outc.tick(NOW + 90)
ck(rd(os.path.join(dec, "log.jsonl")) == h2 and not os.path.exists(LEGACY), "migration is idempotent by id")
ck(isinstance(res, (list, dict)), "tick returns a result")
out = subprocess.run([sys.executable, os.path.join(BIN, "tf-outcomes"), "tick", "--now", str(NOW + 120)], capture_output=True,
                     text=True, stdin=subprocess.DEVNULL)
ck(out.returncode == 0, "tf-outcomes tick CLI rc 0: %r" % out.stderr)
out = subprocess.run([sys.executable, os.path.join(BIN, "tf-outcomes"), "bogus"], capture_output=True, text=True, stdin=subprocess.DEVNULL)
ck(out.returncode == 6, "tf-outcomes unknown command rc 6, got %d" % out.returncode)

# ===== 4. weekly analyzer =====
st = fresh("weekly")
R2 = os.path.join(W, "repo-wk")
for i in range(6):
    ap(os.path.join(R2, ".tierflow", "decisions", "log.jsonl"), decision("w%d" % i, 24 * 3 + i))
    ap(os.path.join(R2, ".tierflow", "decisions", "outcomes.jsonl"),
       {"ts": SUN_AM - DAY, "id": "w%d" % i, "outcome": "reversed" if i < 3 else "good", "by": "agent", "note": "x"})
for role in ("builder", "switch-helper"):
    seed_ledger(st, SUN_AM, role, 9, 6, 1000, result="pass")
    seed_ledger(st, SUN_AM, role, 1, 4, 2000, result="fail")
    seed_ledger(st, SUN_AM, role, 2, 2, 2000, result="pass")
seed_ledger(st, SUN_AM, "scout", 9, 6, 800)
seed_ledger(st, SUN_AM, "scout", 1, 6, 800)
for i in range(2):
    wr(os.path.join(st, "registry", "scores", "cand%d.json" % i),
       json.dumps({"id": "cand%d" % i, "ok": False, "score": 0.8317, "old_score": 0.9, "regression_ok": False}))
for i, t in enumerate(["Your build passed. Nothing needed from you.", "Traceback (most recent call last):\n  File \"/Users/x/a.py\", line 3\nValueError: bad",
                       "The tests passed. Nothing needed.", "error id=1234567890123 at /home/u/x/y deadbeefdeadbeef0000",
                       "Done. Nothing needed from you.", "[2026-12-18 10:00:01] ERROR boom 0123456789abcdef0123"]):
    ap(os.path.join(st, "voice", "outbox.jsonl"), {"ts": SUN_AM - 3600 * (i + 1), "text": t})
for i in range(2):
    os.utime(os.path.join(st, "registry", "scores", "cand%d.json" % i), (SUN_AM - 3600, SUN_AM - 3600))
ctx = {"now": SUN_AM, "state_dir": st, "repo": R2}
before = tree_hash(st) + tree_hash(R2)
ACTIVE[0] = True
props = wkl.analyze({}, ctx)
ACTIVE[0] = False
ck(not WRITES, "weekly analyze() wrote nothing: %r" % (WRITES,))
ck(tree_hash(st) + tree_hash(R2) == before, "weekly: state and repo byte-identical after analyze()")
for p in props:
    ck(set(p) == SHAPE and ID_RE.match(p["id"]), "weekly proposal shape: %r" % sorted(p))
kinds = sorted(p["kind"] for p in props)
ck(kinds == ["code", "code", "code", "maintenance", "numeric", "subagent", "subagent"], "weekly kinds: %r" % kinds)
num = [p for p in props if p["kind"] == "numeric"][0]
ck(num["target"] == "escalate_rate_max" and isinstance(num["change"], dict) and num["change"].get("escalate_rate_max") == 0.25,
   "numeric goes to tf-tune with a tighter value: %r" % (num,))
sub = {p["target"] for p in props if p["kind"] == "subagent"}
ck(sub == {"registry:builder", "registry:switch-helper"}, "token burn per subagent (scout flat, no proposal): %r" % sub)
code = {p["target"] for p in props if p["kind"] == "code"}
ck(code == {"plugins/tierflow/bin/tf-arbiter", "plugins/tierflow/agents", "plugins/tierflow/skills/human-voice/SKILL.md"},
   "code targets: %r" % code)
mnt = [p for p in props if p["kind"] == "maintenance"][0]
ck("tf-shadow record" in json.dumps(mnt["change"]), "recorder requested as a maintenance proposal, not run")
ck(not os.path.exists(os.path.join(st, "registry", "recorded")), "the recorder did not run")
blob = json.dumps(props)
ck("0.8317" not in blob and "score" not in blob.replace("expected_metric", "") and "scores/" not in blob and "grader" not in blob,
   "Goodhart: no score, grader path or recorded answer in any proposal")
ck(wkl.analyze({}, ctx) == props, "weekly analyze() is deterministic")
ck([p["kind"] for p in wkl.analyze({}, {"now": SUN_AM, "state_dir": fresh("weekly-quiet"), "repo": ""})] == ["maintenance"],
   "quiet week: only the recorder request")
ck(wkl.analyze(None, None) == [], "bad ctx: no raise")

# ===== 5. weekly through the real tf-improve: protected target dropped with a tf.study event =====
st = fresh("weekly-real")
os.environ["TF_IMPROVE_BUILD_CMD"] = "python3 " + os.path.join(W, "stub_builder.py")
wr(os.path.join(st, "improve", "improve.json"), json.dumps({"enabled": "on", "repo": R2, "daily_tokens": 300000,
                                                           "per_build_tokens": 150000, "max_builds_day": 2, "max_open": 3,
                                                           "daily_at": "23:00", "weekly_at": "10:00"}))
for role in ("builder", "switch-helper"):
    seed_ledger(st, SUN_AM, role, 9, 6, 1000, result="pass")
    seed_ledger(st, SUN_AM, role, 1, 6, 2000, result="pass")
imp2 = load("tf-improve")
imp2.tick(None, SUN_AM)
drops = [e for e in ev.read() if e.get("event") == "tf.study" and e.get("verdict") == "dropped"]
ck(len(drops) >= 1, "tf-improve dropped the protected (switch) subagent target with a tf.study event: %d" % len(drops))
q = [x["target"] for x in imp2.queue_all()]
ck("registry:switch-helper" not in q and "registry:builder" in q, "only the safe subagent proposal was queued: %r" % q)
ck(os.path.isfile(os.path.join(st, "improve", "staged", [x["id"] for x in imp2.queue_all() if x["target"] == "registry:builder"][0] + ".json")),
   "subagent proposal staged, not applied")
ck(not os.path.exists(os.path.join(st, "tuning", "params.json")), "tuning/params.json never written by the analyzers")
del os.environ["TF_IMPROVE_BUILD_CMD"]

print("v112-study: %d checks passed" % N[0])
