#!/usr/bin/env python3
"""v114 takeover and removal checks. argv: repo_root work_dir. Fake HOME worlds only; no network, no real claude/gh/crontab."""
import importlib.machinery
import importlib.util
import json
import os
import pty
import select
import shutil
import subprocess
import sys
import time

D, W = sys.argv[1], sys.argv[2]
BIN = os.path.join(D, "plugins/tierflow/bin/tf-takeover")
INVBIN = os.path.join(D, "plugins/tierflow/bin/tf-inventory")
n = 0


def check(cond, msg):
    global n
    if not cond:
        print("FAIL: " + msg)
        sys.exit(1)
    n += 1


if not os.path.isfile(BIN):
    print("FAIL: tf-takeover missing")
    sys.exit(1)

ld = importlib.machinery.SourceFileLoader("tfinv_t", INVBIN)
sp = importlib.util.spec_from_loader("tfinv_t", ld)
INV = importlib.util.module_from_spec(sp)
ld.exec_module(INV)

IFACE_SRC = '''import json, os
def covers(tag):
    return json.load(open(os.environ["FX_COVERS"])).get(tag)
def switch_state(name):
    if os.environ.get("FX_SWITCH_ERR"):
        raise RuntimeError("switch file unreadable")
    return "on"
def log_decision(rec):
    with open(os.environ["FX_DECLOG"], "a") as f:
        f.write(json.dumps(rec) + "\\n")
'''
CANARY = ("CANARYHOOK1", "CANARYMCP1")
JOB_WORDS = {"tf-watch": "test watch: reruns the tests on save", "tf-ladder": "stall guard watchdog", "tf-doctor": "code index graphify",
             "tf-setup": "permissions rules allow list", "tf-tune": "auto tuning", "tf-events": "event log",
             "tf-supervisor": "stall watchdog", "tf-arbiter": "decision log", "tf-budget": "token budget limit",
             "tf-stop": "kill switch"}


def w(path, text, mode=None):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)
    if mode:
        os.chmod(path, mode)


def jw(path, obj):
    w(path, json.dumps(obj, indent=2))


def tree_sha(p):
    """dict rel path -> (sha256, mode) over files and links; never empty for a real tree."""
    import hashlib
    out = {}
    if os.path.isfile(p):
        p, only = os.path.dirname(p), os.path.basename(p)
    else:
        only = None
    for root, dirs, files in os.walk(p):
        for nm in files:
            if only and nm != only:
                continue
            fp = os.path.join(root, nm)
            with open(fp, "rb") as f:
                out[os.path.relpath(fp, p)] = (hashlib.sha256(f.read()).hexdigest(), os.stat(fp).st_mode & 0o777)
    check(len(out) > 0, "tree_sha saw files under %s" % p)
    return out


def sha(p):
    import hashlib
    with open(p, "rb") as f:
        return hashlib.sha256(f.read()).hexdigest()


class World(object):
    def __init__(self, name, iface=True):
        real = iface == "real"
        iface = bool(iface)
        self.root = os.path.join(W, name)
        self.home = os.path.join(self.root, "home")
        self.proj = os.path.join(self.home, "proj")
        self.state = os.path.join(self.root, "state")
        self.fx = os.path.join(self.root, "fx")
        for d in (self.proj, self.state, self.fx):
            os.makedirs(d, exist_ok=True)
        open(os.path.join(self.state, ".tf-test-marker"), "w").close()
        self.env = dict(os.environ)
        self.env.update({
            "HOME": self.home, "TF_STATE": self.state, "TF_TEST": "1", "TF_OWNER_NONCE": "remove", "TF_SWITCH_PROC": "bash", "TF_NOW": "1800000000", "PYTHONDONTWRITEBYTECODE": "1",
            "TF_IFACE": os.path.join(self.fx, "iface.py") if iface else os.path.join(self.fx, "none.py"),
            "FX_COVERS": os.path.join(self.fx, "covers.json"), "FX_DECLOG": os.path.join(self.fx, "decisions.jsonl"),
            "FX_LOG": os.path.join(self.fx, "calls.log"), "FX_CRON": os.path.join(self.fx, "cron.txt"),
            "FX_GHSTATE": os.path.join(self.fx, "gh.json"), "FX_GHLOG": os.path.join(self.fx, "gh.log"),
            "TF_INV_CRONTAB": os.path.join(self.fx, "crontab"), "TF_INV_LAUNCHCTL": os.path.join(self.fx, "launchctl"),
            "TF_INV_SYSTEMCTL": os.path.join(self.fx, "systemctl"), "TF_INV_CLAUDE": os.path.join(self.fx, "claude"),
            "TF_GH_BIN": os.path.join(self.fx, "gh"), "TF_COORD_DIR": os.path.join(self.fx, "coord"),
            "TF_DECISIONS_LOG": os.path.join(self.fx, "coord-decisions.jsonl"),
        })
        if real:
            self.env.pop("TF_IFACE", None)
        w(os.path.join(self.fx, "iface.py"), IFACE_SRC)
        jw(self.env["FX_COVERS"], {
            "test-watch": {"unit": "tf-watch", "check_cmd": ["true"]},
            "stall-guard": {"unit": "tf-ladder", "check_cmd": "true"},
            "code-index": {"unit": "tf-doctor", "check_cmd": ["true"]},
            "perms": {"unit": "tf-setup", "check_cmd": ["true"]},
            "tuning": {"unit": "tf-tune", "check_cmd": ["true"]},
            "event-log": {"unit": "tf-events", "check_cmd": ["true"]},
            "decision-log": {"unit": "tf-arbiter", "check_cmd": ["true"]},
            "kill-switch": {"unit": "tf-stop", "check_cmd": ["false"]},
        })
        w(self.env["FX_CRON"], "")
        w(self.env["TF_INV_CRONTAB"], '#!/bin/sh\nif [ "$1" = "-l" ]; then cat "$FX_CRON"; elif [ "$1" = "-" ]; then cat > "$FX_CRON"; fi\n', 0o755)
        for nm in ("launchctl", "systemctl", "claude"):
            w(os.path.join(self.fx, nm), '#!/bin/sh\necho "%s $@" >> "$FX_LOG"\n' % nm, 0o755)
        w(os.path.join(self.fx, "gh"), '#!/bin/sh\necho "gh $@" >> "$FX_GHLOG"\ncat "$FX_GHSTATE"\n', 0o755)
        w(self.env["FX_GHSTATE"], '{"state":"OPEN"}')
        self.items, self.clashes, self.ids = [], [], {}
        self.build_fixture()

    def tilde(self, p):
        return "~" + p[len(self.home):] if p.startswith(self.home) else p

    def add(self, key, kind, scope, name, source, tf_job="tf-watch", exact=True, ckind=1, clash=True, does=None, **extra):
        it = {"id": INV.sha("%s|%s|%s" % (kind, scope, name)), "kind": kind, "name": name, "scope": scope,
              "source": self.tilde(source), "does": does or JOB_WORDS[tf_job],
              "touches": {"files": "unknown", "branches": "unknown", "ports": "unknown", "locks": "unknown"},
              "triggers": [], "can_deny": False}
        it.update(extra)
        self.items.append(it)
        self.ids[key] = it["id"]
        if clash:
            self.clashes.append({"id": "c" + it["id"], "kind": ckind, "kind_name": "x", "a": {"id": it["id"], "name": name, "kind": kind, "scope": scope},
                                 "b": {"id": "tf:" + tf_job, "name": tf_job, "kind": "tierflow", "scope": "tierflow"},
                                 "evidence": [{"source": "fixture:" + key, "line_or_value": "same job, same trigger"}],
                                 "exact": exact, "confidence": 0.9, "rule": "fixture"})
        return it

    def build_fixture(self):
        h = self.home
        # files
        sk = os.path.join(h, ".claude", "skills", "watchtests")
        w(os.path.join(sk, "SKILL.md"), "---\nname: watchtests\ndescription: reruns tests on save\n---\nbody\n")
        w(os.path.join(sk, "notes", "a.txt"), "note\n", 0o640)
        self.add("skill", "skill", "user", "watchtests", sk)
        w(os.path.join(h, ".claude", "commands", "autotest.md"), "run tests again\n")
        self.add("command", "command", "user", "autotest", os.path.join(h, ".claude", "commands", "autotest.md"))
        # settings: hook, guard hook, permission
        loop = "sh /opt/x/loopguard.sh --token=%s" % CANARY[0]
        settings = {"hooks": {"PostToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": loop},
                                                                         {"type": "command", "command": "sh /opt/x/other.sh"}]}],
                              "PreToolUse": [{"matcher": "Bash", "hooks": [{"type": "command", "command": "sh /opt/x/skillguard.sh"}]}]},
                    "permissions": {"allow": ["Bash(npm test:*)", "Bash(git push --force:*)"]}, "model": "keep-me"}
        self.settings_path = os.path.join(h, ".claude", "settings.json")
        jw(self.settings_path, settings)
        self.settings = settings
        self.add("hook", "hook", "user", "PostToolUse:Bash:loopguard.sh", self.settings_path, tf_job="tf-ladder",
                 event="PostToolUse", matcher="Bash", script="loopguard.sh", cmd_hash=INV.sha(INV.mask(loop)))
        self.add("guard", "hook", "user", "PreToolUse:Bash:skillguard.sh", self.settings_path, tf_job="tf-ladder", can_deny=True,
                 event="PreToolUse", matcher="Bash", script="skillguard.sh", cmd_hash=INV.sha(INV.mask("sh /opt/x/skillguard.sh")))
        self.add("perm", "rule", "user", "perm:allow:" + INV.sha(INV.short("Bash(npm test:*)", 200), 8), self.settings_path, tf_job="tf-setup")
        # MCP in ~/.claude.json (env holds a canary)
        self.cj_path = os.path.join(h, ".claude.json")
        self.cj = {"mcpServers": {"codeidx": {"command": "codeidx", "args": ["serve"], "env": {"API_TOKEN": CANARY[1]}},
                                  "other": {"command": "o"}}, "numStartups": 5}
        jw(self.cj_path, self.cj)
        self.add("mcp", "mcp", "user", "codeidx", self.cj_path, tf_job="tf-doctor")
        # cron, launchd, systemd, plugin
        w(self.env["FX_CRON"], "*/5 * * * * /opt/x/tunejob.sh\n0 1 * * * /opt/x/other.sh\n")
        self.cron0 = open(self.env["FX_CRON"]).read()
        self.add("cron", "cron", "system", "*/5 * * * *|tunejob.sh", "crontab", tf_job="tf-tune", script="tunejob.sh")
        self.plist = os.path.join(h, "Library", "LaunchAgents", "com.x.evlog.plist")
        w(self.plist, "<plist>fixture</plist>\n", 0o644)
        self.add("launchd", "launchd", "system", "com.x.evlog", self.plist, tf_job="tf-events")
        self.add("systemd", "systemd", "system", "x-sup.timer", "systemd --user", tf_job="tf-supervisor")
        self.add("plugin", "plugin", "user", "devtools@mkt", os.path.join(h, ".claude", "plugins", "cache", "devtools"), tf_job="tf-arbiter")
        # never listed
        for nm in ("kept", "advice", "k2", "failchk", "plug", "claudemd", "managed", "tier"):
            w(os.path.join(h, ".claude", "skills", "n_" + nm, "SKILL.md"), "x\n")
        self.add("kept", "skill", "user", "n_kept", os.path.join(h, ".claude", "skills", "n_kept"))
        self.add("advice", "skill", "user", "n_advice", os.path.join(h, ".claude", "skills", "n_advice"), exact=False)
        self.add("k2", "skill", "user", "n_k2", os.path.join(h, ".claude", "skills", "n_k2"), ckind=2)
        self.add("failchk", "skill", "user", "n_failchk", os.path.join(h, ".claude", "skills", "n_failchk"), tf_job="tf-stop")
        self.add("plug", "skill", "plugin:foo", "n_plug", os.path.join(h, ".claude", "skills", "n_plug"))
        self.add("claudemd", "rule", "user", "never-test-watch", os.path.join(h, "CLAUDE.md"))
        self.add("managed", "hook", "managed", "PostToolUse:Bash:corp.sh", os.path.join(h, "managed.json"), event="PostToolUse",
                 matcher="Bash", cmd_hash="aaaaaaaaaaaa")
        self.add("tier", "skill", "tierflow", "n_tier", os.path.join(h, ".claude", "skills", "n_tier"))
        self.add("flagtf", "skill", "user", "n_flagtf", os.path.join(h, ".claude", "skills", "n_flagtf"), tf=True)
        # no cover yet (budget): adopt proposal only when worth having
        w(os.path.join(h, ".claude", "skills", "oldbudget", "SKILL.md"), "budget\n")
        w(os.path.join(h, ".claude", "skills", "sharedfile", "SKILL.md"), "x\n")
        self.add("shared", "skill", "user", "sharedfile", os.path.join(h, ".claude", "skills", "sharedfile"), ckind=3, does="my own notes")
        self.add("unc", "skill", "user", "oldbudget", os.path.join(h, ".claude", "skills", "oldbudget"), tf_job="tf-budget")
        w(os.path.join(h, ".claude", "skills", "unworthy", "SKILL.md"), "x\n")
        self.add("unw", "skill", "user", "unworthy", os.path.join(h, ".claude", "skills", "unworthy"), tf_job="tf-budget")
        self.write_inventory()
        jw(os.path.join(self.state, "inventory", "keep.json"), {"ids": [self.ids["kept"]]})
        jw(os.path.join(self.state, "inventory", "adopt.json"), [self.ids["unc"]])

    def write_inventory(self):
        jw(os.path.join(self.state, "inventory", "items.json"), {"v": 1, "items": self.items})
        jw(os.path.join(self.state, "inventory", "clashes.json"), {"v": 1, "clashes": self.clashes})

    def run(self, args, extra=None):
        env = dict(self.env)
        env.update(extra or {})
        p = subprocess.run([sys.executable, BIN] + args, env=env, cwd=self.proj, stdin=subprocess.DEVNULL,
                           capture_output=True, text=True, timeout=120)
        return p.returncode, p.stdout, p.stderr

    def tty(self, args, word=None, extra=None):
        env = dict(self.env)
        env.update(extra or {})
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(self.proj)
            os.execve(sys.executable, [sys.executable, BIN] + args, env)
        out, sent, end = b"", False, time.time() + 90
        while time.time() < end:
            r, _, _ = select.select([fd], [], [], 1.0)
            if not r:
                continue
            try:
                data = os.read(fd, 4096)
            except OSError:
                break
            if not data:
                break
            out += data
            if word is not None and not sent and b"type remove: " in out:
                os.write(fd, (word + "\n").encode())
                sent = True
        _, st = os.waitpid(pid, 0)
        return os.waitstatus_to_exitcode(st), out.decode("utf-8", "replace")

    def tty_cmd(self, argv, word=None):
        env = dict(self.env)
        pid, fd = pty.fork()
        if pid == 0:
            os.chdir(self.proj)
            os.execve(argv[0], argv, env)
        out, sent, end = b"", False, time.time() + 90
        while time.time() < end:
            r, _, _ = select.select([fd], [], [], 1.0)
            if not r:
                continue
            try:
                data = os.read(fd, 4096)
            except OSError:
                break
            if not data:
                break
            out += data
            if not sent and b"type remove: " in out:
                os.write(fd, b"remove\n")
                sent = True
        _, st = os.waitpid(pid, 0)
        return os.waitstatus_to_exitcode(st), out.decode("utf-8", "replace")

    def plan(self):
        rc, out, err = self.run(["plan", "--json"])
        check(rc == 0, "plan rc 0, got %d %s" % (rc, err))
        return json.loads(out)

    def backups(self):
        d = os.path.join(self.state, "backups")
        return sorted(os.listdir(d)) if os.path.isdir(d) else []

    def calls(self):
        p = self.env["FX_LOG"]
        return open(p).read() if os.path.exists(p) else ""


def pick(wd, doc, key, how):
    rc, out, err = wd.run(["pick", doc["hash"], wd.ids[key], how])
    check(rc == 0, "pick %s %s rc 0: %s" % (key, how, err))


# ================================================================ 1 plan: one list, only proven covered items
w1 = World("w1")
doc = w1.plan()
rows = {r["id"]: r for r in doc["rows"]}
want = {w1.ids[k] for k in ("skill", "command", "hook", "perm", "mcp", "cron", "launchd", "systemd", "plugin")}
check(set(rows) == want, "list holds exactly the covered exact items: got %s" % sorted(rows[i]["name"] for i in rows))
for k in ("guard", "kept", "advice", "k2", "failchk", "plug", "claudemd", "managed", "tier", "flagtf", "unc", "unw", "shared"):
    check(w1.ids[k] not in rows, "never listed: " + k)
check(all(doc["picks"][i] == "keep" for i in rows), "every pick starts at keep")
check(len(doc["hash"]) == 16, "list hash")
check(all(r["why"] and r["evidence"] and r["recommended"] in ("keep", "disable", "remove") and r["undo"] for r in rows.values()),
      "rows carry reason, evidence, recommended pick, undo")
check(os.path.isfile(os.path.join(w1.state, "removal", doc["hash"] + ".json")), "list saved under removal/<hash>.json")
check(rows[w1.ids["plugin"]]["recommended"] == "disable" and rows[w1.ids["skill"]]["recommended"] == "remove", "prefer disable where it exists")
q = [json.loads(x) for x in open(os.path.join(w1.state, "improve", "queue.jsonl"))]
check([r["item"] for r in q] == [w1.ids["unc"]], "adopt proposal only for the worth-having uncovered item (owner-marked)")
w1.plan()
q2 = open(os.path.join(w1.state, "improve", "queue.jsonl")).read().splitlines()
check(len(q2) == 1, "plan twice: adopt proposal not repeated")
check(w1.plan()["hash"] == doc["hash"], "same inventory gives the same list hash")
rc, out, err = w1.run(["plan"])
check(rc == 0 and "Nothing is changed" in out and doc["hash"] in out, "plain plan output names the hash")
check(not w1.backups(), "plan makes no backup")

# ================================================================ 2 apply is refused without a terminal, word, fresh list
snap = tree_sha(w1.home)
rc, out, err = w1.run(["apply", doc["hash"]])
check(rc == 6 and "terminal" in err, "apply without a terminal: rc 6 (%d %s)" % (rc, err))
pick(w1, doc, "skill", "remove")
rc, out, err = w1.run(["apply", doc["hash"]])
check(rc == 6, "apply with a pick but no terminal: still rc 6")
check(tree_sha(w1.home) == snap and not w1.backups(), "refused apply changed nothing and made no backup")
rc, out = w1.tty(["apply", doc["hash"]], word="yes")
check(rc == 6, "wrong word: rc 6 (%d)" % rc)
rc, out = w1.tty(["apply", doc["hash"]], word="")
check(rc == 6, "empty word: rc 6")
check(tree_sha(w1.home) == snap and not w1.backups(), "wrong word changed nothing and made no backup")
rc, out = w1.tty(["apply", doc["hash"]], word="remove", extra={"FX_SWITCH_ERR": "1"})
check(rc == 6 and tree_sha(w1.home) == snap and not w1.backups(), "delete switch lookup error: rc 6, nothing changed")
rc, out, err = w1.run(["apply", "nothex"])
check(rc == 6, "bad hash: rc 6")
rc, out, err = w1.run(["pick", doc["hash"], w1.ids["skill"], "delete"])
check(rc == 6, "pick rejects unknown pick words")
rc, out, err = w1.run(["pick", doc["hash"], w1.ids["guard"], "remove"])
check(rc == 3, "pick rejects an item that is not in the list")

# stale list
w1b = World("w1b")
d1 = w1b.plan()
pick(w1b, d1, "skill", "remove")
jw(os.path.join(w1b.state, "inventory", "keep.json"), {"ids": [w1b.ids["kept"], w1b.ids["command"]]})
snap = tree_sha(w1b.home)
rc, out = w1b.tty(["apply", d1["hash"]], word="remove")
check(rc == 6 and "out of date" in out, "stale list hash: rc 6 (%d)" % rc)
check(tree_sha(w1b.home) == snap and not w1b.backups(), "stale list changed nothing")

# no picks: nothing acts even with the right word
w1c = World("w1c")
d1c = w1c.plan()
snap = tree_sha(w1c.home)
rc, out = w1c.tty(["apply", d1c["hash"]], word="remove")
check(rc == 0 and "Nothing changed" in out, "apply with every pick at keep changes nothing")
check(tree_sha(w1c.home) == snap and not w1c.backups(), "no picks: no backup, no change")

# ================================================================ 3 file items: moved into backup, restored byte-identical
w2 = World("w2")
d2 = w2.plan()
skill_dir = os.path.join(w2.home, ".claude", "skills", "watchtests")
cmd_file = os.path.join(w2.home, ".claude", "commands", "autotest.md")
before_skill, before_cmd = tree_sha(skill_dir), tree_sha(cmd_file)
before_mode = os.stat(os.path.join(skill_dir, "notes", "a.txt")).st_mode & 0o777
pick(w2, d2, "skill", "remove")
pick(w2, d2, "command", "disable")
others = {k: sha(p) for k, p in (("settings", w2.settings_path), ("cj", w2.cj_path), ("plist", w2.plist))}
rc, out = w2.tty(["apply", d2["hash"]], word="remove")
check(rc == 0, "apply with typed word: rc 0 (%d) %s" % (rc, out))
check(not os.path.exists(skill_dir) and not os.path.exists(cmd_file), "picked file items are gone from their place")
bk = w2.backups()
check(len(bk) == 1, "one backup folder")
bdir = os.path.join(w2.state, "backups", bk[0])
check(oct(os.stat(bdir).st_mode & 0o777) == oct(0o700), "backup folder is 0700")
man = json.load(open(os.path.join(bdir, w2.ids["skill"], "manifest.json")))
check(all(k in man for k in ("path", "sha256", "mode", "kind", "restore")) and man["kind"] == "skill", "manifest has path, sha256, mode, kind, restore")
check(os.path.isfile(os.path.join(bdir, w2.ids["skill"], "data", "watchtests", "notes", "a.txt")), "files are in the backup")
check("owner-run" not in out, "file items need no owner-run line")
check(others == {k: sha(p) for k, p in (("settings", w2.settings_path), ("cj", w2.cj_path), ("plist", w2.plist))}, "unpicked items untouched")
check(w1.ids["skill"] == w2.ids["skill"], "ids are stable")
dec = [json.loads(x) for x in open(w2.env["FX_DECLOG"])]
check(len(dec) == 2 and {d["action"] for d in dec} == {"remove", "disable"} and all(d["type"] == "takeover" for d in dec), "one decision-log line per act")
evs = []
for fn in os.listdir(os.path.join(w2.state, "events")):
    evs += [json.loads(x) for x in open(os.path.join(w2.state, "events", fn))]
tk = [e for e in evs if e.get("event") == "tf.takeover"]
check(len(tk) == 2 and all("/" not in json.dumps(e) for e in tk), "one tf.takeover event per act, no paths")
rc, out, err = w2.run(["backups"])
check(rc == 0 and bk[0] in out, "backups lists the backup")
rc, out, err = w2.run(["restore", bk[0]])
check(rc == 0, "restore rc 0: %s %s" % (out, err))
check(tree_sha(skill_dir) == before_skill and tree_sha(cmd_file) == before_cmd, "restore is byte-identical")
check(os.stat(os.path.join(skill_dir, "notes", "a.txt")).st_mode & 0o777 == before_mode, "restore keeps the file mode")
rc, out, err = w2.run(["restore", bk[0]])
check(rc == 0 and "Already restored" in out, "second restore is harmless")
os.rename(cmd_file, cmd_file + ".x")
w3 = w2
rc, out, err = w3.run(["restore", "20200101T000000Z"])
check(rc == 3, "restore of an unknown backup: rc 3")
os.rename(cmd_file + ".x", cmd_file)
# restore refuses to overwrite
d2b = w2.plan()
pick(w2, d2b, "skill", "remove")
rc, out = w2.tty(["apply", d2b["hash"]], word="remove")
check(rc == 0 and not os.path.exists(skill_dir), "second removal works")
bk2 = [b for b in w2.backups() if b != bk[0]][0]
os.makedirs(skill_dir)
w(os.path.join(skill_dir, "mine.txt"), "newer\n")
rc, out, err = w2.run(["restore", bk2])
check(rc != 0 and os.path.exists(os.path.join(skill_dir, "mine.txt")) and not os.path.exists(os.path.join(skill_dir, "SKILL.md")),
      "restore never overwrites something already there")

# ================================================================ 4 config items: backup, one owner-run line, restore script
w4 = World("w4")
d4 = w4.plan()
for k, how in (("hook", "remove"), ("perm", "remove"), ("mcp", "remove"), ("cron", "disable"), ("launchd", "remove"),
               ("systemd", "disable"), ("plugin", "disable")):
    pick(w4, d4, k, how)
shas0 = {p: sha(p) for p in (w4.settings_path, w4.cj_path, w4.plist, w4.env["FX_CRON"])}
rc, out = w4.tty(["apply", d4["hash"]], word="remove")
check(rc == 0, "config apply rc 0 (%d) %s" % (rc, out))
lines = [x for x in out.replace("\r", "").splitlines() if x.startswith("owner-run:")]
check(len(lines) == 1 and lines[0].count("remove.sh") >= 1, "exactly one owner-run line: %s" % lines)
check(shas0 == {p: sha(p) for p in shas0}, "apply itself never edits settings, ~/.claude.json, plist or crontab")
check(not os.path.exists(w4.calls()) if False else w4.calls() == "", "apply itself runs no launchctl, systemctl or claude")
bk = w4.backups()
check(len(bk) == 1, "one backup folder (config)")
bdir = os.path.join(w4.state, "backups", bk[0])
rm, rs = os.path.join(bdir, "remove.sh"), os.path.join(bdir, "restore.sh")
check(os.access(rm, os.X_OK) and os.access(rs, os.X_OK), "remove.sh and restore.sh exist and are executable")
mh = json.load(open(os.path.join(bdir, w4.ids["hook"], "manifest.json")))
check(mh["fragment"]["hook"]["command"].startswith("sh /opt/x/loopguard.sh") and mh["sha256"] == shas0[w4.settings_path],
      "manifest keeps the masked JSON fragment and the source sha256")
check(mh["fragment"]["needs_owner"] is True, "a hook command the mask changed is marked restore-needs-owner")
mm = json.load(open(os.path.join(bdir, w4.ids["mcp"], "manifest.json")))["fragment"]
check(mm["env_keys"] == ["API_TOKEN"] and len(mm["env_sha"]["API_TOKEN"]) == 64 and "env" not in mm["server"],
      "MCP backup holds env key names and value hashes only")
import hashlib as _h
check(mm["env_sha"]["API_TOKEN"] == _h.sha256(CANARY[1].encode()).hexdigest(), "env value hash is sha256 of the value")
for root, _d, fns in os.walk(os.path.join(w4.state, "backups")):
    for fn in fns:
        raw = open(os.path.join(root, fn), "rb").read()
        for c in CANARY:
            check(c.encode() not in raw, "canary %s absent from backup file %s" % (c, fn))
check(oct(os.stat(os.path.join(bdir, w4.ids["mcp"], "manifest.json")).st_mode & 0o777) == oct(0o600), "manifest is 0600")
def run_script(*args):
    return w4.tty_cmd(["/bin/sh"] + list(args))
snap4 = {p: sha(p) for p in (w4.settings_path, w4.cj_path, w4.plist, w4.env["FX_CRON"])}
p = subprocess.run(["sh", rm], env=w4.env, cwd=w4.proj, capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)
check(p.returncode == 6 and snap4 == {q: sha(q) for q in snap4} and w4.calls() == "", "owner script without a terminal: rc 6, nothing changed")
p = subprocess.run(["sh", rs], env=w4.env, cwd=w4.proj, capture_output=True, text=True, timeout=60, stdin=subprocess.DEVNULL)
check(p.returncode == 6, "restore script without a terminal: rc 6")
rc, so = run_script(rm)
check(rc == 0, "remove.sh rc 0: %s" % so)
s_now = json.load(open(w4.settings_path))
check(len(s_now["hooks"]["PostToolUse"][0]["hooks"]) == 1 and s_now["hooks"]["PostToolUse"][0]["hooks"][0]["command"] == "sh /opt/x/other.sh",
      "only the picked hook left the settings")
check(s_now["hooks"]["PreToolUse"] == w4.settings["hooks"]["PreToolUse"] and s_now["model"] == "keep-me", "the guard hook and other settings stay")
check(s_now["permissions"]["allow"] == ["Bash(git push --force:*)"], "only the picked permission rule left")
cj_now = json.load(open(w4.cj_path))
check("codeidx" not in cj_now["mcpServers"] and "other" in cj_now["mcpServers"] and cj_now["numStartups"] == 5, "only the picked MCP server left")
check(open(w4.env["FX_CRON"]).read().splitlines() == ["#tf-takeover-disabled# */5 * * * * /opt/x/tunejob.sh", "0 1 * * * /opt/x/other.sh"],
      "cron line disabled by comment, other line kept")
check(not os.path.exists(w4.plist), "plist moved out")
calls = w4.calls()
check("launchctl bootout" in calls and "systemctl --user disable --now x-sup.timer" in calls and "claude plugin disable devtools@mkt" in calls,
      "launchd, systemd and plugin steps ran: %s" % calls)
rc, so = run_script(rm)
check(rc == 0, "remove.sh twice is harmless")
rc, so = run_script(rm, "--restore")
check(rc == 0, "remove.sh --restore rc 0: %s" % so)
want_s = json.loads(json.dumps(w4.settings))
del want_s["hooks"]["PostToolUse"][0]["hooks"][0]
check(json.load(open(w4.settings_path)) == want_s, "settings restored, except the hook that needs the owner")
check("restore needs owner" in so.lower() or "NEEDS-OWNER" in so or "put this entry back yourself" in so, "the hook restore says it needs the owner")
want_c = json.loads(json.dumps(w4.cj))
want_c["mcpServers"]["codeidx"]["env"] = {"API_TOKEN": ""}
check(json.load(open(w4.cj_path)) == want_c, "~/.claude.json restored with env names and empty values")
check("Re-enter these from your vault: env API_TOKEN" in so, "restore prints the names-only line")
check(CANARY[1] not in so and CANARY[0] not in so, "no secret value printed by restore")
so_restore = so
for fn in ("remove.sh", "restore.sh"):
    check(not any(c in open(os.path.join(bdir, fn)).read() for c in CANARY), "canary absent from " + fn)
check(open(w4.env["FX_CRON"]).read() == w4.cron0, "crontab restored")
check(sha(w4.plist) == shas0[w4.plist], "plist restored byte-identical")
calls = w4.calls()
check("launchctl bootstrap" in calls and "systemctl --user enable --now x-sup.timer" in calls and "claude plugin enable devtools@mkt" in calls,
      "restore re-enables launchd, systemd and plugin")
dec = open(w4.env["FX_DECLOG"]).read()
evraw = "".join(open(os.path.join(w4.state, "events", fn)).read() for fn in os.listdir(os.path.join(w4.state, "events")))
queue = open(os.path.join(w4.state, "improve", "queue.jsonl")).read()
planraw = open(os.path.join(w4.state, "removal", d4["hash"] + ".json")).read()
for c in CANARY:
    check(c not in out and c not in dec and c not in evraw and c not in queue and c not in planraw and c not in json.dumps(d4),
          "canary %s not in stdout, decision log, events, queue or list" % c)
check(CANARY[1] not in so and CANARY[1] not in lines[0], "canary not in script output")
rc, so2 = run_script(rs, w4.ids["hook"])
check(rc == 0, "restore.sh for one id rc 0")

# an entry changed after the backup is never deleted by the owner script
w8 = World("w8")
d8 = w8.plan()
pick(w8, d8, "mcp", "remove")
pick(w8, d8, "cron", "remove")
rc, out = w8.tty(["apply", d8["hash"]], word="remove")
check(rc == 0, "w8 apply rc 0")
cjx = json.load(open(w8.cj_path))
cjx["mcpServers"]["codeidx"]["args"] = ["serve", "--changed"]
jw(w8.cj_path, cjx)
w(w8.env["FX_CRON"], open(w8.env["FX_CRON"]).read().replace("tunejob.sh", "tunejob.sh --new"))
rm8 = os.path.join(w8.state, "backups", w8.backups()[0], "remove.sh")
rc, so = w8.tty_cmd(["/bin/sh", rm8])
check(rc == 1 and "changed since the backup" in so, "owner script reports entries that changed after the backup (rc 1): %s" % so)
check(json.load(open(w8.cj_path))["mcpServers"]["codeidx"]["args"] == ["serve", "--changed"], "the changed MCP entry stays")
check("tunejob.sh --new" in open(w8.env["FX_CRON"]).read(), "the changed cron line stays")
rc, so = w8.tty_cmd(["/bin/sh", rm8, "--restore"])
check(json.load(open(w8.cj_path))["mcpServers"]["codeidx"]["args"] == ["serve", "--changed"], "restore does not overwrite an entry the script never removed")

# piped word is not a terminal; broken tf-iface fails closed
w9 = World("w9")
d9 = w9.plan()
pick(w9, d9, "skill", "remove")
snap = tree_sha(w9.home)
p = subprocess.run([sys.executable, BIN, "apply", d9["hash"]], env=w9.env, cwd=w9.proj, input="remove\n", capture_output=True, text=True, timeout=60)
check(p.returncode == 6 and tree_sha(w9.home) == snap and not w9.backups(), "typed word on a pipe is not a terminal: rc 6, nothing changed")
w(w9.env["TF_IFACE"], "this is not python (\n")
rc, out = w9.tty(["apply", d9["hash"]], word="remove")
check(rc == 6 and tree_sha(w9.home) == snap and not w9.backups(), "tf-iface that cannot load: rc 6, nothing changed (%d)" % rc)
rc, out, err = w9.run(["plan"])
check(rc == 0 and "0 item(s)" in out, "tf-iface that cannot load: nothing counts as covered")
w(w9.env["TF_IFACE"], IFACE_SRC)

# near-miss fixtures through the real classifier: advice, not candidates
w10 = World("w10")
near = json.load(open(os.path.join(D, "tests/fixtures/v114-classify/k1near.json")))
jw(os.path.join(w10.fx, "jobs.json"), {"jobs": near["tierflow"], "rules": []})
jw(os.path.join(w10.state, "inventory", "items.json"), {"v": 1, "items": near["items"]})
cenv = dict(w10.env)
cenv["TF_CLASSIFY_JOBS"] = os.path.join(w10.fx, "jobs.json")
p = subprocess.run([sys.executable, os.path.join(D, "plugins/tierflow/bin/tf-classify"), "run", "--json"], env=cenv, cwd=w10.proj,
                   capture_output=True, text=True, timeout=60)
check(p.returncode == 0, "real tf-classify run rc 0: %s" % p.stderr)
clx = json.loads(p.stdout)
check(not any(c["exact"] for c in clx["clashes"]), "near-miss fixture has no exact clash")
p = subprocess.run([sys.executable, BIN, "plan", "--json"], env=cenv, cwd=w10.proj, capture_output=True, text=True, timeout=60)
check(p.returncode == 0 and json.loads(p.stdout)["rows"] == [], "near-miss fixture: the list is empty (default pick keep, nothing to act on)")

# other machines get one run-on-that-machine line
w5 = World("w5")
d5 = w5.plan()
jw(os.path.join(w5.state, "inventory", "abcdef123456.json"), {"machine": "abcdef123456", "items": [{"id": w5.ids["skill"]}]})
pick(w5, d5, "skill", "remove")
rc, out = w5.tty(["apply", d5["hash"]], word="remove")
ol = [x for x in out.replace("\r", "").splitlines() if "run on that machine" in x]
check(rc == 0 and len(ol) == 1 and "abcdef123456" in ol[0], "one run-on-that-machine line per other machine: %s" % ol)

# ================================================================ 5 adoption: old copy only after the PR shows MERGED
w6 = World("w6")
d6 = w6.plan()
check(w6.ids["unc"] not in {r["id"] for r in d6["rows"]}, "no adoption PR: old copy not listed")
qp = os.path.join(w6.state, "improve", "queue.jsonl")
rows6 = [json.loads(x) for x in open(qp)]
rows6.append({"id": "adopt:" + w6.ids["unc"], "type": "adopt", "item": w6.ids["unc"], "pr": "https://example.invalid/pr/7", "status": "pr-open"})
open(qp, "w").write("".join(json.dumps(r) + "\n" for r in rows6))
d6 = w6.plan()
check(w6.ids["unc"] not in {r["id"] for r in d6["rows"]}, "PR OPEN: old copy not listed")
check("gh pr view https://example.invalid/pr/7 --json state" in open(w6.env["FX_GHLOG"]).read(), "gh pr view --json state asked")
w(w6.env["FX_GHSTATE"], '{"state":"MERGED"}')
d6 = w6.plan()
r6 = {r["id"]: r for r in d6["rows"]}
check(w6.ids["unc"] in r6 and r6[w6.ids["unc"]]["basis"] == "adopted", "PR MERGED: old copy listed as adopted")
check(r6[w6.ids["unc"]]["pick"] == "keep" or d6["picks"][w6.ids["unc"]] == "keep", "adopted row still starts at keep")
w(w6.env["FX_GHSTATE"], "not json")
d6 = w6.plan()
check(w6.ids["unc"] not in {r["id"] for r in d6["rows"]}, "unreadable gh answer: not listed")
w(w6.env["FX_GHSTATE"], '{"state":"MERGED"}')

# ================================================================ 6 keep list, stub fallback, usage
rc, out, err = w6.run(["keep", w6.ids["skill"]])
check(rc == 0 and w6.ids["skill"] in json.load(open(os.path.join(w6.state, "inventory", "keep.json")))["ids"], "keep adds to inventory/keep.json")
check(w6.ids["skill"] not in {r["id"] for r in w6.plan()["rows"]}, "kept item leaves the list")
w7 = World("w7", iface=False)
d7 = w7.plan()
check(w7.ids["skill"] in {r["id"] for r in d7["rows"]}, "without tf-iface the stub covers() still answers (jobs.json)")
rc, out, err = w7.run([])
check(rc == 6, "no command: rc 6")
rc, out, err = w7.run(["bogus"])
check(rc == 6, "unknown command: rc 6")
shutil.rmtree(os.path.join(w7.state, "inventory"))
rc, out, err = w7.run(["plan"])
check(rc == 3, "no inventory yet: rc 3")
# ================================================================ 3b kept item: a skill folder with a .env stays in place, backup holds no secret value
KENV = "CANARYENVVAL42"
wk = World("wk")
skk = os.path.join(wk.home, ".claude", "skills", "withenv")
w(os.path.join(skk, "SKILL.md"), "---\nname: withenv\ndescription: reruns tests on save\n---\nbody\n")
w(os.path.join(skk, ".env"), "API_KEY=%s\n" % KENV, 0o600)
w(os.path.join(skk, "notes", "b.txt"), "plain\n")
wk.add("envskill", "skill", "user", "withenv", skk)
wk.write_inventory()
dk = wk.plan()
check(wk.ids["envskill"] in {r["id"] for r in dk["rows"]}, "kept: the skill with a .env is on the list")
env_before, skk_before = sha(os.path.join(skk, ".env")), tree_sha(skk)
other_dir = os.path.join(wk.home, ".claude", "skills", "watchtests")
other_before = tree_sha(other_dir)
pick(wk, dk, "envskill", "remove")
pick(wk, dk, "skill", "remove")
rc, out = wk.tty(["apply", dk["hash"]], word="remove")
check(rc == 0, "kept: apply rc 0 (%d) %s" % (rc, out))
check("Kept in place" in out and "withenv" in out, "kept: apply says the item was kept in place: %s" % out)
check(os.path.isfile(os.path.join(skk, ".env")) and sha(os.path.join(skk, ".env")) == env_before, "kept: the original .env is still in place, same bytes")
check(tree_sha(skk) == skk_before, "kept: the whole skill folder is untouched")
check(not os.path.exists(other_dir), "kept: the plain picked skill was moved into the backup")
bkk = wk.backups()
check(len(bkk) == 1, "kept: one backup folder")
bdk = os.path.join(wk.state, "backups", bkk[0])
mk = json.load(open(os.path.join(bdk, wk.ids["envskill"], "manifest.json")))
check(mk["restore"] == "kept" and any(x["name"].endswith(".env") and x["needs_owner"] for x in mk["needs_owner"]), "kept: manifest says kept and names .env (hash only)")
leak, seen = [], 0
for root, _d, fns in os.walk(os.path.join(wk.state, "backups")):
    for fn in fns:
        seen += 1
        if KENV.encode() in open(os.path.join(root, fn), "rb").read():
            leak.append(os.path.join(root, fn))
check(seen > 0 and not leak, "kept: no backup file holds the secret value (%s)" % leak)
check(not os.path.exists(os.path.join(bdk, wk.ids["envskill"], "data", "withenv", ".env")), "kept: the backup has no .env file")
check(KENV not in out and KENV not in json.dumps(mk), "kept: apply output and manifest hold no secret value")
rc, out, err = wk.run(["restore", bkk[0]])
check(rc == 0, "kept: restore rc 0: %s %s" % (out, err))
check("Kept in place, nothing to restore" in out, "kept: restore says nothing to restore for the kept item")
check(tree_sha(other_dir) == other_before, "kept: restore brings the plain skill back byte-identical")
check(tree_sha(skk) == skk_before and sha(os.path.join(skk, ".env")) == env_before, "kept: after restore the .env item is unchanged")

# the real tf-iface (when present next to the tool). Its covers() is real: only jobs whose own check passes here are listed.
if os.path.isfile(os.path.join(D, "plugins/tierflow/bin/tf-iface")):
    w11 = World("w11", iface="real")
    d11 = w11.plan()
    ids11 = {r["id"] for r in d11["rows"]}
    check(w11.ids["plugin"] in ids11, "real tf-iface: covers() lists the plugin item (tf-arbiter check passes)")
    check(w11.ids["guard"] not in ids11 and w11.ids["kept"] not in ids11, "real tf-iface: never-listed items stay out")
    pick(w11, d11, "plugin", "disable")
    snap = tree_sha(w11.home)
    rc, out = w11.tty(["apply", d11["hash"]], word="remove")
    check(rc in (0, 6), "real tf-iface: apply is done or refused, never half-done (rc %d)" % rc)
    after = {k: v for k, v in tree_sha(w11.home).items() if ".tierflow" not in k}
    check(after == {k: v for k, v in snap.items() if ".tierflow" not in k} and w11.calls() == "", "real tf-iface: apply edits nothing itself")
    if rc == 0:
        check(len([x for x in out.replace("\r", "").splitlines() if x.startswith("owner-run:")]) == 1, "real tf-iface: one owner-run line")
    else:
        check(not w11.backups(), "real tf-iface: a refusal made no backup")
    print("real tf-iface apply rc=%d" % rc)
print("v114-takeover: %d checks ok" % n)
