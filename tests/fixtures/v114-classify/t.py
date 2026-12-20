#!/usr/bin/env python3
"""v114 clash classifier checks. argv: repo_root work_dir. Env TF_STATE and HOME are set by the caller."""
import importlib.machinery
import importlib.util
import json
import os
import subprocess
import sys
import time

D, W = sys.argv[1], sys.argv[2]
BIN = os.path.join(D, "plugins/tierflow/bin/tf-classify")
JOBS = os.path.join(D, "plugins/tierflow/units/jobs.json")
FX = os.path.join(D, "tests/fixtures/v114-classify")
STATE = os.environ["TF_STATE"]
n = 0


def check(cond, msg):
    global n
    if not cond:
        print("FAIL: " + msg)
        sys.exit(1)
    n += 1


if not os.path.isfile(BIN):
    print("FAIL: tf-classify missing")
    sys.exit(1)
os.makedirs(os.path.join(STATE, "watch"), exist_ok=True)
LINK = os.path.join(W, "link")
if not os.path.islink(LINK):
    os.symlink(STATE, LINK)
WD = os.path.join(W, "wd")
os.makedirs(WD, exist_ok=True)
REPS = {"@STATE@": STATE, "@LINK@": LINK, "@W@": WD}

loader = importlib.machinery.SourceFileLoader("tfclassify", BIN)
spec = importlib.util.spec_from_loader("tfclassify", loader)
mod = importlib.util.module_from_spec(spec)
loader.exec_module(mod)


def fx(name):
    t = open(os.path.join(FX, name + ".json")).read()
    for k, v in REPS.items():
        t = t.replace(k, v)
    return json.loads(t)


def pick(cl, kind=None, a=None, b=None, exact=None):
    out = []
    for c in cl:
        if kind is not None and c["kind"] != kind:
            continue
        if a is not None and c["a"]["name"] != a:
            continue
        if b is not None and c["b"]["name"] != b:
            continue
        if exact is not None and c["exact"] is not exact:
            continue
        out.append(c)
    return out


def shape(c):
    for k in ("id", "kind", "a", "b", "evidence", "exact", "confidence", "rule"):
        check(k in c, "clash field " + k)
    check(isinstance(c["exact"], bool), "exact is bool")
    check(len(c["evidence"]) >= 2, "evidence has both sides: " + c["rule"])
    for e in c["evidence"]:
        check("source" in e and "line_or_value" in e, "evidence entry shape")
    check(isinstance(c["rule"], str) and c["rule"], "rule text")


# ---- jobs.json
J = json.load(open(JOBS))
jobs = {j["name"]: j for j in J["jobs"]}
want = ["tf-watch", "tf-watch-guard", "tf-watch-flake", "tf-supervisor", "tf-events", "tf-stop", "tf-tune",
        "tf-budget", "tf-setup", "tf-doctor", "tf-arbiter", "tf-ladder", "tf-switch", "tf-improve"]
check(sorted(jobs) == sorted(want), "jobs.json lists the 14 jobs: " + str(sorted(jobs)))
TAGS = {"test-watch", "kill-switch", "event-log", "status-line", "flake-rerun", "stall-guard", "budget", "perms",
        "code-index", "self-improve", "tuning", "decision-log", "worktree-run"}
for name, j in jobs.items():
    check(j["tags"] and set(j["tags"]) <= TAGS, name + " tags valid")
    check(isinstance(j["triggers"], list) and j["triggers"], name + " has triggers")
    check(bool(j.get("planned")) == (name in ("tf-switch", "tf-improve")), name + " planned flag")
    if not j.get("planned"):
        check(os.path.isfile(os.path.join(D, "plugins/tierflow", j["file"])), name + " file exists: " + j["file"])
check(set().union(*[set(j["tags"]) for j in jobs.values()]) == TAGS, "every tag owned by a job")

# ---- clean fixture: zero clashes
c = fx("clean")
check(mod.classify(c["items"], None) == [], "clean fixture gives zero clashes")
check(mod.classify([], None) == [], "empty input")

# ---- kind 1 exact
c = fx("k1")
cl = mod.classify(c["items"], None)
for x in cl:
    shape(x)
hit = pick(cl, 1, "autotest-hook", "tf-watch")
check(len(hit) == 1 and hit[0]["exact"] is True, "kind 1 exact: same job + same event and matcher")
check("event" in hit[0]["rule"] and "matcher" in hit[0]["rule"], "kind 1 rule names event+matcher: " + hit[0]["rule"])
check(any("test-watch" in str(e["line_or_value"]) for e in hit[0]["evidence"]), "kind 1 evidence names the job tag")
hit = pick(cl, 1, "my-statusline", "tf-events")
check(len(hit) == 1 and hit[0]["exact"] is True and "statusLine" in hit[0]["rule"], "kind 1 exact: statusLine slot")
check(mod.classify(c["items"], None) == cl, "stable output")

# ---- kind 1 near misses: advice only
c = fx("k1near")
cl = mod.classify(c["items"], c["tierflow"])
check(pick(cl, exact=True) == [], "near-miss fixtures never exact")
check(pick(cl, a="fmt") == [] and pick(cl, a="watch") == [], "other-job hook and 'watch' skill: no clash")
x = pick(cl, 1, "mine-test-watch", "tf-watch-off")
check(len(x) == 1 and x[0]["confidence"] <= 0.5, "failing tierflow equivalent gives advice")
check(any(("failing" in str(e["line_or_value"])) for e in x[0]["evidence"]), "advice says tierflow side is failing")
check(len(pick(cl, 1, "nightly-tests", "tf-watch-cron")) == 1, "same job, other trigger: advice")
check(pick(cl, a="unk1", exact=True) == [], "unknown trigger never matches")
# planned job never exact
plan = [{"name": "tf-improve", "planned": True, "tags": ["self-improve"], "triggers": [{"type": "schedule", "value": "0 23 * * *"}]}]
it = [{"id": "p1", "kind": "cron", "name": "improver", "scope": "user", "source": "crontab", "does": "self-improving agent loop",
       "touches": {}, "triggers": [{"type": "schedule", "value": "0 23 * * *"}]}]
cl = mod.classify(it, plan)
check(len(cl) == 1 and cl[0]["exact"] is False, "planned job: advice only")
check(len(mod.classify(it, json.load(open(JOBS))["jobs"])) >= 1 and
      all(x["exact"] is False for x in mod.classify(it, None)), "real jobs.json: planned tf-improve never exact")
# item with scope tierflow is not a clash with itself
check(mod.classify(fx("clean")["items"][-1:], None) == [], "tierflow-scope item ignored")

# ---- kind 2 opposite rules
c = fx("k2")
cl = mod.classify(c["items"], None)
k2 = pick(cl, 2)
check(sorted(x["a"]["name"] for x in k2) == ["CLAUDE.md:5", "CLAUDE.md:6", "allow-force"], "kind 2 set: " + str([x["a"]["name"] for x in k2]))
for x in k2:
    shape(x)
    check(x["exact"] is False, "kind 2 is always advice")
check("opposite" in k2[0]["rule"], "kind 2 rule text")
check(any("force" in str(e["line_or_value"]) for x in pick(cl, 2, "allow-force") for e in x["evidence"]), "kind 2 evidence shows the line")
check(pick(cl, a="CLAUDE.md:7") == [] and pick(cl, a="CLAUDE.md:8") == [], "same-polarity rules do not clash")

# ---- kind 3 same file / lock / port / label / branch
c = fx("k3")
cl = mod.classify(c["items"], c["tierflow"])
k3 = pick(cl, 3)
for x in k3:
    shape(x)
by = {x["a"]["name"]: x for x in k3}
check(sorted(by) == ["brancher", "com.tierflow.watchd", "hb-touch", "lock-user", "portsrv"], "kind 3 set: " + str(sorted(by)))
for k, rule in (("hb-touch", "realpath"), ("lock-user", "lock"), ("portsrv", "port"), ("com.tierflow.watchd", "label"), ("brancher", "branch")):
    check(by[k]["exact"] is True and by[k]["b"]["name"] == "tf-a", k + " exact vs tf-a")
    check(rule in by[k]["rule"], k + " rule names " + rule + ": " + by[k]["rule"])
check(any(os.path.realpath(STATE) in str(e["line_or_value"]) or "heartbeat" in str(e["line_or_value"]) for e in by["hb-touch"]["evidence"]), "file evidence value")
check(pick(cl, a="near") == [] and pick(cl, a="rel") == [] and pick(cl, b="tf-b") == [], "near miss, relative path, unknown: no match")
cl = mod.classify(c["items"][4:5], None)
check(len(pick(cl, 3, "brancher", "tf-improve", exact=False)) == 1, "planned tf-improve branch: advice")
cl = mod.classify([c["items"][2]], None)
check(len(pick(cl, 3, "lock-user", "tf-watch", exact=True)) == 1, "real jobs: daemon.lock is tf-watch")

# ---- kind 4 watcher loop
c = fx("k4")
now = time.time()
cl = mod.classify(c["items"], c["tierflow"])
k4 = pick(cl, 4)
check(len(k4) == 1 and k4[0]["a"]["name"] == "mirror" and k4[0]["b"]["name"] == "tf-loopy", "kind 4 cycle found, one-way watcher not")
shape(k4[0])
check(k4[0]["exact"] is False, "no events: advice")


def seq(items):
    return [{"ts": now + t, "event": ev} if ev.startswith("tf.") else {"ts": now + t, "watcher": ev} for t, ev in items]


cl = mod.classify(c["items"], c["tierflow"], events=seq([(0, "tf.loopy"), (60, "mirror"), (120, "tf.loopy")]))
x = pick(cl, 4)[0]
check(x["exact"] is True and "alternat" in x["rule"], "alternating events confirm: " + x["rule"])
check(any(e["source"] == "events" for e in x["evidence"]), "events evidence")
cl = mod.classify(c["items"], c["tierflow"], events=seq([(0, "tf.loopy")]), bursts=[{"watcher": "mirror", "ts": now + 30}, {"watcher": "tf-loopy", "ts": now + 90}])
check(pick(cl, 4)[0]["exact"] is True, "mtime bursts confirm")
cl = mod.classify(c["items"], c["tierflow"], events=seq([(0, "tf.loopy"), (1800, "mirror"), (3600, "tf.loopy")]))
check(pick(cl, 4)[0]["exact"] is False, "events 30 min apart: advice")
cl = mod.classify(c["items"], c["tierflow"], events=seq([(0, "tf.loopy"), (60, "tf.loopy"), (120, "tf.loopy")]))
check(pick(cl, 4)[0]["exact"] is False, "one watcher only: advice")

# ---- CLI
clash_py = [sys.executable, BIN]
env = dict(os.environ)
r = subprocess.run(clash_py + ["run", "--json"], env=env, capture_output=True, text=True)
check(r.returncode == 3, "run without inventory: rc 3, got %d" % r.returncode)
r = subprocess.run(clash_py + ["bogus"], env=env, capture_output=True, text=True)
check(r.returncode == 6, "usage rc 6")
inv = os.path.join(STATE, "inventory")
os.makedirs(inv, exist_ok=True)
json.dump(fx("clean"), open(os.path.join(inv, "items.json"), "w"))
r = subprocess.run(clash_py + ["run", "--json"], env=env, capture_output=True, text=True)
check(r.returncode == 0 and json.loads(r.stdout)["clashes"] == [], "cli clean: zero clashes")
check(json.load(open(os.path.join(inv, "clashes.json")))["clashes"] == [], "clashes.json written")
check(not os.path.isdir(os.path.join(STATE, "events")) or "tf.clash" not in "".join(
    open(os.path.join(STATE, "events", f)).read() for f in os.listdir(os.path.join(STATE, "events"))), "no tf.clash event when clean")

loopx = {"id": "lx", "kind": "launchd", "name": "loopx", "scope": "user", "source": "x.plist", "does": "reacts to heartbeat",
         "touches": {"files": [os.path.join(STATE, "stop", "x")]}, "triggers": [{"type": "watchpath", "value": os.path.join(STATE, "watch", "heartbeat")}]}
items = fx("k2")["items"] + [loopx]
json.dump({"items": items}, open(os.path.join(inv, "items.json"), "w"))
ev = os.path.join(STATE, "events")
os.makedirs(ev, exist_ok=True)
t0 = time.time() - 200
day = time.strftime("%Y-%m-%d", time.localtime(t0))
with open(os.path.join(ev, day + ".jsonl"), "a") as f:
    for dt, rec in ((0, {"event": "tf.watch"}), (60, {"watcher": "loopx", "event": "x"}), (120, {"event": "tf.watch"})):
        rec.update({"ts": t0 + dt, "v": 1})
        f.write(json.dumps(rec) + "\n")
r = subprocess.run(clash_py + ["run", "--json"], env=env, capture_output=True, text=True)
check(r.returncode == 0, "cli run rc 0: " + r.stderr[:200])
out = json.loads(r.stdout)
check(len(pick(out["clashes"], 4, "loopx", "tf-watch", exact=True)) == 1, "cli: kind 4 confirmed from the event log")
check(len(pick(out["clashes"], 2)) == 3, "cli: kind 2 clashes")
saved = json.load(open(os.path.join(inv, "clashes.json")))
check(len(saved["clashes"]) == len(out["clashes"]), "clashes.json matches")


def clash_events():
    rows = []
    for fn in sorted(os.listdir(ev)):
        for line in open(os.path.join(ev, fn)):
            r = json.loads(line)
            if r.get("event") == "tf.clash":
                rows.append(r)
    return rows


rows = clash_events()
check(len(rows) == len(out["clashes"]) and len(rows) >= 4, "one tf.clash event per clash: %d" % len(rows))
for r in rows:
    for k, v in r.items():
        check("/" not in str(v) and ".." not in str(v), "tf.clash has no path in %s=%s" % (k, v))
    check(r.get("verdict") in ("exact", "advice") and r.get("clash_kind") in (1, 2, 3, 4), "tf.clash kind and exactness")
check("loopx" not in json.dumps(rows) and "force" not in json.dumps(rows), "tf.clash carries no names or text")
subprocess.run(clash_py + ["run", "--json"], env=env, capture_output=True, text=True)
check(len(clash_events()) == len(rows), "second run: no repeat events")
print("v114-classify: %d checks ok" % n)
