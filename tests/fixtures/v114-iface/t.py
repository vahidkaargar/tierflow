import importlib.machinery
import importlib.util
import json
import os
import re
import shutil
import subprocess
import sys

D, W = sys.argv[1], sys.argv[2]
SRC = os.path.join(D, "plugins", "tierflow")
n = [0]


def ck(cond, msg):
    if not cond:
        print("FAIL: " + msg)
        sys.exit(1)
    n[0] += 1


def load(path, name):
    ld = importlib.machinery.SourceFileLoader(name, path)
    sp = importlib.util.spec_from_loader(name, ld)
    mod = importlib.util.module_from_spec(sp)
    ld.exec_module(mod)
    return mod


def wr(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


def rd(path):
    with open(path) as f:
        return f.read()


def kit(name, bins=(), trees=(), files=()):
    root = os.path.join(W, "kit-" + name)
    os.makedirs(os.path.join(root, "bin"))
    for b in ("tf-iface", "tf_gate.py") + tuple(bins):
        if b == "tf_gate.py" and not os.path.isfile(os.path.join(SRC, "bin", b)):
            continue
        shutil.copy(os.path.join(SRC, "bin", b), os.path.join(root, "bin", b))
    for t in trees:
        shutil.copytree(os.path.join(SRC, t), os.path.join(root, t))
    for f in files:
        os.makedirs(os.path.dirname(os.path.join(root, f)), exist_ok=True)
        shutil.copy(os.path.join(SRC, f), os.path.join(root, f))
    return root


def iface(root):
    return load(os.path.join(root, "bin", "tf-iface"), "iface_" + os.path.basename(root))


# ---------- stub kit: no sibling modules at all ----------
before = set(os.listdir(os.environ["TF_STATE"]))
ks = kit("stub", files=("units/jobs.json",))
fs = iface(ks)
ck(set(os.listdir(os.environ["TF_STATE"])) == before, "import writes nothing")
for fn in ("switch_state", "log_decision", "voice", "covers", "verify"):
    ck(callable(getattr(fs, fn, None)), "I-function present: " + fn)

# I1 switch_state: no module -> "on" (= wait), unknown name -> "on"
ck(fs.switch_state("delete") == "on", "stub switch delete on")
ck(fs.switch_state("no-such-switch") == "on", "unknown switch on")
ck(fs.switch_state(None) == "on" and fs.switch_state(["x"]) == "on", "bad switch name on")
ck(fs.switch_problem(), "no switch module is reported as a problem")

# I1 log_decision stub: one JSON line per call in <repo>/.tierflow/decisions/log.jsonl, secrets masked
canary = "ghp_" + "A1b2C3d4E5f6G7h8I9j0K1l2M3n4O5p6Q7r8"
ck(fs.log_decision({"id": "d1", "question": "q", "why": "token " + canary}) is True, "log_decision true")
ck(fs.log_decision({"id": "d2", "verdict": "ok"}) is True, "log_decision second")
lp = os.path.join(os.environ["TF_REPO"], ".tierflow", "decisions", "log.jsonl")
lines = rd(lp).splitlines()
ck(len(lines) == 2, "two decision lines")
recs = [json.loads(x) for x in lines]
ck(recs[0]["id"] == "d1" and recs[1]["id"] == "d2" and "ts" in recs[0], "decision records valid, ts added")
ck(canary not in rd(lp), "secret masked in decision log")
ck(fs.log_decision("not a dict") is False and fs.log_decision(None) is False, "bad record refused, no raise")
ck(len(rd(lp).splitlines()) == 2, "bad record writes nothing")
blocked = os.path.join(W, "blocked-repo")
wr(blocked, "a file, not a folder")
old_repo = os.environ["TF_REPO"]
os.environ["TF_REPO"] = blocked
ck(fs.log_decision({"id": "d3"}) is False, "unwritable repo -> False, no raise")
os.environ["TF_REPO"] = old_repo

# I1 voice stub: <= 60 words, ids dropped, secrets masked, never empty
long_text = ("Tests pass for run 3f9a2b7c1d4e and commit 1a2b3c4d5e6f7a8b9c0d1e2f3a4b5c6d7e8f9a0b. "
             "Key " + canary + " in /Users/someone/secret/path. " + "word " * 120 + "Nothing needed.")
out = fs.voice(long_text)
ck(isinstance(out, str) and out.strip(), "voice stub gives text")
ck(len(out.split()) <= 62, "voice stub about 60 words, got %d" % len(out.split()))
ck(not re.search(r"\b[0-9a-f]{8,}\b", out), "voice stub drops ids: " + out)
ck(canary not in out and "/Users/someone" not in out, "voice stub drops secrets and home paths")
ck(fs.voice("Done. Nothing needed.") == "Done. Nothing needed.", "short clean text passes through")
ck(fs.voice("").strip() != "" and fs.voice(None).strip() != "", "empty input still gives a line")

# I2 covers stub reads units/jobs.json
c = fs.covers("test-watch")
ck(c and c["unit"] == "tf-watch" and set(c) == {"unit", "check_cmd"}, "covers test-watch: %r" % (c,))
ck(c["check_cmd"].startswith("launchctl list com.tierflow.watchd"), "labelled job uses launchctl check")
c2 = fs.covers("kill-switch")
ck(c2 and c2["unit"] == "tf-stop" and c2["check_cmd"].startswith("test -x ") and c2["check_cmd"].endswith("bin/tf-stop"),
   "unlabelled job uses test -x: %r" % (c2,))
ck(fs.covers("no-such-tag") is None and fs.covers(None) is None and fs.covers("") is None, "unknown tag -> None")
jf = os.path.join(W, "jobs-planned.json")
wr(jf, json.dumps({"v": 1, "jobs": [{"name": "p", "file": "bin/p", "tags": ["x-tag"], "planned": True},
                                    {"name": "s", "file": "bin/s", "tags": ["y-tag"]}, "junk", 7]}))
os.environ["TF_JOBS_FILE"] = jf
ck(fs.covers("x-tag") is None, "planned job never covers")
ck(fs.covers("y-tag")["unit"] == "s", "TF_JOBS_FILE honoured")
wr(jf, "{not json")
ck(fs.covers("y-tag") is None, "corrupt jobs file -> None, no raise")
del os.environ["TF_JOBS_FILE"]

# I2 verify: no tf-shadow -> fail closed, and the repo's own tests are NOT run as a stand-in
wt = os.path.join(W, "wt")
os.makedirs(os.path.join(wt, "tests"))
marker = os.path.join(W, "ran-tests")
wr(os.path.join(wt, "tests", "run.sh"), "#!/bin/bash\ntouch '%s'\nexit 0\n" % marker)
r = fs.verify({"id": "p-1", "kind": "code"}, wt)
ck(r["ok"] is False and r.get("reason"), "verify without tf-shadow fails closed: %r" % (r,))
ck(not os.path.exists(marker), "verify without tf-shadow runs nothing")

# status CLI
p = subprocess.run([sys.executable, "-I", os.path.join(ks, "bin", "tf-iface"), "status"], capture_output=True, text=True)
ck(p.returncode == 0, "status rc 0 (stub kit)")
for line in ("switch_state: stub", "log_decision: stub", "voice: stub", "covers: stub", "verify: closed"):
    ck(line in p.stdout, "status stub kit says [%s]: %r" % (line, p.stdout))

# ---------- fake tf-shadow: dispatch, strict result checks, fail closed ----------
FAKE = '''
import json, os
def verify(prop, worktree=None):
    with open(os.environ["FAKE_SHADOW_LOG"], "a") as f:
        f.write(json.dumps({"prop": prop, "wt": worktree}) + "\\n")
    mode = os.environ.get("FAKE_SHADOW_MODE", "pass")
    if mode == "raise":
        raise RuntimeError("boom")
    if mode == "garbage":
        return "yes"
    if mode == "truthy":
        return {"ok": "yes", "score": 1.0, "tokens": 1}
    if mode == "parked":
        return {"ok": False, "score": 0.0, "tokens": 0, "reason": "waiting for 3 recordings", "parked": True}
    if mode == "arbiter":
        return {"ok": True, "score": 1.0, "tokens": 1, "targets_arbiter": True}
    return {"ok": True, "score": 0.9, "tokens": 7, "reason": "", "sha": "abc"}
'''
kf = kit("fake")
wr(os.path.join(kf, "bin", "tf-shadow"), FAKE)
ff = iface(kf)
os.environ["FAKE_SHADOW_LOG"] = os.path.join(W, "shadow.log")
ck(ff.verify.__name__ == "verify", "verify present")
r = ff.verify({"id": "p-2", "kind": "numeric", "note": "x"}, wt)
ck(r["ok"] is True and r["score"] == 0.9 and r["tokens"] == 7, "verify passes through shadow pass: %r" % (r,))
call = json.loads(rd(os.environ["FAKE_SHADOW_LOG"]).splitlines()[-1])
ck(call["wt"] == wt and call["prop"]["id"] == "p-2" and call["prop"]["kind"] == "code", "shadow got id, kind code, worktree")
ff.verify({"id": "p-3", "kind": "skill", "candidate": "/x"}, wt)
call = json.loads(rd(os.environ["FAKE_SHADOW_LOG"]).splitlines()[-1])
ck(call["prop"]["kind"] == "skill", "known kind kept")
for mode in ("raise", "garbage", "truthy", "parked", "arbiter"):
    os.environ["FAKE_SHADOW_MODE"] = mode
    r = ff.verify({"id": "p-4", "kind": "code"}, wt)
    ck(r["ok"] is False and isinstance(r.get("reason"), str) and r["reason"], "verify fails closed on shadow mode " + mode + ": %r" % (r,))
del os.environ["FAKE_SHADOW_MODE"]
nlog = len(rd(os.environ["FAKE_SHADOW_LOG"]).splitlines())
for bad_prop, bad_wt, why in (({"id": "../x", "kind": "code"}, wt, "unsafe id"), ({"kind": "code"}, wt, "no id"),
                              ("str", wt, "not a dict"), ({"id": "p-5"}, os.path.join(W, "nope"), "no worktree"),
                              ({"id": "p-5"}, None, "worktree none")):
    r = ff.verify(bad_prop, bad_wt)
    ck(r["ok"] is False, "verify refuses " + why)
ck(len(rd(os.environ["FAKE_SHADOW_LOG"]).splitlines()) == nlog, "refused inputs never reach tf-shadow")

# test seam: TF_IFACE_SHADOW swaps the tf-shadow module, only with TF_TEST=1
alt = os.path.join(W, "alt-shadow.py")
wr(alt, FAKE)
os.environ["TF_IFACE_SHADOW"] = alt
r = fs.verify({"id": "p-7", "kind": "code"}, wt)
ck(r["ok"] is True and r["tokens"] == 7, "seam swaps tf-shadow: %r" % (r,))
os.environ["TF_TEST"] = "0"
r = fs.verify({"id": "p-7", "kind": "code"}, wt)
ck(r["ok"] is False, "seam ignored without TF_TEST=1")
os.environ["TF_TEST"] = "1"
del os.environ["TF_IFACE_SHADOW"]

# tf-shadow present but broken -> fail closed, no raise
kb = kit("brokenshadow")
wr(os.path.join(kb, "bin", "tf-shadow"), "def verify(:\n")
fb = iface(kb)
r = fb.verify({"id": "p-6", "kind": "code"}, wt)
ck(r["ok"] is False and "shadow" in r["reason"], "broken tf-shadow fails closed: %r" % (r,))
p = subprocess.run([sys.executable, "-I", os.path.join(kf, "bin", "tf-iface"), "status"], capture_output=True, text=True)
ck("verify: tf-shadow" in p.stdout, "status shows tf-shadow wired: %r" % p.stdout)

# ---------- real siblings: delegation ----------
kr = kit("real", bins=("tf-voice", "tf-registry", "tf-events", "tf-shadow"), trees=("hooks", "units"))
fr = iface(kr)
p = subprocess.run([sys.executable, "-I", os.path.join(kr, "bin", "tf-iface"), "status"], capture_output=True, text=True)
ck(p.returncode == 0, "status rc 0 (real kit)")
for line in ("switch_state: real", "voice: real", "covers: real", "verify: tf-shadow"):
    ck(line in p.stdout, "status real kit says [%s]: %r" % (line, p.stdout))

# I1 switch_state follows the 1.11 ledger, fails closed
core = load(os.path.join(kr, "hooks", "tf_switch_core.py"), "core_real")
ck(fr.switch_state("delete") == "on" and fr.switch_problem() is None, "default delete on, no problem")
core.set_switch("delete", "off", "owner")
ck(fr.switch_state("delete") == "off", "delete off after owner flips it")
ck(fr.switch_state("merge-main") == "on" and fr.switch_state("bogus") == "on", "others stay on")
led = os.path.join(os.environ["TF_STATE"], "switches", "ledger.jsonl")
with open(led, "a") as f:
    f.write("garbage line\n")
ck(fr.switch_state("delete") == "on", "broken ledger -> on (fail closed)")
ck(fr.switch_problem(), "broken ledger reported as a problem")
os.unlink(led)
shutil.rmtree(os.path.join(os.environ["TF_STATE"], "switches"))

# I2 covers parity with tf-registry
reg = load(os.path.join(kr, "bin", "tf-registry"), "reg_real")
for tag in ("test-watch", "kill-switch", "budget", "event-log", "tuning", "no-such-tag"):
    ck(fr.covers(tag) == reg.covers(tag), "covers parity for " + tag)

# I1 voice delegates to tf-voice (model seam), result has no raw ids
mdl = os.path.join(W, "model.py")
wr(mdl, "import sys\nsys.stdin.read()\nprint('Tests failed. Nothing needed.')\n")
os.environ["TF_VOICE_CLAUDE"] = "%s %s" % (sys.executable, mdl)
raw = "Tests failed at 0123456789abcdef0123456789abcdef01234567 in /Users/x/proj/tests/a.py line 4. Nothing needed."
v = fr.voice(raw)
ck(isinstance(v, str) and v.strip() and not re.search(r"[0-9a-f]{20,}", v) and "/Users/x" not in v, "real voice cleans raw: %r" % v)
ck(fr.voice("Tests pass. Nothing needed.") == "Tests pass. Nothing needed.", "real voice leaves plain text alone")
del os.environ["TF_VOICE_CLAUDE"]

# a broken sibling never breaks the layer: falls back to the stub
kv = kit("brokenvoice", files=("units/jobs.json",))
wr(os.path.join(kv, "bin", "tf-voice"), "def voice(:\n")
wr(os.path.join(kv, "bin", "tf-registry"), "raise SystemExit(3)\n")
fv = iface(kv)
ck(fv.voice("Done. Nothing needed.").strip() != "", "broken tf-voice -> stub")
ck(fv.covers("test-watch")["unit"] == "tf-watch", "broken tf-registry -> stub covers")

# ---------- I4 manifests ----------
SEMVER = re.compile(r"^\d+\.\d+\.\d+$")
vo = load(os.path.join(kr, "bin", "tf-voice"), "voice_gate")
for unit in ("tf-inventory", "tf-improve"):
    path = os.path.join(SRC, "units", unit + ".json")
    ck(os.path.isfile(path), unit + " manifest exists")
    m = json.load(open(path))
    ck(m["name"] == unit, unit + " name matches file")
    ck(isinstance(m["version"], str) and SEMVER.match(m["version"]), unit + " semver")
    ck(isinstance(m["capabilities"], list) and m["capabilities"] and all(isinstance(x, str) and x for x in m["capabilities"]),
       unit + " capabilities")
    nd = m["needs"]
    ck(isinstance(nd, dict) and isinstance(nd["units"], list) and isinstance(nd["secrets"], list), unit + " needs shape")
    ck(all(isinstance(x, str) and re.match(r"^[A-Z0-9_]{2,60}$", x) for x in nd["secrets"]), unit + " secrets are names only")
    b = m["budget"]
    ck(isinstance(b["tokens_day"], int) and isinstance(b["per_call"], int) and b["tokens_day"] >= b["per_call"] >= 0, unit + " budget")
    h = m["health"]
    ck(h["kind"] in ("heartbeat", "cmd") and isinstance(h["max_age_s"], int) and h["max_age_s"] > 0, unit + " health")
    ck(isinstance(h.get("cmd" if h["kind"] == "cmd" else "path"), str), unit + " health target")
    HUMAN = ("tf-improve", "tf-health")  # 1.14: both send owner lines through tf-voice (cross-tool assert 16)
    ck(m["human_facing"] is (unit in HUMAN), unit + " human_facing is " + str(unit in HUMAN))
    ck(isinstance(m["mindsets"], list) and m["mindsets"] and all(isinstance(x, str) for x in m["mindsets"]), unit + " mindsets")
    for ms in m["mindsets"]:
        ck(os.path.isfile(os.path.join(SRC, "skills", ms, "SKILL.md")), unit + " mindset skill exists: " + ms)
    ck(isinstance(m.get("owner_machine"), str) and m["owner_machine"], unit + " owner_machine")
    ck(set(m) <= {"name", "version", "capabilities", "needs", "budget", "health", "human_facing", "mindsets", "owner_machine",
                  "files", "service", "may_sleep", "description"}, unit + " no unknown keys")
    for fpath in m.get("files", []):
        ck(not os.path.isabs(fpath) and ".." not in fpath.split("/"), unit + " file path relative")
        ck(os.path.exists(os.path.join(SRC, fpath)), unit + " file exists: " + fpath)
    ck(not re.search(r"(ghp_|sk-|AKIA|password|secret=)", json.dumps(m)), unit + " holds no secret")
    if unit in HUMAN:
        continue
    try:
        vo.voice("Done. Nothing needed.", unit=unit)
        ck(False, unit + " must be refused by tf-voice (not human facing)")
    except vo.Refused:
        ck(True, "")
ck(json.load(open(os.path.join(SRC, "units", "tf-improve.json")))["budget"]["tokens_day"] == 300000, "improve budget matches improve.json default")

print("v114-iface: %d checks passed" % n[0])
