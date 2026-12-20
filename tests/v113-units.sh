#!/usr/bin/env bash
# TierFlow 1.13 unit manifests and supervisor checks (bin/tf-units, units/*.json).
# Temp plugin copy, temp state, fake restart seam: no real systemctl or launchctl, no network, no claude CLI.
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"
[ -n "${TFT-}" ] || trap 'rm -rf "$W"' EXIT
export TF_TEST=1 TF_STATE="$W/state" HOME="$W/home" PYTHONDONTWRITEBYTECODE=1 CI=1
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$TF_STATE"
: > "$TF_STATE/.tf-test-marker"  # tf_gate: seams need the marker on throwaway state
[ -f "$D/plugins/tierflow/bin/tf-units" ] || { echo "FAIL: tf-units missing"; exit 1; }
python3 -I - "$D" "$W" <<'EOF2'
import json, os, re, shutil, subprocess, sys, hashlib

D, W = sys.argv[1], sys.argv[2]
SRC = os.path.join(D, "plugins/tierflow")
TOOL = os.path.join(SRC, "bin/tf-units")
n = [0]


def ck(cond, msg):
    if not cond:
        print("FAIL: " + msg)
        sys.exit(1)
    n[0] += 1


def sha(p):
    return hashlib.sha256(open(p, "rb").read()).hexdigest()


def put(path, text, mode=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    if mode:
        os.chmod(path, mode)


def jl(path):
    try:
        return [json.loads(x) for x in open(path) if x.strip()]
    except OSError:
        return []


# ---- sandbox plugin: copy of tf-units + stub neighbours; the real units/ for the shipped-manifest checks
SB = os.path.join(W, "plug")
state = os.path.join(W, "state")
os.makedirs(os.path.join(SB, "bin"))
shutil.copy(TOOL, os.path.join(SB, "bin/tf-units"))
os.chmod(os.path.join(SB, "bin/tf-units"), 0o755)
if os.path.isfile(os.path.join(SRC, "bin/tf_gate.py")):  # the copy loads the gate from its own bin/
    shutil.copy(os.path.join(SRC, "bin/tf_gate.py"), os.path.join(SB, "bin/tf_gate.py"))
UD =os.path.join(SB, "units")
os.makedirs(UD)
RUN = os.path.join(W, "restarts.log")
CLOCK = [1000000.0]


def env(**kw):
    os.makedirs(state, exist_ok=True)
    open(os.path.join(state, ".tf-test-marker"), "a").close()  # tf_gate: seams need the marker (rmtree(state) removes it)
    e = dict(os.environ)
    e.update({"TF_TEST": "1", "TF_STATE": state, "TF_UNITS_DIR": UD, "TF_UNITS_ROOT": SB,
              "TF_UNITS_BIN": os.path.join(SB, "bin"), "TF_WATCH_NOW": str(CLOCK[0]), "TF_WATCH_SVC_OS": "linux",
              "TF_WATCH_SVC_ROOT": os.path.join(W, "svcroot"), "TF_WATCH_SVC_RUN": RUN, "TF_UNITS_MACHINE": "mac1"})
    e.update(kw)
    return e


def tu(*args, tool=None, **kw):
    r = subprocess.run([sys.executable, "-I", tool or os.path.join(SB, "bin/tf-units")] + list(args), env=env(**kw),
                       capture_output=True, text=True, timeout=60)
    return r.returncode, r.stdout, r.stderr


def manifest(name, **over):
    m = {"name": name, "version": "1.13.0", "capabilities": ["x.run"], "needs": {"units": [], "secrets": []},
         "budget": {"tokens_day": 0, "per_call": 0}, "health": {"kind": "cmd", "cmd": "tf-ok", "max_age_s": 60},
         "human_facing": False, "mindsets": ["decisions"], "owner_machine": "any", "files": [], "service": None}
    m.update(over)
    return m


def write_manifest(m, fname=None):
    put(os.path.join(UD, (fname or m["name"]) + ".json"), json.dumps(m))


def install_svc(unit):
    put(os.path.join(W, "svcroot/.config/systemd/user", unit + ".service"), "[Service]\n")


put(os.path.join(SB, "bin/tf-ok"), "#!/bin/sh\nexit 0\n", 0o755)
put(os.path.join(SB, "bin/tf-bad"), "#!/bin/sh\nexit 1\n", 0o755)
put(os.path.join(SB, "bin/tf-four"), "#!/bin/sh\nexit 4\n", 0o755)

# ---- shipped manifests ----
NAMES = ["tf-watchd", "tf-supervisor", "tf-arbiter", "tf-arbiter-mcp", "tf-pulse", "tf-switch", "tf-fable", "tf-voice",
         "tf-shadow", "tf-collect", "tf-health", "tf-wallet"]
SEMVER = re.compile(r"^\d+\.\d+\.\d+$")
for nm in NAMES + ["tf-inventory", "tf-improve"]:
    ck(os.path.isfile(os.path.join(SRC, "units", nm + ".json")), nm + " manifest shipped")
rc, out, err = tu("validate", "--json", TF_UNITS_DIR=os.path.join(SRC, "units"), TF_UNITS_ROOT=SRC)
ck(rc == 0, "shipped manifests (12 new + 1.14 inventory/improve unchanged) validate: " + out + err)
res = json.loads(out)
ck(sorted(u["name"] for u in res["units"]) == sorted(NAMES + ["tf-inventory", "tf-improve"]), "jobs.json is not a manifest")
ck(res["invalid"] == [], "no invalid manifest")
for nm in NAMES:
    m = json.load(open(os.path.join(SRC, "units", nm + ".json")))
    ck(m["name"] == nm and SEMVER.match(m["version"]), nm + " name and semver")
    ck(isinstance(m["mindsets"], list) and m["mindsets"], nm + " lists mindsets")
    for ms in m["mindsets"]:
        ck(os.path.isfile(os.path.join(SRC, "skills", ms, "SKILL.md")), nm + " mindset skill exists: " + ms)
    ck(all(re.match(r"^[A-Z0-9_]{2,60}$", s) for s in m["needs"]["secrets"]), nm + " secrets are names only")
    ck(not re.search(r"(ghp_|sk-|AKIA|password|secret=)", json.dumps(m)), nm + " holds no secret")
    ck(m["human_facing"] in (True, False), nm + " human_facing is a bool")
for nm in ("tf-pulse", "tf-switch", "tf-fable"):
    m = json.load(open(os.path.join(SRC, "units", nm + ".json")))
    ck(any(f.startswith("hooks/") for f in m["files"]) and m["service"] is None, nm + " is a hook unit without a service")
ck(json.load(open(os.path.join(SRC, "units/tf-arbiter.json")))["health"]["cmd"].startswith("tf-units probe-arbiter"),
   "arbiter health = rules-only handoff probe")

# ---- schema: each required field, and bad shapes ----
for field in ("name", "version", "capabilities", "needs", "budget", "health", "human_facing", "mindsets"):
    m = manifest("tf-a")
    del m[field]
    write_manifest(m, "tf-a")
    rc, out, _ = tu("validate", "--json")
    ck(rc == 4 and field in out, "missing %s is invalid" % field)
    os.remove(os.path.join(UD, "tf-a.json"))
bad = {
    "version": "1.13", "capabilities": [], "mindsets": [],
    "needs": {"units": [], "secrets": ["lower_case"]}, "budget": {"tokens_day": 1, "per_call": 5},
    "health": {"kind": "ping", "cmd": "x", "max_age_s": 5}, "human_facing": "yes", "bogus": 1,
    "files": ["../x"], "owner_machine": "",
}
for k, v in bad.items():
    write_manifest(manifest("tf-a", **{k: v}))
    rc, out, _ = tu("validate", "--json")
    ck(rc == 4, "bad %s is invalid" % k)
    os.remove(os.path.join(UD, "tf-a.json"))
write_manifest(manifest("tf-a", files=["/etc/passwd"]))
ck(tu("validate")[0] == 4, "absolute file path is invalid")
os.remove(os.path.join(UD, "tf-a.json"))
write_manifest(manifest("tf-a", health={"kind": "heartbeat", "path": "$TF_STATE/h", "max_age_s": 60}, mindsets=["decisions"]))
ck(tu("validate")[0] == 0, "heartbeat health valid")
os.remove(os.path.join(UD, "tf-a.json"))
put(os.path.join(UD, "tf-wrongname.json"), json.dumps(manifest("tf-other")))
ck(tu("validate")[0] == 4, "name must match file name")
os.remove(os.path.join(UD, "tf-wrongname.json"))

# ---- corrupt manifest does not stop the others; shows as problem; missing mindsets shows as problem ----
write_manifest(manifest("tf-good"))
put(os.path.join(UD, "tf-corrupt.json"), "{not json")
m = manifest("tf-nomind")
del m["mindsets"]
write_manifest(m)
put(os.path.join(UD, "jobs.json"), '{"v":1,"jobs":[]}')
rc, out, _ = tu("list", "--json")
lst = json.loads(out)
ck([u["name"] for u in lst["units"]] == ["tf-good"], "list shows only valid units")
ck(sorted(lst["invalid"]) == ["tf-corrupt", "tf-nomind"], "list names invalid ones")
rc, out, _ = tu("check-all", "--json")
res = json.loads(out)
ck(rc == 4, "invalid manifest is a problem (rc 4)")
by = {u["name"]: u for u in res["units"]}
ck(by["tf-good"]["status"] == "ok", "good unit still checked next to a corrupt one")
ck(any("tf-corrupt" in p for p in res["problems"]) and any("tf-nomind" in p and "mindsets" in p for p in res["problems"]),
   "problem lines name corrupt and mindset-less manifests")
rc, out, _ = tu("show", "tf-good")
ck(rc == 0 and "tf-good" in out and tu("show", "tf-nope")[0] == 3, "show: found rc 0, missing rc 3")
ck(json.loads(tu("show", "tf-good", "--json")[1])["version"] == "1.13.0", "show --json")
ck(tu("bogus")[0] == 6, "usage rc 6")
for f in ("tf-corrupt", "tf-nomind", "tf-good"):
    os.remove(os.path.join(UD, f + ".json"))
os.remove(os.path.join(UD, "jobs.json"))

# ---- health: heartbeat, cmd, ok_rc, owner elsewhere ----
write_manifest(manifest("tf-hb", health={"kind": "heartbeat", "path": "$TF_STATE/hb/beat", "max_age_s": 100}))
write_manifest(manifest("tf-c-ok", health={"kind": "cmd", "cmd": "tf-ok", "max_age_s": 60}))
write_manifest(manifest("tf-c-four", health={"kind": "cmd", "cmd": "tf-four", "max_age_s": 60}, ok_rc=[0, 4]))
write_manifest(manifest("tf-c-bad", health={"kind": "cmd", "cmd": "tf-bad", "max_age_s": 60}))
write_manifest(manifest("tf-else", owner_machine="hub", health={"kind": "cmd", "cmd": "tf-bad", "max_age_s": 60}))
put(os.path.join(state, "hb/beat"), json.dumps({"ts": CLOCK[0] - 50}))
rc, out, _ = tu("check-all", "--json")
by = {u["name"]: u for u in json.loads(out)["units"]}
ck(by["tf-hb"]["status"] == "ok", "fresh heartbeat ok")
ck(by["tf-c-ok"]["status"] == "ok" and by["tf-c-four"]["status"] == "ok", "cmd rc 0 and ok_rc 4 ok")
ck(by["tf-c-bad"]["status"] == "unhealthy" and by["tf-else"]["status"] == "elsewhere", "bad cmd unhealthy; other owner skipped")
ck(rc == 4, "unhealthy unit without service is a problem")
CLOCK[0] += 500
rc, out, _ = tu("check-all", "--json")
by = {u["name"]: u for u in json.loads(out)["units"]}
ck(by["tf-hb"]["status"] == "unhealthy", "stale heartbeat unhealthy")
ck(not os.path.exists(RUN), "units without a service are never restarted")
for f in os.listdir(UD):
    os.remove(os.path.join(UD, f))

# ---- restart: logged command, not-installed, give up after 3 per hour ----
shutil.rmtree(state, ignore_errors=True)
write_manifest(manifest("tf-svc", service={"linux": "tf-svc", "darwin": "com.tierflow.svc"},
                        health={"kind": "cmd", "cmd": "tf-bad", "max_age_s": 60}))
rc, out, _ = tu("check-all", "--json")
ck(json.loads(out)["units"][0]["status"] == "not-installed" and rc == 0 and not os.path.exists(RUN),
   "service not installed: not a problem, no restart")
install_svc("tf-svc")
rc, out, _ = tu("check-all", "--json")
ck(json.loads(out)["units"][0]["status"] == "restarted", "unhealthy installed unit restarted")
ck(open(RUN).read().strip() == "systemctl --user restart tf-svc", "linux restart command recorded: " + open(RUN).read())
inc = os.path.join(state, "units/incidents.jsonl")
ck(jl(inc)[0]["kind"] == "unit-restart" and jl(inc)[0]["unit"] == "tf-svc" and "restart tf-svc" in jl(inc)[0]["cmd"],
   "restart incident row")
for _ in range(2):
    CLOCK[0] += 300
    tu("check-all", "--json")
ck(len(open(RUN).read().splitlines()) == 3, "three restarts")
CLOCK[0] += 300
rc, out, _ = tu("check-all", "--json")
res = json.loads(out)
ck(rc == 4 and res["units"][0]["status"] == "gave-up" and len(open(RUN).read().splitlines()) == 3, "gives up: no 4th restart, rc 4")
ck(len([r for r in jl(inc) if r["kind"] == "unit-gave-up"]) == 1, "one gave-up row")
CLOCK[0] += 300
tu("check-all", "--json")
ck(len([r for r in jl(inc) if r["kind"] == "unit-gave-up"]) == 1, "gave-up row once per hour")
CLOCK[0] += 3700
tu("check-all", "--json")
ck(len(open(RUN).read().splitlines()) == 4, "restarts again after the hour")
# darwin command
os.remove(RUN)
shutil.rmtree(state, ignore_errors=True)
put(os.path.join(W, "svcroot/Library/LaunchAgents/com.tierflow.svc.plist"), "<plist/>")
tu("check-all", "--json", TF_WATCH_SVC_OS="darwin")
ck(open(RUN).read().strip() == "launchctl kickstart -k gui/%d/com.tierflow.svc" % os.getuid(), "darwin restart command")
os.remove(RUN)
for f in os.listdir(UD):
    os.remove(os.path.join(UD, f))

# ---- snapshot + rollback after 3 failed restarts within 24 h of a version change ----
shutil.rmtree(state, ignore_errors=True)
shutil.rmtree(os.path.join(SB, "bin/lib"), ignore_errors=True)
put(os.path.join(SB, "bin/tf-roll"), "#!/bin/sh\necho v0\nexit 1\n", 0o755)
write_manifest(manifest("tf-roll", version="1.13.0", files=["bin/tf-roll"], service={"linux": "tf-roll", "darwin": "com.tierflow.roll"},
                        health={"kind": "cmd", "cmd": "tf-roll", "max_age_s": 60}))
install_svc("tf-roll")
rc, out, _ = tu("snapshot")
ck(rc == 0, "snapshot rc 0: " + out)
arch = os.path.join(state, "units/archive/tf-roll/1.13.0")
ck(os.path.isfile(os.path.join(arch, "bin/tf-roll")) and os.path.isfile(os.path.join(arch, "units/tf-roll.json")),
   "snapshot archives files and manifest by version")
old_sha = sha(os.path.join(SB, "bin/tf-roll"))
old_man = sha(os.path.join(UD, "tf-roll.json"))
rc, out, _ = tu("snapshot")
ck(rc == 0, "snapshot twice is fine")
tu("check-all", "--json")  # records version 1.13.0
# upgrade: new version, new file content
CLOCK[0] += 1000
put(os.path.join(SB, "bin/tf-roll"), "#!/bin/sh\necho v1\nexit 1\n", 0o755)
write_manifest(manifest("tf-roll", version="1.13.1", files=["bin/tf-roll"], service={"linux": "tf-roll", "darwin": "com.tierflow.roll"},
                        health={"kind": "cmd", "cmd": "tf-roll", "max_age_s": 60}))
os.remove(RUN)
if os.path.exists(inc):
    os.remove(inc)
for i in range(3):
    CLOCK[0] += 300
    rc, out, _ = tu("check-all", "--json")
    ck(json.loads(out)["units"][0]["status"] == "restarted", "failed restart %d after upgrade" % (i + 1))
ck(sha(os.path.join(SB, "bin/tf-roll")) != old_sha, "still the new file before rollback")
CLOCK[0] += 300
rc, out, _ = tu("check-all", "--json")
res = json.loads(out)
ck(res["units"][0]["status"] == "rolled-back", "4th unhealthy check rolls back: " + out)
ck(sha(os.path.join(SB, "bin/tf-roll")) == old_sha, "rolled back file sha equal to the archive")
ck(sha(os.path.join(UD, "tf-roll.json")) == old_man, "manifest rolled back too")
ck(json.load(open(os.path.join(UD, "tf-roll.json")))["version"] == "1.13.0", "version back to 1.13.0")
rows = jl(inc)
ck(any(r["kind"] == "unit-rollback" for r in rows), "rollback logged")
rb = [r for r in rows if r["kind"] == "unit-rollback"][0]
ck(rb["from"] == "1.13.1" and rb["to"] == "1.13.0", "rollback row from/to")
CLOCK[0] += 300
rc, out, _ = tu("check-all", "--json")
ck(json.loads(out)["units"][0]["status"] != "rolled-back" and len([r for r in jl(inc) if r["kind"] == "unit-rollback"]) == 1,
   "no second rollback loop")

# rollback not triggered with fewer than 3 failed restarts, or after 24 h
shutil.rmtree(state, ignore_errors=True)
os.remove(RUN) if os.path.exists(RUN) else None
put(os.path.join(SB, "bin/tf-roll"), "#!/bin/sh\necho v0\nexit 1\n", 0o755)
write_manifest(manifest("tf-roll", version="1.13.0", files=["bin/tf-roll"], service={"linux": "tf-roll", "darwin": "com.tierflow.roll"},
                        health={"kind": "cmd", "cmd": "tf-roll", "max_age_s": 60}))
tu("snapshot")
tu("check-all", "--json")
put(os.path.join(SB, "bin/tf-roll"), "#!/bin/sh\necho v1\nexit 1\n", 0o755)
write_manifest(manifest("tf-roll", version="1.13.1", files=["bin/tf-roll"], service={"linux": "tf-roll", "darwin": "com.tierflow.roll"},
                        health={"kind": "cmd", "cmd": "tf-roll", "max_age_s": 60}))
new_sha = sha(os.path.join(SB, "bin/tf-roll"))
for _ in range(6):
    CLOCK[0] += 30000  # the 3 failed restarts take longer than 24 h
    tu("check-all", "--json")
ck(sha(os.path.join(SB, "bin/tf-roll")) == new_sha, "no rollback when failures are more than 24 h after the change")

# across a release (1.14.0 -> 1.13.0) never rolled back
shutil.rmtree(state, ignore_errors=True)
put(os.path.join(SB, "bin/tf-roll"), "#!/bin/sh\necho r0\nexit 1\n", 0o755)
write_manifest(manifest("tf-roll", version="1.13.0", files=["bin/tf-roll"], service={"linux": "tf-roll", "darwin": "com.tierflow.roll"},
                        health={"kind": "cmd", "cmd": "tf-roll", "max_age_s": 60}))
tu("snapshot")
tu("check-all", "--json")
put(os.path.join(SB, "bin/tf-roll"), "#!/bin/sh\necho r1\nexit 1\n", 0o755)
write_manifest(manifest("tf-roll", version="1.14.0", files=["bin/tf-roll"], service={"linux": "tf-roll", "darwin": "com.tierflow.roll"},
                        health={"kind": "cmd", "cmd": "tf-roll", "max_age_s": 60}))
rel_sha = sha(os.path.join(SB, "bin/tf-roll"))
for _ in range(4):
    CLOCK[0] += 300
    tu("check-all", "--json")
ck(sha(os.path.join(SB, "bin/tf-roll")) == rel_sha, "never rolled back across a release")
ck(tu("rollback", "tf-roll")[0] != 0 and sha(os.path.join(SB, "bin/tf-roll")) == rel_sha, "manual rollback refuses across a release")

# corrupt archive: rollback refuses and changes nothing
shutil.rmtree(state, ignore_errors=True)
put(os.path.join(SB, "bin/tf-roll"), "#!/bin/sh\necho c0\nexit 1\n", 0o755)
write_manifest(manifest("tf-roll", version="1.13.0", files=["bin/tf-roll"], service={"linux": "tf-roll", "darwin": "com.tierflow.roll"},
                        health={"kind": "cmd", "cmd": "tf-roll", "max_age_s": 60}))
tu("snapshot")
tu("check-all", "--json")
put(os.path.join(SB, "bin/tf-roll"), "#!/bin/sh\necho c1\nexit 1\n", 0o755)
write_manifest(manifest("tf-roll", version="1.13.1", files=["bin/tf-roll"], service={"linux": "tf-roll", "darwin": "com.tierflow.roll"},
                        health={"kind": "cmd", "cmd": "tf-roll", "max_age_s": 60}))
put(os.path.join(state, "units/archive/tf-roll/1.13.0/bin/tf-roll"), "tampered\n")
c1 = sha(os.path.join(SB, "bin/tf-roll"))
for _ in range(5):
    CLOCK[0] += 300
    rc, out, _ = tu("check-all", "--json")
ck(sha(os.path.join(SB, "bin/tf-roll")) == c1, "tampered archive: nothing restored")
ck(any(r["kind"] == "unit-rollback-failed" for r in jl(inc)), "rollback-failed logged")

# ---- hook units are never restarted or rolled back ----
shutil.rmtree(state, ignore_errors=True)
for f in os.listdir(UD):
    os.remove(os.path.join(UD, f))
put(os.path.join(SB, "hooks/tf-hk.py"), "# hook v0\n")
write_manifest(manifest("tf-hk", version="1.13.0", files=["hooks/tf-hk.py"], service=None,
                        health={"kind": "cmd", "cmd": "tf-bad", "max_age_s": 60}))
tu("snapshot")
tu("check-all", "--json")
put(os.path.join(SB, "hooks/tf-hk.py"), "# hook v1\n")
write_manifest(manifest("tf-hk", version="1.13.1", files=["hooks/tf-hk.py"], service=None,
                        health={"kind": "cmd", "cmd": "tf-bad", "max_age_s": 60}))
hk = sha(os.path.join(SB, "hooks/tf-hk.py"))
if os.path.exists(RUN):
    os.remove(RUN)
for _ in range(6):
    CLOCK[0] += 300
    rc, out, _ = tu("check-all", "--json")
ck(rc == 4 and sha(os.path.join(SB, "hooks/tf-hk.py")) == hk, "unhealthy hook is a problem, never rolled back")
ck(not os.path.exists(RUN), "hook never restarted")
rc, out, err = tu("rollback", "tf-hk")
ck(rc != 0 and "hook" in (out + err) and sha(os.path.join(SB, "hooks/tf-hk.py")) == hk, "manual rollback of a hook refused")
write_manifest(manifest("tf-hk2", files=["hooks/tf-hk.py"], service={"linux": "tf-hk2", "darwin": "x"}))
ck(tu("validate")[0] == 4, "hook unit with a service is invalid")
os.remove(os.path.join(UD, "tf-hk2.json"))
for f in os.listdir(UD):
    os.remove(os.path.join(UD, f))

# ---- arbiter probe: tf-units probe-arbiter, rules only, rc 0 or 4 ----
shutil.rmtree(state, ignore_errors=True)
shutil.copy(os.path.join(SRC, "bin/tf-arbiter"), os.path.join(SB, "bin/tf-arbiter"))
rc, out, err = tu("probe-arbiter")
ck(rc in (0, 4), "probe-arbiter rc 0 or 4 on the real arbiter (rules only): rc=%d %s" % (rc, out + err))
os.remove(os.path.join(SB, "bin/tf-arbiter"))
put(os.path.join(SB, "bin/tf-arbiter"), "#!/bin/sh\nexit 5\n", 0o755)
ck(tu("probe-arbiter")[0] == 5, "probe passes the arbiter rc through")
write_manifest(manifest("tf-arbiter", health={"kind": "cmd", "cmd": "tf-units probe-arbiter", "max_age_s": 600}, ok_rc=[0, 4]))
rc, out, _ = tu("check-all", "--json")
ck(json.loads(out)["units"][0]["status"] == "unhealthy", "arbiter unit unhealthy when probe rc 5")
put(os.path.join(SB, "bin/tf-arbiter"), "#!/bin/sh\nexit 4\n", 0o755)
rc, out, _ = tu("check-all", "--json")
ck(json.loads(out)["units"][0]["status"] == "ok", "arbiter unit healthy on rc 4")

# ---- probe-files ----
for f in os.listdir(UD):
    os.remove(os.path.join(UD, f))
put(os.path.join(SB, "bin/tf-there"), "x\n")
write_manifest(manifest("tf-pf", files=["bin/tf-there"], health={"kind": "cmd", "cmd": "tf-units probe-files tf-pf", "max_age_s": 60}))
ck(tu("probe-files", "tf-pf")[0] == 0, "probe-files ok when files exist")
write_manifest(manifest("tf-pf", files=["bin/tf-there", "bin/tf-gone"]))
ck(tu("probe-files", "tf-pf")[0] == 4, "probe-files rc 4 when a file is missing")

# ---- no network, no real service commands, no secrets ----
src = open(TOOL).read()
ck(not re.search(r"\b(bind|listen|socketserver|http\.server)\b", src), "no listening sockets in tf-units")

print("v113-units: %d checks passed" % n[0])
EOF2
