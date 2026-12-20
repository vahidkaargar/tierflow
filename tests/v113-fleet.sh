#!/usr/bin/env bash
# TierFlow 1.13 fleet routing checks (bin/tf-fleet). Fake ssh, rsync, tailscale and claude seams: no real host is
# contacted. Only the machine names hub, mac1 and laptop1 are used. Temp state, no network.
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"
[ -n "${TFT-}" ] || trap 'rm -rf "$W"' EXIT
export TF_TEST=1 TF_STATE="$W/state" HOME="$W/home" PYTHONDONTWRITEBYTECODE=1 CI=1
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$TF_STATE"; : > "$TF_STATE/.tf-test-marker"
[ -f "$D/plugins/tierflow/bin/tf-fleet" ] || { echo "FAIL: tf-fleet missing"; exit 1; }
python3 -I - "$D" "$W" <<'EOF2'
import json, os, re, subprocess, sys, time

D, W = sys.argv[1], sys.argv[2]
BIN = os.path.join(D, "plugins/tierflow/bin")
FIX = os.path.join(D, "tests/fixtures/v113/fleet")
FLEET = os.path.join(BIN, "tf-fleet")
state = os.path.join(W, "state")
LOG = os.path.join(W, "calls.log")
MLOG = os.path.join(W, "mission.log")
T0 = 1800000000
n = [0]


def ck(cond, msg):
    if not cond:
        print("FAIL: " + msg)
        sys.exit(1)
    n[0] += 1


def py(name):
    return "python3 -I " + os.path.join(FIX, name)


mission = os.path.join(W, "stub-mission")
with open(mission, "w") as f:
    f.write('#!/bin/sh\necho "$@" >> "%s"\nexit ${STUB_RC:-0}\n' % MLOG)
os.chmod(mission, 0o755)


def env(**kw):
    e = dict(os.environ)
    e.update({"TF_TEST": "1", "TF_STATE": state, "TF_FLEET_SSH": py("fake-ssh.py"), "TF_FLEET_TAILSCALE": py("fake-ts.py"),
              "TF_FLEET_CLAUDE": py("fake-claude.py"), "TF_FLEET_TIMEOUT": "2", "TF_FAKE_LOG": LOG,
              "TF_NOW": str(T0), "TF_MISSION_BIN": mission, "TF_TIERS": "duet", "TF_FAKE_FIXROOT": FIX})
    e.update(kw)
    return e


def T(args, inp=None, **kw):
    r = subprocess.run([sys.executable, "-I", FLEET] + args, input=inp, capture_output=True, text=True, env=env(**kw), timeout=60)
    return r.returncode, r.stdout + r.stderr


def lease(args, **kw):
    r = subprocess.run([sys.executable, "-I", os.path.join(BIN, "tf-lease")] + args, capture_output=True, text=True,
                       env=env(**kw), timeout=30)
    return r.returncode, r.stdout + r.stderr


def calls():
    try:
        return open(LOG).read().splitlines()
    except OSError:
        return []


def mlog():
    try:
        return open(MLOG).read().splitlines()
    except OSError:
        return []


def fleet_json():
    return json.load(open(os.path.join(state, "fleet.json")))


# ---- add / validation / list
for bad in (["add", "-oProxyCommand=x"], ["add", "a b"], ["add", "x:y"], ["add", "mac1", "--role", "boss"],
            ["add", "mac1", "--slots", "0"], ["add", "mac1", "--needs", "Bad Need"], ["add", "mac1", "--state", "../x"]):
    rc, out = T(bad)
    ck(rc == 6, "bad add %s rc 6, got %d %s" % (bad, rc, out))
ck(not os.path.exists(os.path.join(state, "fleet.json")), "bad adds write nothing")

# tailscale: without --yes nothing changes; phones are skipped
rc, out = T(["add", "--from-tailscale"])
ck(rc == 0 and "would add mac1" in out and "would add laptop1" in out and "phone1" not in out, "tailscale preview: " + out)
ck(not os.path.exists(os.path.join(state, "fleet.json")), "tailscale preview changes nothing")
rc, out = T(["add", "--from-tailscale", "--yes"])
ck(rc == 0 and sorted(m["alias"] for m in fleet_json()["machines"]) == ["laptop1", "mac1"], "tailscale --yes adds peers: " + out)

ck(T(["remove", "laptop1"])[0] == 0, "remove laptop1 (re-added below, so fleet order is hub, mac1, laptop1)")
ck(T(["add", "hub", "--role", "hub"])[0] == 0, "add hub")
ck(T(["add", "mac1", "--role", "worker", "--slots", "2", "--needs", "docker,gpu"])[0] == 0, "update mac1")
ck(T(["add", "laptop1", "--role", "laptop", "--needs", "docker"])[0] == 0, "add laptop1")
fl = fleet_json()
lap = [m for m in fl["machines"] if m["alias"] == "laptop1"][0]
ck(lap["may_sleep"] is True and lap["slots"] == 1, "laptop may sleep by default")
ck(T(["self", "nobody"])[0] == 3, "self must be a listed machine")
ck(T(["self", "hub"])[0] == 0 and fleet_json()["self"] == "hub", "self names this machine by alias")
rc, out = T(["list"])
ck("mac1 role=worker slots=2" in out and "laptop1 role=laptop" in out, "list text: " + out)
ck(T(["remove", "ghost"])[0] == 3, "remove unknown rc 3")

# ---- probe
rc, out = T(["probe"])
ck(rc == 0 and out.count(" ok") == 3, "probe all ok: " + out)
rc, out = T(["probe"], TF_FAKE_DOWN="laptop1")
ck(rc == 4 and "laptop1 asleep" in out, "sleeping laptop reads as asleep: " + out)
rc, out = T(["probe"], TF_FAKE_DOWN="mac1")
ck(rc == 4 and "mac1 fail" in out, "dead worker reads as fail: " + out)
t = time.time()
rc, out = T(["probe", "mac1"], TF_FAKE_HANG="mac1")
ck(rc == 4 and "mac1 fail rc=124" in out and time.time() - t < 20, "hung probe times out: " + out)
ck(all("BatchMode=yes" in c and "ConnectTimeout=8" in c for c in calls() if c.startswith("ssh")), "every ssh uses BatchMode and ConnectTimeout=8")
ck(not any("password" in c.lower() for c in calls()), "no password path")

# ---- pick: owner first, probe passes, free slots
rc, out = T(["pick", "--needs", "docker"])
ck(rc == 0 and out.strip() == "mac1", "pick: fleet order: " + out)
rc, out = T(["pick", "--needs", "docker", "--owner", "laptop1"])
ck(rc == 0 and out.strip() == "laptop1", "pick: owner machine first: " + out)
rc, out = T(["pick", "--needs", "docker", "--owner", "laptop1"], TF_FAKE_DOWN="laptop1")
ck(rc == 0 and out.strip() == "mac1", "pick: dead owner falls through: " + out)
rc, out = T(["pick", "--needs", "docker", "--owner", "mac1"], TF_FAKE_HANG="mac1")
ck(rc == 0 and out.strip() == "laptop1", "pick: probe timeout skips the machine: " + out)
rc, out = T(["pick", "--needs", "docker"], TF_FAKE_DOWN="mac1,laptop1")
ck(rc == 3, "pick: nothing alive rc 3")
ck(T(["pick", "--needs", "docker", "--role", "worker"])[1].strip() == "mac1", "pick: role filter")
ck(T(["pick", "--needs", "gpu", "--role", "laptop"])[0] == 3, "pick: needs filter")
ck(T(["pick", "--needs", "tpu"])[0] == 3, "pick: unmet need")
ck(T(["pick", "--role", "hub"])[1].strip() == "hub", "pick: hub only by role")

# ---- run: probe, lease, detached accept
env_file = os.path.join(W, "env.json")
r = subprocess.run([sys.executable, "-I", os.path.join(BIN, "tf-envelope"), "make", "--intent", "fix the thing", "--ref",
                    "src/a.py:10", "--out", env_file], capture_output=True, text=True)
ck(r.returncode == 0, "envelope made: " + r.stdout + r.stderr)
bad_env = os.path.join(W, "bad.json")
open(bad_env, "w").write('{"intent": 1}')
ck(T(["run", "mac1", "--job", "jx", "--", bad_env])[0] == 6, "invalid envelope not sent")
ck(T(["run", "ghost", "--job", "jx", "--", env_file])[0] == 3, "unknown machine rc 3")
ck(T(["run", "mac1", "--job", "bad job", "--", env_file])[0] == 6, "bad job name")

open(LOG, "w").close()
rc, out = T(["run", "mac1", "--job", "j-dead", "--", env_file], TF_FAKE_DOWN="mac1")
ck(rc == 4 and "no dispatch" in out, "dead machine: no dispatch: " + out)
ck(not any("accept" in c for c in calls()), "dead machine: no accept call")
ck("leases: 0" in lease(["status"])[1], "dead machine: no lease taken")
t = time.time()
rc, out = T(["run", "mac1", "--job", "j-hang", "--", env_file], TF_FAKE_HANG="mac1")
ck(rc == 4 and "no dispatch" in out and time.time() - t < 20, "probe timeout: no dispatch: " + out)
ck(not any("accept" in c for c in calls()) and "leases: 0" in lease(["status"])[1], "probe timeout: no lease, no accept")

open(LOG, "w").close()
if os.path.exists(LOG + ".stdin"):
    os.remove(LOG + ".stdin")
rc, out = T(["run", "mac1", "--job", "j1", "--mission", "M1", "--step", "S1", "--project", "pj", "--repo", "/work/repo",
             "--model", "sonnet", "--", env_file])
ck(rc == 0 and "dispatched" in out, "run ok: " + out)
acc = [c for c in calls() if "tf-fleet accept" in c]
ck(len(acc) == 1 and "--job j1" in acc[0] and "--repo /work/repo" in acc[0] and "--model sonnet" in acc[0], "accept call: %s" % acc)
ck(open(LOG + ".stdin").read() == open(env_file).read(), "envelope travels on stdin, not in argv")
ck("fleet/mac1/j1 owner=fleet:mac1" in lease(["status"])[1], "lease held for the run")
rc, out = T(["run", "mac1", "--job", "j1", "--", env_file])
ck(rc == 3, "same job twice: lease held rc 3: " + out)

# accept failure on the remote: the lease is given back
rc, out = T(["run", "mac1", "--job", "j-acc", "--", env_file], TF_FAKE_ACCEPT_RC="7")
ck(rc == 4 and "fleet/mac1/j-acc" not in lease(["status"])[1], "failed dispatch frees the lease: " + out)

# slots: laptop1 has one
ck(T(["run", "laptop1", "--job", "l1", "--", env_file])[0] == 0, "laptop1 takes one job")
rc, out = T(["run", "laptop1", "--job", "l2", "--", env_file])
ck(rc == 3 and "no free slot" in out, "no second job on a one-slot machine: " + out)

# ---- tick: silent 15 minutes -> release + re-queue once
ck(T(["tick"], TF_NOW=str(T0 + 899))[1].strip() == "", "tick before 15 min: nothing")
ck("fleet/mac1/j1" in lease(["status"])[1], "lease still held at 899 s")
rc, out = T(["tick"], TF_NOW=str(T0 + 900))
ck("released fleet/mac1/j1" in out and "requeued fleet/mac1/j1" in out, "tick at 900 s: " + out)
ck(mlog() == ["step S1 todo --note silent 15 min on %s; released --project pj" % __import__("hashlib").sha256(b"mac1").hexdigest()[:12]],
   "mission step put back once: %s" % mlog())
ck("fleet/mac1/j1" not in lease(["status"])[1], "lease gone")
ck(T(["tick"], TF_NOW=str(T0 + 5000))[1].strip().count("fleet/mac1/j1") == 0, "second tick: nothing for j1")
lease(["tick"], TF_NOW=str(T0 + 99999))
ck(len([x for x in mlog() if x.startswith("step S1")]) == 1, "tf-lease tick does not re-queue it again")
T(["tick"], TF_NOW=str(T0 + 99999))  # laptop job: no step, only released
ck("fleet/laptop1/l1" not in lease(["status"])[1], "step-less run is released too")

# a machine that is still sending events is not silent
os.environ["TF_NOW"] = str(T0 + 100000)
ck(T(["run", "mac1", "--job", "j-live", "--mission", "M1", "--step", "S2", "--", env_file], TF_NOW=str(T0 + 100000))[0] == 0, "run j-live")
import hashlib
h = hashlib.sha256(b"mac1").hexdigest()[:12]
os.makedirs(os.path.join(state, "fleet", h, "events"), exist_ok=True)
open(os.path.join(state, "fleet", h, "events", "2026-12-20.jsonl"), "w").write(json.dumps({"ts": T0 + 100500, "v": 1}) + "\n")
ck(T(["tick"], TF_NOW=str(T0 + 100900))[1].strip() == "", "events at +500 keep the run alive at +900")
ck("requeued fleet/mac1/j-live" in T(["tick"], TF_NOW=str(T0 + 101400))[1], "silent 15 min after the last event: re-queued")
# a failing mission call is retried, not lost and not doubled
ck(T(["run", "mac1", "--job", "j-retry", "--mission", "M1", "--step", "S3", "--", env_file], TF_NOW=str(T0 + 200000))[0] == 0, "run j-retry")
rc, out = T(["tick"], TF_NOW=str(T0 + 201000), STUB_RC="1")
ck("released fleet/mac1/j-retry" in out and "requeue failed" in out, "requeue failure reported: " + out)
rc, out = T(["tick"], TF_NOW=str(T0 + 201100))
ck("requeued fleet/mac1/j-retry" in out and "released" not in out, "retry only re-queues: " + out)
ck(T(["tick"], TF_NOW=str(T0 + 201200))[1].strip() == "", "then quiet")

# ---- failed checks: one tier up per failure, capped at opus
models = []
for i in range(4):
    rc, out = T(["route", "job-r", "fix login bug"])
    m = re.search(r"model=(\w+)", out)
    models.append(m.group(1) if m else out)
    T(["checkfail", "job-r"])
ck(models == ["sonnet", "opus", "opus", "opus"], "tier goes up after a failed check, capped at opus: %s" % models)
ck(T(["checkfail", "other"])[1].strip() == "1", "fail counts are per job")
ck("model=sonnet" in T(["route", "fresh-job", "fix login bug"])[1], "a fresh job starts at its own tier")

# ---- research pickup: one backlog item per line, once
research = os.path.join(FIX, "research.jsonl")
open(MLOG, "w").close()
rc, out = T(["research-tick", "--file", research], STUB_RC="1")
ck("failed" in out and not os.path.exists(os.path.join(state, "fleet", "research-done.json")), "failed backlog call is not marked done: " + out)
open(MLOG, "w").close()
rc, out = T(["research-tick", "--file", research])
ck("added: 2" in out, "two valid lines: " + out)
ck(len(mlog()) == 2 and mlog()[0].startswith("backlog compare queue designs --owner research --prio P3 --next read the finding"),
   "backlog items: %s" % mlog())
rc, out = T(["research-tick", "--file", research])
ck("added: 0" in out and len(mlog()) == 2, "second run adds nothing: " + out)

# ---- accept (remote side)
repo = os.path.join(W, "repo")
os.makedirs(repo)
rc, out = T(["accept", "--job", "a1", "--repo", repo, "--model", "sonnet"], inp=open(env_file).read())
ck(rc == 0 and out.startswith("accepted a1 pid"), "accept: " + out)
for _ in range(50):
    cl = [c for c in calls() if c.startswith("claude ")]
    if cl:
        break
    time.sleep(0.1)
ck(cl and ("cwd=" + os.path.realpath(repo)) in cl[-1] and "'-p'" in cl[-1] and "'--model', 'sonnet'" in cl[-1]
   and "fix the thing" in cl[-1], "worker started with claude -p in the checkout: %s" % cl)
ck(T(["accept", "--job", "a2", "--repo", repo], inp='{"intent": 1}')[0] == 4, "accept refuses a bad envelope")
ck(T(["accept", "--job", "a3", "--repo", os.path.join(W, "none")], inp=open(env_file).read())[0] == 4, "accept refuses a missing checkout")
ck(T(["accept", "--job", "../a4", "--repo", repo], inp=open(env_file).read())[0] == 6, "accept refuses a path-like job")

# ---- repo hygiene: no sockets, no real names, no addresses
SRC = [os.path.join(BIN, "tf-fleet"), os.path.join(BIN, "tf-collect"), os.path.join(D, "tests/v113-fleet.sh"),
       os.path.join(D, "tests/v113-collect.sh")]
for root, _, names in os.walk(FIX):
    SRC += [os.path.join(root, x) for x in names]
for p in SRC[:2]:
    txt = open(p).read()
    ck(not re.search(r"bind|listen|socketserver|http\.server", txt, re.I), "no socket code in " + os.path.basename(p))
for p in SRC:
    if not os.path.exists(p):
        continue
    txt = open(p).read()
    ck(not re.search(r"\b\d{1,3}\.\d{1,3}\.\d{1,3}\.\d{1,3}\b", txt), "no IP address in " + os.path.basename(p))
    ck(not re.search(r"[a-z0-9-]+\.(?:ts\.net|local|lan|internal|home)\b", txt), "no host name in " + os.path.basename(p))
fx = open(os.path.join(FIX, "tailscale.json")).read()
ck(set(re.findall(r'"HostName": ?"([^"]+)"', fx)) <= {"hub", "mac1", "laptop1", "phone1"}, "fixture names are the test names")
ck(not os.path.exists(os.path.join(os.environ["HOME"], ".ssh")), "no ssh config touched")

print("v113-fleet: %d checks passed" % n[0])
EOF2
