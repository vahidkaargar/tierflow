#!/usr/bin/env python3
"""tierflow clash hook: catches two agents on the same file or the same branch, live. Python 3.9+, stdlib only.

Usage: tf-clash.py session-start|pre|stop|subagent-stop      (hook JSON on stdin)

  session-start   loads the sibling bin/tf-inventory in-process (no subprocess). When its fingerprint changed,
                  spawns one detached `tf-inventory scan --quiet` then `tf-classify run`, and returns.
  pre             PreToolUse for Edit|Write|MultiEdit|NotebookEdit (file claim + branch claim) and Bash (only
                  git checkout|switch|commit|push: refreshes the branch claim, warns only).
  stop            releases every claim of this session.
  subagent-stop   releases the claims of that one subagent (session id + agent id).

Claims: $TF_STATE/clash/claims/<key>.json  {kind, sid, agent_id, trace, ts, branch?}. File key = sha256(realpath)[:16];
branch key = sha256(repo_root|branch)[:16]; the branch is read from .git/HEAD (a worktree .git file is followed to its
gitdir). No git subprocess.
Clash = the claim holder differs from this agent in session id or agent id, the claim is younger than 10 min, the
holder's heartbeat is fresh (5 min) and its pid is alive. Default: warn (additionalContext). With the careful preset
($TF_STATE/preset.json) a FILE clash is denied; a branch clash only ever warns (parallel agents on one checkout would
otherwise all be blocked). The first holder keeps the claim; the second writer is warned on every edit.
Event: tf.clash with verdict warn|deny, repeat_hash = key, peer = the other trace id. No path, no tool text.

Stated limits: edits made through Bash are invisible; a parent and its own finished subagent editing in turn is not a
clash (subagent-stop releases the claims). A parent that waits on a live subagent is a clash holder until its
heartbeat goes stale.

Fails open: any internal error prints one warning (systemMessage) and exits 0. Never blocks on its own failure.
Test seams (only with TF_TEST=1): TF_CLASH_INVENTORY (inventory module path), TF_CLASH_SPAWN_LOG (append instead of
spawning), TF_CLASH_CRASH (raise inside the hook).
Env: TF_STATE (default ~/.claude/tierflow).
"""
import os
import sys

sys.dont_write_bytecode = True

MAX_IN = 8 * 1024 * 1024
CLAIM_TTL = 600          # a claim older than this is stale
HB_FRESH = 300           # the holder's heartbeat must be newer than this
SWEEP_AGE = 3600         # stop sweeps claims older than this
EDIT_TOOLS = ("Edit", "Write", "MultiEdit", "NotebookEdit")
PRE_HINTS = (b"Edit", b"Write", b"git")   # cheap prefilter: anything else exits before json is imported
SAFE_CH = frozenset("abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")


def state_dir():
    return os.environ.get("TF_STATE") or os.path.expanduser("~/.claude/tierflow")


def seam(name):
    if not os.environ.get(name):
        return None
    sys.path.insert(0, os.path.join(os.path.dirname(os.path.realpath(__file__)), "..", "bin"))
    try:
        import tf_gate  # one gate for every test seam; missing => seams off
    except ImportError:
        return None
    return tf_gate.seam(name)


def sha16(text):
    import hashlib
    return hashlib.sha256(text.encode("utf-8", "replace")).hexdigest()[:16]


def safe_id(sid):
    """Same mapping as tf-events safe_id: itself when plain, else a short hash."""
    s = str(sid) if sid is not None else ""
    if s and len(s) <= 64 and s[0].isalnum() and all(c in SAFE_CH for c in s):
        return s
    import hashlib
    return "h" + hashlib.sha256(s.encode("utf-8", "replace")).hexdigest()[:16]


def s_of(v):
    return v if isinstance(v, str) else ""


def read_json(path, limit=65536):
    import json
    try:
        with open(path, "rb") as f:
            data = f.read(limit)
        v = json.loads(data)
        return v if isinstance(v, dict) else None
    except (OSError, ValueError):
        return None


def write_atomic(path, obj):
    import json
    tmp = "%s.%d.tmp" % (path, os.getpid())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    try:
        os.write(fd, json.dumps(obj, separators=(",", ":")).encode("utf-8"))
    finally:
        os.close(fd)
    os.replace(tmp, path)


def claims_dir():
    d = os.path.join(state_dir(), "clash", "claims")
    os.makedirs(d, mode=0o700, exist_ok=True)
    return d


def pid_alive(pid):
    try:
        pid = int(pid)
        if pid <= 1:
            return False
        os.kill(pid, 0)
    except ProcessLookupError:
        return False
    except (OSError, ValueError, OverflowError, TypeError):
        pass
    return True


def is_num(v):
    return isinstance(v, (int, float)) and not isinstance(v, bool)


def holder_live(c, me, now):
    """True when claim c belongs to another agent that is demonstrably still working."""
    if not isinstance(c, dict):
        return False
    sid, aid = s_of(c.get("sid")), s_of(c.get("agent_id"))
    if (sid, aid) == me:
        return False
    ts = c.get("ts")
    if not is_num(ts) or now - ts > CLAIM_TTL or ts > now + 60:
        return False
    key = safe_id(sid) + ("." + safe_id(aid) if aid else "")
    hb = read_json(os.path.join(state_dir(), "heartbeats", key + ".json"))
    if not hb or not is_num(hb.get("last_beat")) or now - hb["last_beat"] > HB_FRESH:
        return False
    return pid_alive(hb.get("pid"))


def take_claim(kind, key, me, trace, now, extra=None):
    """Claim key for me. Returns the peer's trace id when another live agent holds it, else None."""
    path = os.path.join(claims_dir(), key + ".json")
    rec = {"kind": kind, "sid": me[0], "agent_id": me[1], "trace": trace, "ts": round(now, 3)}
    if extra:
        rec.update(extra)
    old = read_json(path)
    if old is not None and holder_live(old, me, now):
        return s_of(old.get("trace")) or "unknown"
    if old is None and not os.path.exists(path):
        try:
            import json
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            try:
                os.write(fd, json.dumps(rec, separators=(",", ":")).encode("utf-8"))
            finally:
                os.close(fd)
            return None
        except FileExistsError:
            old = read_json(path)
            if old is not None and holder_live(old, me, now):
                return s_of(old.get("trace")) or "unknown"
    write_atomic(path, rec)
    return None


def find_repo(start):
    """(repo_root, gitdir) for the folder holding start, or None. Follows a worktree .git file."""
    d = start
    for _ in range(40):
        g = os.path.join(d, ".git")
        if os.path.isdir(g):
            return d, g
        if os.path.isfile(g):
            try:
                with open(g, "rb") as f:
                    line = f.read(4096).decode("utf-8", "replace").strip()
            except OSError:
                return None
            if line.startswith("gitdir:"):
                gd = line[7:].strip()
                if not os.path.isabs(gd):
                    gd = os.path.normpath(os.path.join(d, gd))
                return d, gd
            return None
        up = os.path.dirname(d)
        if up == d:
            return None
        d = up
    return None


def head_branch(gitdir):
    try:
        with open(os.path.join(gitdir, "HEAD"), "rb") as f:
            head = f.read(512).decode("utf-8", "replace").strip()
    except OSError:
        return None
    if head.startswith("ref:"):
        ref = head[4:].strip()
        return ref[11:] if ref.startswith("refs/heads/") else ref
    return "detached@" + head[:12] if head else None


def log_event(inp, trace, verdict, key, peer, kind, tool, now, aid):
    import json
    import time
    rec = {"ts": round(now, 3), "v": 1, "event": "tf.clash", "session_id": s_of(inp.get("session_id")),
           "trace_id": trace, "agent": s_of(inp.get("agent_type")) or ("subagent" if aid else "main"),
           "tool": tool, "verdict": verdict, "repeat_hash": key, "peer": peer, "kind": kind, "status": "ok"}
    d = os.path.join(state_dir(), "events")
    os.makedirs(d, mode=0o700, exist_ok=True)
    fd = os.open(os.path.join(d, time.strftime("%Y-%m-%d", time.localtime(now)) + ".jsonl"),
                 os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, (json.dumps(rec, separators=(",", ":")) + "\n").encode("utf-8"))
    finally:
        os.close(fd)


def _policy():
    """policy/tf_policy.py (1.21 soft gates), loaded on demand. None when it cannot load."""
    try:
        import importlib.util
        p = os.path.join(os.path.dirname(os.path.realpath(__file__)), "..", "policy", "tf_policy.py")
        sp = importlib.util.spec_from_file_location("tf_policy_hook", os.path.normpath(p))
        m = importlib.util.module_from_spec(sp)
        sp.loader.exec_module(m)
        return m
    except BaseException:  # noqa: BLE001
        return None


def careful():
    p = read_json(os.path.join(state_dir(), "preset.json"), 4096)
    return bool(p) and p.get("preset") == "careful"


def emit(out):
    import json
    sys.stdout.write(json.dumps(out))
    sys.stdout.flush()


def git_target(cmd, cwd):
    """For `git checkout|switch|commit|push ...` in cmd: (verb, target_branch or None); None when not such a command."""
    import re
    m = re.search(r"(?:^|[;&|(])\s*git\s+(?:-C\s+\S+\s+)?(checkout|switch|commit|push)\b(.*)", cmd, re.S)
    if not m:
        return None
    verb, rest = m.group(1), m.group(2).split("\n")[0].split(";")[0].split("&")[0].split("|")[0].split()
    target = None
    if verb in ("checkout", "switch"):
        i = 0
        while i < len(rest):
            t = rest[i]
            if t == "--":
                break
            if t in ("-b", "-B", "-c", "-C") and i + 1 < len(rest):
                target = rest[i + 1]
                break
            if verb == "switch" and not t.startswith("-"):
                target = t
                break
            i += 1
        if target is not None and not re.match(r"^[A-Za-z0-9._/-]{1,200}$", target):
            target = None
    return verb, target


def handle_pre(inp, now):
    tool = s_of(inp.get("tool_name"))
    ti = inp.get("tool_input")
    if not isinstance(ti, dict):
        return
    if seam("TF_CLASH_CRASH"):
        raise RuntimeError("seam crash")
    sid, aid, cwd = s_of(inp.get("session_id")), s_of(inp.get("agent_id")), s_of(inp.get("cwd"))
    if not sid:
        return
    me = (sid, aid)
    trace = sha16(sid)
    msgs, deny_msg = [], None
    if tool in EDIT_TOOLS:
        p = ti.get("file_path") or ti.get("notebook_path")
        if not isinstance(p, str) or not p:
            return
        p = os.path.expanduser(p)
        if not os.path.isabs(p):
            p = os.path.join(cwd or os.getcwd(), p)
        rp = os.path.realpath(p)
        fkey = sha16(rp)
        peer = take_claim("file", fkey, me, trace, now)
        if peer is not None:
            verdict = "warn"   # 1.21: a clash is SOFT in every preset (the careful preset used to deny)
            log_event(inp, trace, verdict, fkey, peer, "file", tool, now, aid)
            msgs.append("TierFlow clash: another agent (trace %s) is editing %s right now. Check before you "
                        "write: you may overwrite its work." % (peer, os.path.basename(rp)))
        if deny_msg is None:
            repo = find_repo(os.path.dirname(rp))
            if repo:
                br = head_branch(repo[1])
                if br:
                    bkey = sha16(repo[0] + "|" + br)
                    bpeer = take_claim("branch", bkey, me, trace, now, {"branch": br})
                    if bpeer is not None:
                        log_event(inp, trace, "warn", bkey, bpeer, "branch", tool, now, aid)
                        msgs.append("TierFlow clash: another agent (trace %s) is working on branch %s in this "
                                    "repo. Keep your edits apart or use a worktree." % (bpeer, br))
    elif tool == "Bash":
        cmd = ti.get("command")
        if not isinstance(cmd, str) or "git" not in cmd:
            return
        gt = git_target(cmd, cwd)
        if gt is None or not cwd:
            return
        repo = find_repo(cwd)
        if not repo:
            return
        br = gt[1] or head_branch(repo[1])
        if not br:
            return
        bkey = sha16(repo[0] + "|" + br)
        bpeer = take_claim("branch", bkey, me, trace, now, {"branch": br})
        if bpeer is not None:
            log_event(inp, trace, "warn", bkey, bpeer, "branch", tool, now, aid)
            msgs.append("TierFlow clash: another agent (trace %s) is working on branch %s in this repo."
                        % (bpeer, br))
    else:
        return
    if deny_msg:
        emit({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                     "permissionDecisionReason": deny_msg}})
    elif msgs:
        text = " ".join(msgs)
        try:
            pol = _policy()
            if pol is not None:
                pol.log_decision(state_dir(), "tf-clash", tool, s_of(inp.get("session_id")), "", sha16(text))
        except BaseException:  # noqa: BLE001
            pass
        emit({"systemMessage": text,
              "hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": text}})


def handle_release(inp, now, sub):
    sid, aid = s_of(inp.get("session_id")), s_of(inp.get("agent_id"))
    if not sid or (sub and not aid):
        return
    d = os.path.join(state_dir(), "clash", "claims")
    try:
        entries = list(os.scandir(d))[:2000]
    except OSError:
        return
    for e in entries:
        if not e.name.endswith(".json"):
            continue
        c = read_json(e.path)
        if c is None:
            continue
        mine = s_of(c.get("sid")) == sid and (not sub or s_of(c.get("agent_id")) == aid)
        old = is_num(c.get("ts")) and now - c["ts"] > SWEEP_AGE
        if mine or old:
            try:
                os.unlink(e.path)
            except OSError:
                pass


def laptop_skips_scan():
    """B3: a laptop (machine.json role) does not scan at session start unless inventory.json says scan_on_laptop: true."""
    if (read_json(os.path.join(state_dir(), "machine.json")) or {}).get("role") != "laptop":
        return False
    return (read_json(os.path.join(state_dir(), "inventory.json")) or {}).get("scan_on_laptop") is not True


def handle_session_start(inp, now):
    if laptop_skips_scan():
        return
    here = os.path.dirname(os.path.abspath(__file__))
    inv = seam("TF_CLASH_INVENTORY") or os.path.join(here, "..", "bin", "tf-inventory")
    if not os.path.isfile(inv):
        return
    import importlib.machinery
    import importlib.util
    spec = importlib.util.spec_from_loader("tf_inventory", importlib.machinery.SourceFileLoader("tf_inventory", inv))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    fp_file = os.path.join(state_dir(), "clash", "inventory.fp")
    if hasattr(mod, "check"):
        changed = mod.check() == 10
        fp = None
    else:
        fp = str(mod.fingerprint())
        try:
            with open(fp_file, encoding="utf-8") as f:
                changed = f.read(200).strip() != fp
        except OSError:
            changed = True
    if not changed:
        return
    if fp is not None:
        os.makedirs(os.path.dirname(fp_file), mode=0o700, exist_ok=True)
        with open(fp_file, "w", encoding="utf-8") as f:
            f.write(fp)
    cls = os.path.join(os.path.dirname(inv), "tf-classify")
    log = seam("TF_CLASH_SPAWN_LOG")
    if log:
        with open(log, "a", encoding="utf-8") as f:
            f.write("scan --quiet then classify run\n")
        return
    import subprocess
    subprocess.Popen(["/bin/sh", "-c", '"$0" "$1" scan --quiet; [ -f "$2" ] && "$0" "$2" run', sys.executable, inv, cls],
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     start_new_session=True, close_fds=True)


def main(argv):
    mode = argv[0] if argv else ""
    if mode not in ("session-start", "pre", "stop", "subagent-stop"):
        return
    raw = sys.stdin.buffer.read(MAX_IN + 1)
    if len(raw) > MAX_IN:
        return
    if mode == "pre" and not any(h in raw for h in PRE_HINTS):
        return
    import json
    import time
    try:
        inp = json.loads(raw) if raw.strip() else {}
    except ValueError:
        return
    if not isinstance(inp, dict):
        return
    now = time.time()
    try:
        if mode == "pre":
            handle_pre(inp, now)
        elif mode == "session-start":
            handle_session_start(inp, now)
        else:
            handle_release(inp, now, mode == "subagent-stop")
    except BaseException:  # noqa: BLE001  fail open: one warning, never a block
        if mode == "pre":
            emit({"systemMessage": "tf-clash: internal error, clash check skipped for this call."})


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except BaseException:  # noqa: BLE001
        pass
    try:
        sys.stdout.flush()
    except Exception:  # noqa: BLE001
        pass
    os._exit(0)
