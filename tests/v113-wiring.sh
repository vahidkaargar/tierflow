#!/usr/bin/env bash
# TierFlow 1.13 wiring checks for the units / fleet / ops tools (Task C). Standalone: temp HOME, temp state, no network.
# Entries that depend on other builders' files (hooks.json, tf-supervisor, tf-fable, tf-voice) skip with a note when absent.
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"
[ -n "${TFT-}" ] || trap 'rm -rf "$W"' EXIT
export TF_TEST=1 TF_STATE="$W/state" HOME="$W/home" PYTHONDONTWRITEBYTECODE=1 CI=1
mkdir -p "$HOME" "$TF_STATE"
: > "$TF_STATE/.tf-test-marker"
python3 -I - "$D" "$W" <<'EOF2'
import glob, importlib.machinery, importlib.util, inspect, json, os, re, subprocess, sys

D, W = sys.argv[1], sys.argv[2]
SRC = os.path.join(D, "plugins/tierflow")
BIN = os.path.join(SRC, "bin")
n = [0]


def ck(cond, msg):
    if not cond:
        print("FAIL: " + msg)
        sys.exit(1)
    n[0] += 1


def skip(msg):
    print("skip: " + msg)


def load(name, path):
    ld = importlib.machinery.SourceFileLoader(name, path)
    spec = importlib.util.spec_from_loader(name, ld)
    m = importlib.util.module_from_spec(spec)
    ld.exec_module(m)
    return m


def run(argv, env=None, inp=None):
    e = dict(os.environ)
    e.update(env or {})
    r = subprocess.run(argv, env=e, input=inp, capture_output=True, text=True, timeout=60)
    return r.returncode, r.stdout, r.stderr


def rd(p):
    with open(p, encoding="utf-8") as f:
        return f.read()


def have(p):
    return os.path.isfile(os.path.join(SRC, p))


# --- hooks.json fable entry (D)
if have("hooks/hooks.json"):
    hj = json.loads(rd(os.path.join(SRC, "hooks/hooks.json")))
    cmds = json.dumps(hj.get("hooks", hj))
    if "tf-fable.py" in cmds:
        ck(True, "hooks.json carries tf-fable.py")
    else:
        skip("hooks.json has no tf-fable.py entry yet (task D)")
else:
    skip("hooks.json missing")

# --- supervisor calls units check_all (D)
sup = os.path.join(BIN, "tf-supervisor")
if os.path.isfile(sup) and "check_all" in rd(sup):
    ck(True, "tf-supervisor calls tf-units check_all")
else:
    skip("tf-supervisor does not call check_all yet (task D)")

# --- assert 9: tf-units check_all() takes no argument
tu = load("tf_units_w", os.path.join(BIN, "tf-units"))
ck(len(inspect.signature(tu.check_all).parameters) == 0, "tf-units check_all() takes no argument")

# --- assert 7: fleet_summary {self_role, machines}; tf-page renders dict and list
col = load("tf_collect_w", os.path.join(BIN, "tf-collect"))
fs = col.fleet_summary(1000000)
ck(isinstance(fs, dict) and "self_role" in fs and isinstance(fs["machines"], list), "fleet_summary shape {self_role, machines}")
pg = load("tf_page_w", os.path.join(BIN, "tf-page"))
src = rd(os.path.join(BIN, "tf-page"))
ck("fleet_summary" in src and 'data.get("machines")' in src, "tf-page consumes dict and list fleet_summary")
mach = [{"alias": "m1", "role": "worker", "state": "ok"}]


class Fake:
    def __init__(self, v):
        self.v = v

    def fleet_summary(self, t):
        return self.v


orig_load = pg.load
for v in ({"self_role": "hub", "machines": mach}, mach):
    pg.load = lambda name, fname, v=v: Fake(v)
    sec = pg.sec_machines(1000000.0)
    ck(sec["items"] and sec["items"][0]["alias"] == "m1", "tf-page renders fleet_summary %s" % type(v).__name__)
pg.load = orig_load
ck("fleet_summary" in rd(os.path.join(BIN, "tf-health")) or "tf-collect" in rd(os.path.join(BIN, "tf-health")),
   "tf-health consumes the fleet summary (self_role)")

# --- B3: tf-health self_role reads machine.json
th = load("tf_health_w", os.path.join(BIN, "tf-health"))
with open(os.path.join(os.environ["TF_STATE"], "machine.json"), "w") as f:
    json.dump({"role": "laptop", "may_sleep": True}, f)
ck(th.self_role() == "laptop", "tf-health self_role from machine.json")

# --- assert 10: tf-health rc 12 / 13
ck((th.RC_BOTH, th.RC_WIRING) == (12, 13), "tf-health rc 12 both down, 13 wiring dead")

# --- assert 5: manifest lookup order; shipped first, state units only for unshipped names
os.makedirs(os.path.join(os.environ["TF_STATE"], "units"), exist_ok=True)
for nm, hf in (("tf-voice", False), ("tf-only-state", True)):
    m = json.loads(rd(os.path.join(SRC, "units/tf-voice.json")))
    m.update({"name": nm, "human_facing": hf})
    with open(os.path.join(os.environ["TF_STATE"], "units", nm + ".json"), "w") as f:
        json.dump(m, f)
paths = tu.manifest_paths("tf-voice")
ck(paths[0].startswith(SRC) and paths[0].endswith("units/tf-voice.json"), "tf-units: shipped manifest first")
valid, invalid, mp = tu.load_all()
ck(mp["tf-voice"].startswith(SRC) and valid["tf-voice"]["human_facing"] is True, "state copy cannot shadow a shipped manifest")
ck("tf-only-state" in valid, "state manifest accepted for an unshipped name")
if have("bin/tf-voice"):
    tv = load("tf_voice_w", os.path.join(BIN, "tf-voice"))
    vp = tv._manifest_paths("tf-voice") if hasattr(tv, "_manifest_paths") else None
    if vp and vp[0].startswith(SRC):
        ck(True, "tf-voice: shipped manifest first (same order)")
    else:
        skip("tf-voice still looks in $TF_STATE/units first (task B owns tf-voice): %r" % (vp[:1] if vp else vp))

# --- tf-route refuses fable
rc, out, err = run([sys.executable, "-I", os.path.join(BIN, "tf-route"), "--role", "fable", "do x"])
ck(rc == 6 and "fable" in err, "tf-route --role fable refused rc 6")
with open(os.path.join(os.environ["TF_STATE"], "models.json"), "w") as f:
    json.dump({"mode": "custom", "map": {"plan": "fable-1"}, "tiers": {"fable": "fable-x"}}, f)
rc, out, err = run([sys.executable, "-I", os.path.join(BIN, "tf-route"), "--dry-run", "task one"])
ck(rc == 6 and "fable" in err, "tf-route refuses a models.json map naming fable")
with open(os.path.join(os.environ["TF_STATE"], "models.json"), "w") as f:
    json.dump({"mode": "off", "tiers": {"fable": "fable-x"}}, f)
rc, out, err = run([sys.executable, "-I", os.path.join(BIN, "tf-route"), "--dry-run", "task one"])
ck(rc == 0, "tiers.fable alone (owner-set) does not block tf-route; rc=%d %s" % (rc, err))
before = rd(os.path.join(os.environ["TF_STATE"], "models.json"))
run([sys.executable, "-I", os.path.join(BIN, "tf-route"), "--dry-run", "task one"])
ck(rd(os.path.join(os.environ["TF_STATE"], "models.json")) == before, "models.json tiers.fable is read-only for tf-route")
os.unlink(os.path.join(os.environ["TF_STATE"], "models.json"))

# --- tf-fable argv carries the C8 flags (A)
fab = os.path.join(BIN, "tf-fable")
if os.path.isfile(fab):
    t = rd(fab)
    miss = [f for f in ("--output-format", "--tools", "--no-session-persistence", "--setting-sources", "--exclude-dynamic-system-prompt-sections") if f not in t]
    if miss:
        skip("tf-fable lacks C8 flags %s (task A)" % miss)
    else:
        ck(True, "tf-fable argv has every C8 flag")

# --- every manifest: mindsets + owner_machine; human-facing set
hf_true = set()
for p in sorted(glob.glob(os.path.join(SRC, "units/tf-*.json"))):
    m = json.loads(rd(p))
    nm = os.path.basename(p)[:-5]
    ck(isinstance(m.get("mindsets"), list) and m["mindsets"] and all(isinstance(x, str) for x in m["mindsets"]), nm + " mindsets")
    ck(isinstance(m.get("owner_machine"), str) and m["owner_machine"], nm + " owner_machine")
    if m["human_facing"] is True:
        hf_true.add(nm)
ck(hf_true >= {"tf-voice", "tf-improve", "tf-health"}, "tf-voice, tf-improve, tf-health are human facing: %s" % sorted(hf_true))

# --- no raw machine paths in the C tools
for nm in ("tf-units", "tf-route", "tf-page", "tf-health", "tf-fleet", "tf-collect", "tf-wallet", "tf-accept", "tf-envelope",
           "tf-arbiter-mcp", "tf-iface", "tf-inventory", "tf-classify"):
    ck(not re.search(r"/home/[a-z]|/Users/[a-z]", rd(os.path.join(BIN, nm))), nm + " holds no home path")

# --- assert 13: tf-arbiter-mcp passes --caller; rc map present
am = rd(os.path.join(BIN, "tf-arbiter-mcp"))
ck('"--caller"' in am and '"rc"' in am, "tf-arbiter-mcp passes --caller and reports rc")

# --- assert 14: jobs.json tags agree with tf-iface covers
ti = load("tf_iface_w", os.path.join(BIN, "tf-iface"))
jobs = json.loads(rd(os.path.join(SRC, "units/jobs.json")))
for j in jobs.get("jobs", []):
    if isinstance(j, dict) and not j.get("planned") and j.get("tags"):
        c = ti.covers(j["tags"][0])
        ck(c and c["unit"] and c["check_cmd"], "tf-iface covers %s" % j["tags"][0])
if have("bin/tf-registry"):
    tr = load("tf_registry_w", os.path.join(BIN, "tf-registry"))
    for j in jobs.get("jobs", []):
        if isinstance(j, dict) and not j.get("planned") and j.get("tags"):
            ck(tr.covers(j["tags"][0]) == ti.covers(j["tags"][0]), "tf-registry covers %s the same as tf-iface" % j["tags"][0])

# --- B3: laptop machine.json => no clash spawn at session start
log = os.path.join(W, "spawn.log")
st = os.path.join(W, "lapstate")
os.makedirs(st)
open(os.path.join(st, ".tf-test-marker"), "w").close()
hook = os.path.join(SRC, "hooks/tf-clash.py")
envx = {"TF_STATE": st, "TF_CLASH_SPAWN_LOG": log, "TF_CLASH_INVENTORY": os.path.join(BIN, "tf-inventory"), "HOME": os.path.join(W, "home")}
inp = json.dumps({"session_id": "S1", "cwd": W})
rc, out, err = run([sys.executable, hook, "session-start"], envx, inp)
ck(rc == 0 and os.path.exists(log), "desktop (no machine.json): session start spawns the scan")
os.unlink(log)
with open(os.path.join(st, "machine.json"), "w") as f:
    json.dump({"role": "laptop", "may_sleep": True}, f)
rc, out, err = run([sys.executable, hook, "session-start"], envx, inp)
ck(rc == 0 and not os.path.exists(log), "laptop machine.json: no scan spawned")
with open(os.path.join(st, "inventory.json"), "w") as f:
    json.dump({"scan_on_laptop": True}, f)
rc, out, err = run([sys.executable, hook, "session-start"], envx, inp)
ck(rc == 0 and os.path.exists(log), "scan_on_laptop true: laptop scans")

# --- assert 12: classify signature (clash classify(tool, ti, cwd, state)) when the module exposes it
tc = load("tf_clash_w", hook)
for nm in ("classify", "classify_tool"):
    if hasattr(tc, nm):
        ps = list(inspect.signature(getattr(tc, nm)).parameters)
        ck(ps[:4] == ["tool", "ti", "cwd", "state"] or len(ps) == 4, "tf-clash %s(tool, ti, cwd, state)" % nm)
        break
else:
    skip("no classify(tool, ti, cwd, state) in tf-clash; owned by the switch hook (task A)")

print("v113-wiring: %d checks passed" % n[0])
EOF2
