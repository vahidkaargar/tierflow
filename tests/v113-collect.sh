#!/usr/bin/env bash
# TierFlow 1.13 collector checks (bin/tf-collect). Fake ssh, rsync and journald seams: no real host is contacted.
# Only the machine names hub, mac1 and laptop1 are used. Temp state, no network.
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"
[ -n "${TFT-}" ] || trap 'rm -rf "$W"' EXIT
export TF_TEST=1 TF_STATE="$W/state" HOME="$W/home" PYTHONDONTWRITEBYTECODE=1 CI=1
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$TF_STATE"
: > "$TF_STATE/.tf-test-marker"  # tf_gate: seams need the marker on throwaway state
[ -f "$D/plugins/tierflow/bin/tf-collect" ] || { echo "FAIL: tf-collect missing"; exit 1; }
python3 -I - "$D" "$W" <<'EOF2'
import hashlib, json, os, shutil, subprocess, sys

D, W = sys.argv[1], sys.argv[2]
BIN = os.path.join(D, "plugins/tierflow/bin")
FIX = os.path.join(D, "tests/fixtures/v113/fleet")
T0 = 1800001000
LOG = os.path.join(W, "calls.log")
JLOG = os.path.join(W, "journal.log")
n = [0]


def ck(cond, msg):
    if not cond:
        print("FAIL: " + msg)
        sys.exit(1)
    n[0] += 1


def py(name):
    return "python3 -I " + os.path.join(FIX, name)


def h(alias):
    return hashlib.sha256(alias.encode()).hexdigest()[:12]


def env(st, **kw):
    os.makedirs(st, exist_ok=True)
    open(os.path.join(st, ".tf-test-marker"), "a").close()  # tf_gate: seams need the marker on throwaway state
    e = dict(os.environ)
    e.update({"TF_TEST": "1", "TF_STATE": st, "TF_FLEET_SSH": py("fake-ssh.py"), "TF_FLEET_RSYNC": py("fake-rsync.py"),
              "TF_FLEET_JOURNAL": py("fake-journal.py"), "TF_FLEET_TIMEOUT": "5", "TF_FAKE_LOG": LOG, "TF_FAKE_JLOG": JLOG,
              "TF_FAKE_FIXROOT": FIX, "TF_NOW": str(T0), "TF_WATCH_SVC_OS": "linux"})
    e.update(kw)
    return e


def run(tool, args, st, **kw):
    r = subprocess.run([sys.executable, "-I", os.path.join(kw.pop("bindir", BIN), tool)] + args, capture_output=True, text=True,
                       env=env(st, **kw), timeout=60)
    return r.returncode, r.stdout + r.stderr


def setup(name, selfalias="hub"):
    st = os.path.join(W, name)
    os.makedirs(st)
    run("tf-fleet", ["add", "hub", "--role", "hub"], st)
    run("tf-fleet", ["add", "mac1", "--role", "worker"], st)
    run("tf-fleet", ["add", "laptop1", "--role", "laptop"], st)
    run("tf-fleet", ["self", selfalias], st)
    return st


def lines(path):
    try:
        return [x for x in open(path).read().split("\n") if x]
    except OSError:
        return []


def jcalls():
    return [x for x in lines(JLOG) if x.startswith("CALL ")]


def ev(st, alias):
    return os.path.join(st, "fleet", h(alias), "events", "2026-12-18.jsonl")


# ---- hub only
st = setup("s1", selfalias="mac1")
rc, out = run("tf-collect", ["pull"], st)
ck(rc == 3 and "not the hub" in out, "a worker does not collect: " + out)
ck(not os.path.exists(os.path.join(st, "fleet", h("mac1"))), "a worker pulled nothing")
run("tf-fleet", ["self", "hub"], st)

# ---- first pull
open(LOG, "w").close()
rc, out = run("tf-collect", ["pull"], st)
ck(rc == 0, "pull rc 0: %d %s" % (rc, out))
ck(len(lines(ev(st, "mac1"))) == 3 and len(lines(ev(st, "laptop1"))) == 2, "events copied")
src = lines(os.path.join(FIX, "remote/mac1/.claude/tierflow/events/2026-12-18.jsonl"))
ck(lines(ev(st, "mac1")) == src, "copy is the remote file, line for line")
for a in ("mac1", "laptop1"):
    base = os.path.join(st, "fleet", h(a))
    meta = json.load(open(os.path.join(base, "machine.json")))
    ck(meta == {"alias": a, "may_sleep": a == "laptop1", "role": "worker" if a == "mac1" else "laptop"}, "machine.json for " + a)
    ck(json.load(open(os.path.join(base, "watch", "heartbeat")))["interval"] == 60, "watch heartbeat copied")
    ck(len(lines(os.path.join(base, "watch", "incidents.jsonl"))) == 2, "watch incidents copied")
    ck(os.path.isfile(os.path.join(base, "heartbeats", "s1.json")) and os.path.isfile(os.path.join(base, "inventory", "inv.json")),
       "heartbeats and inventory copied")
ck(all("[ssh -o BatchMode=yes -o ConnectTimeout=8]" in c for c in lines(LOG) if c.startswith("rsync")), "rsync runs over ssh BatchMode")
ck(not any(c.startswith("rsync") and ("hub:" in c) for c in lines(LOG)), "the hub does not pull from itself")
ck(all("BatchMode=yes" in c for c in lines(LOG) if c.startswith("ssh")), "probes use BatchMode")
# journald: ONE systemd-cat call for the whole pull, with every new line
ck(jcalls() == ["CALL -t tierflow"], "one journald call per pull: %s" % jcalls())
jl = [x for x in lines(JLOG) if not x.startswith("CALL ")]
ck(len(jl) == 2 and all(x.startswith("tf-collect peer=") and " new=" in x and " worst=" in x for x in jl), "one fixed summary line per peer: %s" % jl)
ck(sum(int(x.split(" new=")[1].split()[0]) for x in jl) == 5, "summary counts add up to the five new lines")
ck(not any('"event"' in x or "session_id" in x for x in jl), "no raw peer text in the journal")
# second pull: nothing new, no journald call, no duplicate lines
rc, out = run("tf-collect", ["pull"], st)
ck(rc == 0 and len(jcalls()) == 1, "no new lines: no journald call")
ck(len(lines(ev(st, "mac1"))) == 3, "second pull adds no duplicate")
# a new remote line is picked up alone
extra = os.path.join(W, "fix2")
shutil.copytree(FIX, extra)
with open(os.path.join(extra, "remote/mac1/.claude/tierflow/events/2026-12-18.jsonl"), "a") as f:
    f.write(json.dumps({"ts": T0 - 5, "v": 1, "event": "Stop", "session_id": "mac1-s1"}, separators=(",", ":")) + "\n")
rc, out = run("tf-collect", ["pull"], st, TF_FAKE_FIXROOT=extra)
ck(len(lines(ev(st, "mac1"))) == 4 and len(jcalls()) == 2 and len(lines(JLOG)) == 3 + 2, "one new line, one more call with one summary line")

# ---- partial rsync: only whole lines, then no duplicates
st2 = setup("s2")
first = len(src[0])
rc, out = run("tf-collect", ["pull"], st2, TF_FAKE_PARTIAL=str(first + 1 + 20))
got = lines(ev(st2, "mac1"))
ck(rc == 0 and got == src[:1], "partial copy merges only the whole line: %s" % got)
ck(all(json.loads(x) for x in got), "every merged line is valid JSON")
rc, out = run("tf-collect", ["pull"], st2, TF_FAKE_PARTIAL=str(first + 1 + 20))
ck(lines(ev(st2, "mac1")) == src[:1], "same partial again: no duplicate")
rc, out = run("tf-collect", ["pull"], st2)
ck(lines(ev(st2, "mac1")) == src, "full pull after partial: all lines once, in order")
ck(len(set(lines(ev(st2, "laptop1")))) == len(lines(ev(st2, "laptop1"))) == 2, "no duplicates on the laptop copy")
# a copy cut mid-line on disk (crash) does not glue the next line to it
cut = os.path.join(st2, "fleet", h("mac1"), "events", "2026-12-18.jsonl")
with open(cut, "ab") as f:
    f.write(b'{"ts": 1')
shutil.copytree(FIX, os.path.join(W, "fix3"))
with open(os.path.join(W, "fix3/remote/mac1/.claude/tierflow/events/2026-12-18.jsonl"), "a") as f:
    f.write('{"ts":2,"v":1}\n')
run("tf-collect", ["pull"], st2, TF_FAKE_FIXROOT=os.path.join(W, "fix3"))
ok = 0
for x in lines(cut):
    try:
        json.loads(x)
        ok += 1
    except ValueError:
        pass
ck(ok == 4 and lines(cut)[-1] == '{"ts":2,"v":1}', "a cut tail on disk does not corrupt the next line")

# ---- dead and sleeping machines
st3 = setup("s3")
open(LOG, "w").close()
rc, out = run("tf-collect", ["pull"], st3, TF_FAKE_DOWN="laptop1")
ck(rc == 0, "an asleep laptop is not a failure: rc %d %s" % (rc, out))
s = json.loads(run("tf-collect", ["summary", "--json"], st3)[1])
by = {m["alias"]: m for m in s["machines"]}
ck(by["laptop1"]["state"] == "asleep" and by["mac1"]["state"] == "ok", "laptop asleep, worker ok: %s" % by)
ck(not any("laptop1:" in c for c in lines(LOG) if c.startswith("rsync")), "no rsync to an unreachable machine")
open(LOG, "w").close()
rc, out = run("tf-collect", ["pull"], st3, TF_FAKE_DOWN="mac1")
ck(rc == 4, "a dead worker is a failure: rc %d" % rc)
s = json.loads(run("tf-collect", ["summary", "--json"], st3)[1])
by = {m["alias"]: m for m in s["machines"]}
ck(by["mac1"]["state"] == "down" and by["mac1"]["detail"], "worker down with a detail: %s" % by["mac1"])
ck(not any("mac1:" in c for c in lines(LOG) if c.startswith("rsync")), "no rsync to a down machine")
ck(len(lines(ev(st3, "mac1"))) == 3, "old copy kept while down")
# hung probe: timeout, treated as down
rc, out = run("tf-collect", ["pull"], st3, TF_FAKE_HANG="mac1", TF_FLEET_TIMEOUT="1")
ck(rc == 4, "hung machine: rc 4")

# ---- summary shape for tf-page: {"machines": [{alias, role, state, detail?}]}
run("tf-collect", ["pull"], st3)
s = json.loads(run("tf-collect", ["summary", "--json"], st3)[1])
ck(isinstance(s["machines"], list) and all({"alias", "role", "state"} <= set(m) for m in s["machines"]), "summary shape")
ck(s["self_role"] == "hub", "summary names the role of this machine")
s = json.loads(run("tf-collect", ["summary", "--json"], st3, TF_NOW=str(T0 + 400))[1])
ck({m["alias"]: m["state"] for m in s["machines"]}["mac1"] == "stale", "no good pull for 5 minutes reads stale")
s = json.loads(run("tf-collect", ["summary", "--json"], setup("s3b"))[1])
ck({m["state"] for m in s["machines"]} == {"never"}, "never pulled")

# ---- real tf-health on the real collected layout (no stub)
st4 = setup("s4")
ck(run("tf-collect", ["pull"], st4)[0] == 0, "pull for health")
rc, out = run("tf-health", ["check", "--json"], st4)
d = json.loads(out)
ck(rc == 12 and d["result"] == "both-down", "tf-health: stale heartbeat + supervisor gave up on a peer: rc %d %s" % (rc, out))
ck([i["key"] for i in d["incidents"]] == ["peer:" + h("mac1")], "only the worker is reported, the sleeping laptop is not: %s" % d["incidents"])
ck(d["incidents"][0]["machine"] == "mac1", "incident names the machine from machine.json")
os.remove(os.path.join(st4, "fleet", h("mac1"), "watch", "incidents.jsonl"))
rc, out = run("tf-health", ["check", "--json"], st4)
ck(rc == 0, "tf-health: no gave-up row: ok: rc %d %s" % (rc, out))
# tf-page reads the same summary
rc, out = run("tf-page", ["render", "--json"], st4)
ck(rc == 0 and "mac1" in out and "laptop1" in out, "tf-page lists the collected machines: rc %d" % rc)

# ---- journald on macOS: no mirror
st5 = setup("s5")
open(JLOG, "w").close()
rc, out = run("tf-collect", ["pull"], st5, TF_WATCH_SVC_OS="darwin")
ck(rc == 0 and len(lines(ev(st5, "mac1"))) == 3 and not os.path.getsize(JLOG), "darwin: lines collected, journald not used")

# ---- service files (copy outside any worktree)
PL = os.path.join(W, "plug", "bin")
os.makedirs(PL)
for t in ("tf-collect", "tf-fleet", "tf-watch-svc", "tf-events"):
    shutil.copy(os.path.join(BIN, t), PL)
SV = os.path.join(W, "svcroot")
SR = os.path.join(W, "svc.run")
st6 = setup("s6", selfalias="mac1")
kw = {"TF_WATCH_SVC_ROOT": SV, "TF_WATCH_SVC_RUN": SR, "bindir": PL}
rc, out = run("tf-collect", ["svc", "install", "--yes"], st6, **kw)
ck(rc == 6 and "not the hub" in out and not os.path.exists(SV), "no collector timer on a non-hub: " + out)
run("tf-fleet", ["self", "hub"], st6)
rc, out = run("tf-collect", ["svc", "install"], st6, **dict(kw))
ck(rc == 0 and "nothing changed" in out and not os.path.exists(SV), "install without --yes only plans")
rc, out = run("tf-collect", ["svc", "install", "--yes"], st6, **dict(kw))
ck(rc == 0, "install: " + out)
tmr = open(os.path.join(SV, ".config/systemd/user/tf-collect.timer")).read()
svc = open(os.path.join(SV, ".config/systemd/user/tf-collect.service")).read()
ck("OnUnitActiveSec=60s" in tmr and "Type=oneshot" in svc, "timer every 60 s, oneshot service")
ck(" -I " in svc and os.path.join(PL, "tf-collect") in svc and svc.count("pull") >= 1 and "TF_STATE=" in svc, "service runs tf-collect pull")
ck("systemctl --user enable --now tf-collect.timer" in open(SR).read(), "timer enabled through the seam")
ck(run("tf-collect", ["svc", "status"], st6, **kw)[0] == 0, "status installed")
rc, out = run("tf-collect", ["svc", "uninstall", "--yes"], st6, **kw)
ck(rc == 0 and not os.path.exists(os.path.join(SV, ".config/systemd/user/tf-collect.timer")), "uninstall removes the files")
ck(run("tf-collect", ["svc", "status"], st6, **kw)[0] == 3, "status not installed rc 3")
rc, out = run("tf-collect", ["svc", "install", "--yes"], st6, **dict(kw, TF_WATCH_SVC_OS="darwin"))
pl = os.path.join(SV, "Library/LaunchAgents/com.tierflow.collect.plist")
ck(rc == 0 and os.path.isfile(pl) and b"<integer>60</integer>" in open(pl, "rb").read(), "macOS: LaunchAgent every 60 s")

print("v113-collect: %d checks passed" % n[0])
EOF2
