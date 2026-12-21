#!/usr/bin/env python3
"""v114 live clash catch checks (hooks/tf-clash.py). argv: repo_root work_dir. TF_STATE, HOME, TF_TEST set by the caller."""
import glob
import hashlib
import json
import os
import subprocess
import sys
import time

D, W = sys.argv[1], sys.argv[2]
HOOK = os.path.join(D, "plugins/tierflow/hooks/tf-clash.py")
STATE = os.environ["TF_STATE"]
n = 0


def check(cond, msg):
    global n
    if not cond:
        print("FAIL: " + msg)
        sys.exit(1)
    n += 1


def sha16(t):
    return hashlib.sha256(t.encode()).hexdigest()[:16]


def run(mode, inp, env=None, raw=None):
    e = dict(os.environ)
    e.update(env or {})
    data = raw if raw is not None else json.dumps(inp)
    p = subprocess.run([sys.executable, HOOK, mode], input=data.encode(), capture_output=True, env=e, timeout=30)
    return p.returncode, p.stdout.decode(), p.stderr.decode()


def edit(sid, path, agent=None, tool="Edit", cwd=None, env=None):
    inp = {"session_id": sid, "cwd": cwd or W, "tool_name": tool, "tool_input": {"file_path": path}}
    if agent:
        inp["agent_id"] = agent
    return run("pre", inp, env)


def bash(sid, cmd, cwd, agent=None):
    inp = {"session_id": sid, "cwd": cwd, "tool_name": "Bash", "tool_input": {"command": cmd}}
    if agent:
        inp["agent_id"] = agent
    return run("pre", inp)


def beat(sid, agent=None, age=0, pid=None):
    key = sid + ("." + agent if agent else "")
    d = os.path.join(STATE, "heartbeats")
    os.makedirs(d, exist_ok=True)
    with open(os.path.join(d, key + ".json"), "w") as f:
        json.dump({"sid": sid, "pid": pid or LIVE.pid, "last_beat": time.time() - age}, f)


def claims():
    return [json.load(open(p)) for p in glob.glob(os.path.join(STATE, "clash/claims/*.json"))]


def events():
    out = []
    for p in sorted(glob.glob(os.path.join(STATE, "events/*.jsonl"))):
        out += [json.loads(l) for l in open(p) if l.strip()]
    return [e for e in out if e.get("event") == "tf.clash"]


def reset():
    subprocess.run(["rm", "-rf", os.path.join(STATE, "clash"), os.path.join(STATE, "events"),
                    os.path.join(STATE, "heartbeats"), os.path.join(STATE, "preset.json")])


def set_claim_age(age):
    for p in glob.glob(os.path.join(STATE, "clash/claims/*.json")):
        c = json.load(open(p))
        c["ts"] = time.time() - age
        json.dump(c, open(p, "w"))


LIVE = subprocess.Popen(["sleep", "300"])
try:
    F = os.path.join(W, "work", "a.txt")
    os.makedirs(os.path.dirname(F), exist_ok=True)
    open(F, "w").write("x\n")
    fkey = sha16(os.path.realpath(F))

    # --- no match, silent, fast
    rc, out, _ = run("pre", {"session_id": "A", "cwd": W, "tool_name": "Read", "tool_input": {"file_path": F}})
    check(rc == 0 and out == "", "Read: silent")
    rc, out, _ = bash("A", "ls -la", W)
    check(rc == 0 and out == "" and not os.path.exists(os.path.join(STATE, "clash")), "Bash ls: silent, no claim dir")
    rc, out, _ = run("pre", None, raw="not json")
    check(rc == 0 and out == "", "bad stdin: silent rc 0")
    rc, out, _ = run("bogus", {})
    check(rc == 0 and out == "", "unknown mode: silent")

    # --- first writer claims, second warns
    reset()
    beat("A")
    rc, out, _ = edit("A", F)
    check(rc == 0 and out == "", "first writer silent")
    cl = [c for c in claims() if c["kind"] == "file"]
    check(len(cl) == 1 and cl[0]["sid"] == "A" and cl[0]["trace"] == sha16("A") and "ts" in cl[0] and "agent_id" in cl[0],
          "claim record fields")
    check(os.path.isfile(os.path.join(STATE, "clash/claims", fkey + ".json")), "claim file named by sha256(realpath)[:16]")
    rc, out, _ = edit("A", F)
    check(out == "", "same holder again: no clash")
    rc, out, _ = edit("B", F)
    o = json.loads(out)
    check(rc == 0 and sha16("A") in o["hookSpecificOutput"]["additionalContext"], "second writer: warn names peer trace")
    check(o["hookSpecificOutput"]["hookEventName"] == "PreToolUse"
          and "permissionDecision" not in o["hookSpecificOutput"], "warn is not a decision")
    ev = [e for e in events() if e["verdict"] == "warn" and e["kind"] == "file"]
    check(len(ev) == 1 and ev[0]["repeat_hash"] == fkey and ev[0]["peer"] == sha16("A")
          and ev[0]["session_id"] == "B" and ev[0]["trace_id"] == sha16("B"), "tf.clash warn event fields")
    check(F not in json.dumps(ev) and os.path.dirname(F) not in json.dumps(ev), "event holds no path")
    check(any(c["sid"] == "A" for c in claims() if c["kind"] == "file"), "first holder keeps the claim")

    # --- tools: every edit tool counts, relative path resolves through cwd, symlink shares the key
    for t in ("Write", "MultiEdit"):
        rc, out, _ = edit("B", F, tool=t)
        check("additionalContext" in out, t + " warns")
    rc, out, _ = run("pre", {"session_id": "B", "cwd": W, "tool_name": "NotebookEdit",
                             "tool_input": {"notebook_path": F}})
    check("additionalContext" in out, "NotebookEdit warns")
    rc, out, _ = run("pre", {"session_id": "B", "cwd": os.path.dirname(F), "tool_name": "Edit",
                             "tool_input": {"file_path": "a.txt"}})
    check("additionalContext" in out, "relative path resolves via cwd")
    L = os.path.join(W, "work", "link.txt")
    os.symlink(F, L)
    rc, out, _ = edit("B", L)
    check("additionalContext" in out, "symlink same realpath: clash")
    rc, out, _ = edit("B", os.path.join(W, "work", "other.txt"))
    check(out == "", "different file: no clash")

    # --- same session, different agent id clashes; same pair does not
    rc, out, _ = edit("A", F, agent="sub1")
    check("additionalContext" in out, "subagent of the holder session is another agent")
    beat("A", agent="sub1")
    reset_claims_ok = True

    # --- careful preset denies the second writer
    json.dump({"preset": "careful"}, open(os.path.join(STATE, "preset.json"), "w"))
    rc, out, _ = edit("B", F)
    o = json.loads(out)
    check(rc == 0 and "permissionDecision" not in o["hookSpecificOutput"]
          and "another agent" in o["hookSpecificOutput"]["additionalContext"], "careful: soft warning since 1.21 (no deny)")
    check(any(e["verdict"] == "warn" for e in events()) and not any(e["verdict"] == "deny" for e in events()), "tf.clash warn event, no deny")
    rc, out, _ = edit("A", F)
    check(out == "", "careful: the holder is never blocked")
    json.dump({"preset": "normal"}, open(os.path.join(STATE, "preset.json"), "w"))
    rc, out, _ = edit("B", F)
    check("additionalContext" in out and "permissionDecision" not in out, "normal: warn only")
    open(os.path.join(STATE, "preset.json"), "w").write("garbage")
    rc, out, _ = edit("B", F)
    check("additionalContext" in out and "deny" not in out, "damaged preset reads as warn")

    # --- not live: stale claim, stale heartbeat, dead pid, no heartbeat
    for label, setup in (("stale claim", lambda: set_claim_age(700)),
                         ("stale heartbeat", lambda: beat("A", age=400)),
                         ("dead pid", lambda: beat("A", pid=2 ** 22 + 12345)),
                         ("no heartbeat", lambda: os.unlink(os.path.join(STATE, "heartbeats/A.json")))):
        reset()
        beat("A")
        edit("A", F)
        setup()
        rc, out, _ = edit("B", F)
        check(rc == 0 and out == "", label + ": no clash")
        check([c["sid"] for c in claims() if c["kind"] == "file"] == ["B"], label + ": claim taken over")

    # --- stop / subagent-stop release
    reset()
    beat("A")
    beat("A", agent="sub1")
    F2 = os.path.join(W, "work", "b.txt")
    edit("A", F)
    edit("A", F2, agent="sub1")
    rc, out, _ = run("subagent-stop", {"session_id": "A", "agent_id": "sub1"})
    check(rc == 0 and out == "", "subagent-stop silent")
    left = [c for c in claims() if c["kind"] == "file"]
    check(len(left) == 1 and left[0]["agent_id"] == "", "subagent-stop releases only that agent's claims")
    rc, out, _ = run("subagent-stop", {"session_id": "A"})
    check(len([c for c in claims() if c["kind"] == "file"]) == 1, "subagent-stop without agent id releases nothing")
    rc, out, _ = edit("A", F2)
    check(out == "", "parent after its finished subagent: no clash")
    rc, out, _ = run("stop", {"session_id": "A"})
    check(rc == 0 and out == "" and not [c for c in claims() if c["sid"] == "A"], "stop releases the session")
    rc, out, _ = edit("B", F)
    check(out == "", "after stop the file is free")
    set_claim_age(7200)
    run("stop", {"session_id": "Z"})
    check(claims() == [], "stop sweeps claims older than 1 h")

    # --- branch claims: plain repo, worktree .git file, detached
    reset()
    R = os.path.join(os.path.realpath(W), "repo")  # the hook keys on realpath (macOS /var -> /private/var)
    os.makedirs(os.path.join(R, ".git"))
    open(os.path.join(R, ".git/HEAD"), "w").write("ref: refs/heads/feat/x\n")
    os.makedirs(os.path.join(R, "src"))
    ra, rb = os.path.join(R, "src/a.py"), os.path.join(R, "src/b.py")
    beat("A")
    beat("B")
    rc, out, _ = edit("A", ra)
    check(out == "", "branch: first writer silent")
    bk = [c for c in claims() if c["kind"] == "branch"]
    check(len(bk) == 1 and bk[0]["branch"] == "feat/x", "branch claim holds the branch from .git/HEAD")
    check(os.path.isfile(os.path.join(STATE, "clash/claims", sha16(R + "|feat/x") + ".json")),
          "branch key = sha256(repo_root|branch)[:16]")
    rc, out, _ = edit("B", rb)
    o = json.loads(out)
    check("branch feat/x" in o["hookSpecificOutput"]["additionalContext"], "different file, same branch: warn")
    check([e["kind"] for e in events()] == ["branch"] and events()[0]["repeat_hash"] == sha16(R + "|feat/x"),
          "branch event kind + key")
    json.dump({"preset": "careful"}, open(os.path.join(STATE, "preset.json"), "w"))
    rc, out, _ = edit("B", rb)
    check("additionalContext" in out and "deny" not in out, "careful: branch clash only warns")
    os.unlink(os.path.join(STATE, "preset.json"))
    # worktree: .git is a file pointing at a gitdir
    WT, GD = os.path.join(W, "wt"), os.path.join(W, "gitdirs", "wt")
    os.makedirs(WT)
    os.makedirs(GD)
    open(os.path.join(WT, ".git"), "w").write("gitdir: %s\n" % GD)
    open(os.path.join(GD, "HEAD"), "w").write("ref: refs/heads/wt-branch\n")
    edit("A", os.path.join(WT, "f1"))
    rc, out, _ = edit("B", os.path.join(WT, "f2"))
    check("branch wt-branch" in out, "worktree .git file followed to gitdir")
    DT = os.path.join(W, "detached")
    os.makedirs(os.path.join(DT, ".git"))
    open(os.path.join(DT, ".git/HEAD"), "w").write("0123456789abcdef0123456789abcdef01234567\n")
    edit("A", os.path.join(DT, "f1"))
    check(any(c.get("branch", "").startswith("detached@0123456789ab") for c in claims()), "detached HEAD handled")

    # --- Bash: only git checkout|switch|commit|push touch the branch claim, warn only
    reset()
    beat("A")
    beat("B")
    edit("A", ra)
    for cmd in ("git status", "git log --oneline", "echo git", "ls"):
        rc, out, _ = bash("B", cmd, R)
        check(out == "", "Bash %r: nothing" % cmd)
    check([c["sid"] for c in claims() if c["kind"] == "branch"] == ["A"], "non-matching git leaves claims alone")
    for cmd in ("git commit -m x", "git push origin feat/x", "cd . && git commit -am y", "git -C . push"):
        rc, out, _ = bash("B", cmd, R)
        o = json.loads(out)
        check("permissionDecision" not in o["hookSpecificOutput"] and "branch feat/x" in o["hookSpecificOutput"]["additionalContext"],
              "Bash %r: warn on the held branch" % cmd)
    json.dump({"preset": "careful"}, open(os.path.join(STATE, "preset.json"), "w"))
    rc, out, _ = bash("B", "git commit -m x", R)
    check("deny" not in out and "additionalContext" in out, "Bash git under careful: warn only")
    os.unlink(os.path.join(STATE, "preset.json"))
    rc, out, _ = bash("B", "git checkout -b newbranch", R)
    check(out == "" and any(c.get("branch") == "newbranch" and c["sid"] == "B" for c in claims()),
          "git checkout -b claims the new branch")
    rc, out, _ = bash("B", "git switch feat/x", R)
    check("branch feat/x" in out, "git switch targets the named branch")
    rc, out, _ = bash("B", "git commit -m x", os.path.join(W, "work"))
    check(out == "", "Bash git outside a repo: nothing")

    # --- fail open
    reset()
    rc, out, _ = edit("A", F, env={"TF_CLASH_CRASH": "1"})
    check(rc == 0 and "tf-clash" in json.loads(out)["systemMessage"] and "hookSpecificOutput" not in json.loads(out),
          "internal error: one warning, rc 0")
    bad = os.path.join(W, "badstate")
    open(bad, "w").write("i am a file")
    rc, out, _ = edit("A", F, env={"TF_STATE": bad})
    check(rc == 0 and "deny" not in out, "unwritable state: rc 0, no deny")
    rc, out, _ = run("stop", {"session_id": "A"}, env={"TF_STATE": bad})
    check(rc == 0 and out == "", "stop with bad state: silent")
    rc, out, _ = run("pre", {"session_id": "A", "cwd": W, "tool_name": "Edit", "tool_input": "oops"})
    check(rc == 0 and out == "", "tool_input not a dict: silent")
    rc, out, _ = run("pre", {"cwd": W, "tool_name": "Edit", "tool_input": {"file_path": F}})
    check(rc == 0 and out == "", "no session id: silent")

    # --- session-start: in-process check, detached spawn only on change
    reset()
    inv_ok = os.path.join(W, "inv_check_ok")
    open(inv_ok, "w").write("def check():\n    return 0\n")
    inv_chg = os.path.join(W, "inv_check_chg")
    open(inv_chg, "w").write("def check():\n    return 10\n")
    inv_fp = os.path.join(W, "inv_fp")
    open(inv_fp, "w").write("def fingerprint():\n    return 'abc'\n")
    log = os.path.join(W, "spawn.log")
    e = {"TF_CLASH_SPAWN_LOG": log}
    rc, out, _ = run("session-start", {"session_id": "A"}, {**e, "TF_CLASH_INVENTORY": inv_ok})
    check(rc == 0 and out == "" and not os.path.exists(log), "session-start unchanged: no spawn")
    rc, out, _ = run("session-start", {"session_id": "A"}, {**e, "TF_CLASH_INVENTORY": inv_chg})
    check(rc == 0 and out == "" and open(log).read().count("\n") == 1, "session-start changed: one spawn")
    os.unlink(log)
    run("session-start", {"session_id": "A"}, {**e, "TF_CLASH_INVENTORY": inv_fp})
    check(os.path.exists(log), "fingerprint-only module: first run counts as changed")
    os.unlink(log)
    run("session-start", {"session_id": "A"}, {**e, "TF_CLASH_INVENTORY": inv_fp})
    check(not os.path.exists(log), "fingerprint unchanged: no spawn")
    rc, out, _ = run("session-start", {"session_id": "A"}, {**e, "TF_CLASH_INVENTORY": os.path.join(W, "nope")})
    check(rc == 0 and out == "" and not os.path.exists(log), "inventory missing: silent")
    inv_bad = os.path.join(W, "inv_bad")
    open(inv_bad, "w").write("raise RuntimeError('x')\n")
    rc, out, _ = run("session-start", {"session_id": "A"}, {**e, "TF_CLASH_INVENTORY": inv_bad})
    check(rc == 0 and out == "" and not os.path.exists(log), "inventory import error: silent, rc 0")
    src = open(HOOK).read()
    check("subprocess.run" not in src and "os.system" not in src and "os.popen" not in src, "no blocking subprocess in hook")

    # --- speed: non-matching calls (hook time minus bare interpreter start-up)
    def avg(argv, inp, k=20):
        data = json.dumps(inp).encode()
        t = time.perf_counter()
        for _ in range(k):
            subprocess.run(argv, input=data, capture_output=True)
        return (time.perf_counter() - t) / k * 1000
    base = avg([sys.executable, "-c", "pass"], {})
    for label, inp in (("Read", {"session_id": "A", "cwd": W, "tool_name": "Read", "tool_input": {"file_path": F}}),
                       ("Bash ls", {"session_id": "A", "cwd": W, "tool_name": "Bash", "tool_input": {"command": "ls"}})):
        hook = avg([sys.executable, HOOK, "pre"], inp)
        check(hook - base < 20, "%s: hook %.1f ms vs bare python %.1f ms (limit +20)" % (label, hook, base))
finally:
    LIVE.kill()
    LIVE.wait()
print("v114-clash: %d checks passed" % n)
