#!/usr/bin/env python3
"""tierflow pulse hook: the event log, heartbeats, loop counters and the kill switch. Python 3.9+, stdlib only.

Usage: tf-pulse.py <session-start|pre|post|stop|subagent-stop>   (hook JSON on stdin)

  session-start, pre, post, stop, subagent-stop   append one event to $TF_STATE/events/YYYY-MM-DD.jsonl
  every call      write the session's heartbeat $TF_STATE/heartbeats/<sid>.json (a subagent: <sid>.<agent_id>.json)
  pre             deny the call when $TF_STATE/stop/ALL or stop/<sid> exists (continue:false ends the turn; inside a
                  subagent only that subagent stops), and deny Edit/Write/Bash that target the stop folder
                  and hand the worker the help text the tf-ladder has ready for the session, once, as a deny (that call does not run)
  post            pair with the pre call for latency_ms; count consecutive equal failures (loop_count)
  stop            tokens from the transcript (the part used since the last Stop)

Always exits 0. Prints nothing except a deny. Never logs tool input text (only a short hash). Runs under 5 s, aims < 60 ms.
Env: TF_STATE (default ~/.claude/tierflow), CLAUDE_PID (Claude Code process id, else found by walking parents).
"""
import hashlib
import importlib.machinery
import importlib.util
import json
import os
import re
import sys
import time

MAX_IN = 8 * 1024 * 1024        # stdin bigger than this is not parsed
MAX_TRANSCRIPT = 256 * 1024 * 1024
CTX_TTL = 60                    # seconds a per-session mission cache stays fresh
OPEN_KEEP = 3600                # unpaired pre calls older than this are dropped
EVENT = {"session-start": "SessionStart", "pre": "PreToolUse", "post": "PostToolUse", "stop": "Stop",
         "subagent-stop": "SubagentStop"}
FIELDS = ("ts", "v", "event", "session_id", "trace_id", "span_id", "parent_span_id", "project", "workflow_id",
          "task_id", "agent", "model", "model_version", "tokens_in", "tokens_out", "tool", "latency_ms",
          "retry_count", "loop_count", "repeat_hash", "eval_score", "verdict", "status", "failed")
WRITE_TOOLS = ("Edit", "Write", "MultiEdit", "NotebookEdit", "Bash")
STOP_PATH = re.compile(r"(?:tierflow|\.tierflow)/stop(?![A-Za-z0-9_.-])|TF_STATE\}?/stop(?![A-Za-z0-9_.-])|(?<![A-Za-z0-9_-])stop/ALL\b")
SHELLS = ("sh", "bash", "zsh", "dash", "ash", "fish")


def state_dir():
    return os.environ.get("TF_STATE") or os.path.expanduser("~/.claude/tierflow")


def load_lib():
    here = os.path.dirname(os.path.realpath(__file__))
    p = os.path.join(os.path.dirname(here), "bin", "tf-events")
    ld = importlib.machinery.SourceFileLoader("tf_events", p)
    sp = importlib.util.spec_from_loader("tf_events", ld)
    m = importlib.util.module_from_spec(sp)
    ld.exec_module(m)
    return m


def read_json(path, default=None):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except (OSError, ValueError):
        return default


def write_json(path, data):
    try:
        os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
        tmp = "%s.%d.tmp" % (path, os.getpid())
        fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as f:
            json.dump(data, f, separators=(",", ":"))
        os.replace(tmp, path)
    except OSError:
        pass


def s(v):
    return v if isinstance(v, str) and v else None


# ---- repeat hash, failure test ----

_NORM = ((re.compile(r"(?:/private)?/(?:tmp|var/folders)/[^\s\"'\\]*"), "/T"),
         (re.compile(r"\b[0-9a-fA-F]{6,}\b"), "H"),
         (re.compile(r"\d+"), "N"))


def repeat_hash(tool, tool_input):
    try:
        txt = json.dumps(tool_input, sort_keys=True, default=str, ensure_ascii=False)[:20000]
    except (TypeError, ValueError):
        txt = ""
    for rx, rep in _NORM:
        txt = rx.sub(rep, txt)
    return hashlib.sha256((str(tool) + "\0" + txt).encode("utf-8", "replace")).hexdigest()[:12]


_EXIT = re.compile(r"\AExit code (\d+)")


def tool_failed(inp):
    """True when the call failed. PostToolUseFailure carries `error`; PostToolUse may carry is_error or a non-zero exit."""
    if inp.get("hook_event_name") == "PostToolUseFailure" or inp.get("error"):
        return True
    r = inp.get("tool_response")
    if isinstance(r, dict):
        if r.get("is_error") is True or r.get("isError") is True:
            return True
        for k in ("exit_code", "exitCode", "returncode", "code"):
            v = r.get(k)
            if isinstance(v, int) and not isinstance(v, bool) and v != 0:
                return True
    elif isinstance(r, str):
        m = _EXIT.match(r)
        if m and int(m.group(1)) != 0:
            return True
    return False


# ---- per-session files ----

def sub_path(kind, key):
    return os.path.join(state_dir(), "events", kind, key + ".json")


def ctx_for(lib, sid, cwd, now):
    """{mission, step} of the IN_PROGRESS mission this session owns; cached for CTX_TTL seconds."""
    path = sub_path(".ctx", lib.safe_id(sid))
    c = read_json(path)
    if isinstance(c, dict) and now - (c.get("t") or 0) < CTX_TTL and c.get("cwd") == cwd:
        return c
    c = {"t": now, "cwd": cwd, "mission": None, "step": None}
    try:
        import glob
        root = os.path.join(state_dir(), "missions")
        rc = os.path.realpath(cwd) if cwd else None
        for p in glob.glob(os.path.join(glob.escape(root), "*", "*.json")):
            try:
                if now - os.path.getmtime(p) >= 6 * 3600:
                    continue
            except OSError:
                continue
            m = read_json(p)
            if not isinstance(m, dict) or m.get("status") != "IN_PROGRESS":
                continue
            own, mroot = m.get("session"), m.get("root")
            if (own and own == sid) or (not own and mroot and rc and os.path.realpath(mroot) == rc):
                c["mission"] = s(str(m.get("id") or ""))
                for k, v in sorted((m.get("steps") or {}).items()):
                    if isinstance(v, dict) and v.get("state") == "doing":
                        c["step"] = k
                        break
                break
    except Exception:  # noqa: BLE001
        pass
    write_json(path, c)
    return c


def parent_pid():
    """Claude Code process: CLAUDE_PID, else the first non-shell ancestor of this hook."""
    v = os.environ.get("CLAUDE_PID", "")
    if v.isdigit() and int(v) > 1:
        return int(v)
    pid = os.getppid()
    for _ in range(6):
        try:
            with open("/proc/%d/stat" % pid, "rb") as f:
                raw = f.read().decode("utf-8", "replace")
            comm = raw[raw.index("(") + 1:raw.rindex(")")]
            ppid = int(raw[raw.rindex(")") + 2:].split()[1])
        except (OSError, ValueError, IndexError):
            import subprocess
            try:
                out = subprocess.run(["ps", "-o", "ppid=,comm=", "-p", str(pid)], stdout=subprocess.PIPE,
                                     stderr=subprocess.DEVNULL, timeout=1).stdout.decode().split(None, 1)
                ppid, comm = int(out[0]), out[1].strip()
            except Exception:  # noqa: BLE001
                return pid
        if os.path.basename(comm) not in SHELLS or ppid <= 1:
            return pid
        pid = ppid
    return pid


def alive(pid):
    try:
        os.kill(int(pid), 0)
    except ProcessLookupError:
        return False
    except (OSError, ValueError, OverflowError):
        pass
    return True


def usage_totals(path):
    """(tokens_in, tokens_out, model) summed over a transcript; each message id counted once; cache reads ignored."""
    if not path or not os.path.isfile(path) or os.path.getsize(path) > MAX_TRANSCRIPT:
        return None
    seen, tin, tout, model = set(), 0, 0, None
    with open(path, "rb") as f:
        for raw in f:
            if b'"usage"' not in raw:
                continue
            try:
                r = json.loads(raw)
                m = r["message"]
                u = m["usage"]
            except (ValueError, KeyError, TypeError):
                continue
            mid = m.get("id")
            if mid:
                if mid in seen:
                    continue
                seen.add(mid)
            try:
                tin += int(u.get("input_tokens") or 0) + int(u.get("cache_creation_input_tokens") or 0)
                tout += int(u.get("output_tokens") or 0)
            except (TypeError, ValueError):
                continue
            if isinstance(m.get("model"), str):
                model = m["model"]
    return tin, tout, model


def family(model):
    m = re.search(r"(opus|sonnet|haiku)", model or "", re.I)
    return m.group(1).lower() if m else model


# ---- stop check ----

def touches_stop(text):
    if not text:
        return False
    if STOP_PATH.search(text):
        return True
    for d in {os.path.join(state_dir(), "stop"), os.path.realpath(os.path.join(state_dir(), "stop")),
              os.path.expanduser("~/.tierflow/stop")}:
        if d + "/" in text or text.endswith(d):
            return True
    return False


COORD_RESUME = re.compile(r"^\s*tf-coord\s+resume(?:\s+(?:--reason\s+(?:\"[^\"`$\\]*\"|'[^'`$\\]*'|[\w.,-]+)|--session\s+[\w.-]+))+\s*$")


def _installed_coord():
    """True when the bare name `tf-coord` resolves (absolute PATH entries only) to the plugin bin dir or the installed kit bin dir."""
    try:
        import shutil
        path = os.pathsep.join(d for d in os.environ.get("PATH", "").split(os.pathsep) if d and os.path.isabs(d))
        p = shutil.which("tf-coord", path=path)
        if not p:
            return False
        good = [os.path.realpath(os.path.join(os.path.dirname(os.path.realpath(__file__)), "..", "bin"))]
        homes = {os.path.expanduser("~")}
        try:
            import pwd
            homes.add(pwd.getpwuid(os.getuid()).pw_dir)
        except Exception:  # noqa: BLE001
            pass
        good += [os.path.realpath(os.path.join(h, ".local", "share", "tierflow", "plugins", "tierflow", "bin")) for h in homes]
        return os.path.dirname(os.path.realpath(p)) in good
    except Exception:  # noqa: BLE001
        return False


def coord_resume(tool, ti):
    """True for exactly one plain `tf-coord resume --reason ...` Bash call (bare command name, no path, no shell chaining) whose name
    resolves to the installed tf-coord, so a stop cannot trap the coordinator and a planted ./tf-coord is no exemption."""
    try:
        return tool == "Bash" and bool(COORD_RESUME.match(str((ti or {}).get("command", "")))) and _installed_coord()
    except Exception:  # noqa: BLE001
        return False


_STOP_READ = re.compile(r"^\s*(?:cat|ls|head|tail|stat|wc|grep|file|test)\b[^;&|<>`$()]*$")


def protects_stop(tool, ti):
    if tool not in WRITE_TOOLS or not isinstance(ti, dict):
        return False
    if tool == "Bash":
        c = ti.get("command") if isinstance(ti.get("command"), str) else ""
        return touches_stop(c) and not _STOP_READ.match(c)
    p = ti.get("file_path") or ti.get("notebook_path")
    if not isinstance(p, str):
        return False
    p = os.path.expanduser(p)
    return touches_stop(p) or touches_stop(os.path.realpath(p))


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


def warn(text, rule, tool, sid, h):
    """SOFT (1.21): the call goes through with one warning line and one tf.decision record."""
    try:
        pol = _policy()
        if pol is not None:
            pol.log_decision(state_dir(), rule, tool, sid, "", h)
    except BaseException:  # noqa: BLE001
        pass
    sys.stdout.write(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": text}}))
    sys.stdout.flush()


def deny(text, end_turn):
    out = {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                  "permissionDecisionReason": text}}
    if end_turn:
        out = {"continue": False, "stopReason": text, **out}
    sys.stdout.write(json.dumps(out))
    sys.stdout.flush()


def ladder_help(sid, now):
    """Help text the ladder has ready for this session, delivered once (None when there is none). A one-time deny carries it
    to the worker: the call that met it is not run and the worker tries again. Costs one directory stat when no help exists."""
    if not sid or not os.path.isdir(os.path.join(state_dir(), "help", "sid")):
        return None
    here = os.path.dirname(os.path.realpath(__file__))
    p = os.path.join(os.path.dirname(here), "bin", "tf-ladder")
    if not os.path.isfile(p):
        return None
    ld = importlib.machinery.SourceFileLoader("tf_ladder_pulse", p)
    sp = importlib.util.spec_from_loader("tf_ladder_pulse", ld)
    mod = importlib.util.module_from_spec(sp)
    ld.exec_module(mod)
    rec = read_json(mod.sid_path(sid), {})
    keys = rec.get("keys") if isinstance(rec, dict) else None
    for k, res in sorted((keys or {}).items()):
        if res in ("stop",):
            continue
        text = mod.deliver(k, now)
        if text:
            return text
    return None


# ---- main ----

def handle(mode, inp, lib, now):
    event = EVENT[mode]
    sid = s(inp.get("session_id"))
    cwd = s(inp.get("cwd"))
    agent_id = s(inp.get("agent_id"))
    agent = s(inp.get("agent_type")) or ("subagent" if agent_id else "main")
    tool = s(inp.get("tool_name"))
    tool_input = inp.get("tool_input")
    tid = s(inp.get("tool_use_id"))
    key = lib.safe_id(sid) if sid else None
    if key and agent_id:
        key += "." + lib.safe_id(agent_id)
    rec = dict.fromkeys(FIELDS)
    rec.update(ts=round(now, 3), v=1, event=event, session_id=sid,
               trace_id=hashlib.sha256(sid.encode("utf-8", "replace")).hexdigest()[:16] if sid else None,
               project=os.path.basename(cwd.rstrip("/")) if cwd else None, agent=agent, tool=tool, status="ok")
    if mode in ("pre", "post"):
        rec["span_id"] = tid
        if tool:
            rec["repeat_hash"] = repeat_hash(tool, tool_input)
    c = ctx_for(lib, sid, cwd, now) if sid else {}
    rec["workflow_id"], rec["task_id"] = c.get("mission"), c.get("step")
    prev_hb = read_json(os.path.join(state_dir(), "heartbeats", key + ".json")) if key else None
    prev_hb = prev_hb if isinstance(prev_hb, dict) else {}
    loop = read_json(sub_path(".loop", key), {}) if key else {}
    loop = loop if isinstance(loop, dict) else {}
    hb_state, hb_tool, hb_since = "busy", None, None
    tokens_total = prev_hb.get("tokens_total") or 0
    denied = None
    soft_msg = None

    if mode == "pre":
        reason = lib.stopped(sid)
        if reason and coord_resume(tool, tool_input):   # 1.21: the coordinator may clear a guard/budget stop (tf-coord checks who set it)
            reason = None
        if reason:
            denied = ("stop", "TierFlow is stopped: %s. Owner resumes with tf-stop --resume." % reason.rstrip("."))
        elif protects_stop(tool, tool_input):
            denied = ("guard", "TierFlow blocked this call: it writes, deletes or relabels the stop folder, which is part of the gate. Only the owner (tf-stop) or tf-coord may change it. Use tf-stop --status to read it.")
        else:
            try:
                helped = ladder_help(sid, now)
            except BaseException:  # noqa: BLE001  help is a bonus: it never blocks a call by failing
                helped = None
            if helped:
                denied = ("help", "TierFlow help for this job (this call did not run; go on with the advice): " + helped)
        if denied and denied[0] == "help":   # 1.21: the help hand-off is SOFT; the stop-folder guard is HARD (gate integrity, R1)
            soft_msg, denied = denied, None
        rec["loop_count"] = int(loop.get("count") or 0) if loop.get("hash") == rec["repeat_hash"] else 0
        if denied:
            rec["verdict"], rec["status"] = "deny", "error"
        elif key and tid:
            op = read_json(sub_path(".open", key), {})
            op = {k: v for k, v in (op if isinstance(op, dict) else {}).items()
                  if isinstance(v, list) and now - v[0] < OPEN_KEEP}
            op[tid] = [now, tool]
            if len(op) > 50:
                op = dict(sorted(op.items(), key=lambda kv: kv[1][0])[-50:])
            write_json(sub_path(".open", key), op)
        if not denied:
            hb_state, hb_tool, hb_since = "in_tool", tool, now
    elif mode == "post":
        failed = tool_failed(inp)
        rec["failed"], rec["status"] = failed, "error" if failed else "ok"
        if key and tid:
            op = read_json(sub_path(".open", key), {})
            if isinstance(op, dict) and isinstance(op.get(tid), list):
                rec["latency_ms"] = max(0, int((now - op[tid][0]) * 1000))
                del op[tid]
                write_json(sub_path(".open", key), op)
        if rec["latency_ms"] is None and isinstance(inp.get("duration_ms"), (int, float)) and not isinstance(inp.get("duration_ms"), bool):
            rec["latency_ms"] = int(inp["duration_ms"])
        if failed:
            n = int(loop.get("count") or 0) + 1 if loop.get("hash") == rec["repeat_hash"] else 1
        else:
            n = 0
        rec["loop_count"], rec["retry_count"] = n, max(n - 1, 0)
        loop["hash"], loop["count"] = rec["repeat_hash"], n
        if key:
            write_json(sub_path(".loop", key), loop)
    elif mode in ("stop", "subagent-stop"):
        hb_state = "idle"
        tp = inp.get("agent_transcript_path") if mode == "subagent-stop" else inp.get("transcript_path")
        try:
            tot = usage_totals(tp) if isinstance(tp, str) else None
        except OSError:
            tot = None
        if tot:
            tin, tout, model = tot
            pin, pout = int(loop.get("tin") or 0), int(loop.get("tout") or 0)
            rec["tokens_in"] = tin - pin if tin >= pin else tin
            rec["tokens_out"] = tout - pout if tout >= pout else tout
            loop["tin"], loop["tout"] = tin, tout
            tokens_total = tin + tout
            rec["model_version"], rec["model"] = model, family(model)
            if key:
                write_json(sub_path(".loop", key), loop)

    lib.append(rec)
    if key:
        pid = prev_hb.get("pid")
        if mode == "session-start" or not pid or not alive(pid):
            pid = parent_pid()
        first = prev_hb.get("first_ts")
        if not first or (mode == "session-start" and now - (prev_hb.get("last_beat") or 0) > 6 * 3600):
            first = now
        hb = {"sid": sid, "pid": pid, "cwd": cwd, "project": rec["project"], "agent": agent, "state": hb_state,
              "tool": hb_tool, "tool_since": hb_since, "last_beat": now, "tokens_total": tokens_total,
              "first_ts": first, "mission": rec["workflow_id"], "step": rec["task_id"]}
        if agent_id:
            hb["agent_id"] = agent_id
        write_json(os.path.join(state_dir(), "heartbeats", key + ".json"), hb)
    if soft_msg:
        warn("TierFlow warning: " + soft_msg[1],
             "tf-pulse-" + soft_msg[0], tool, sid, rec.get("repeat_hash") or "")
    if denied:
        deny(denied[1], denied[0] == "stop")


def main(argv):
    mode = argv[0] if argv else ""
    if mode not in EVENT:
        return
    raw = sys.stdin.buffer.read(MAX_IN + 1)
    lib = load_lib()
    inp = None
    if len(raw) <= MAX_IN:
        try:
            inp = json.loads(raw)
        except ValueError:
            inp = None
    if not isinstance(inp, dict):
        # nothing usable to log, but a stop for everyone still holds
        if mode == "pre":
            reason = lib.stopped(None)
            if reason:
                deny("TierFlow is stopped: %s. Owner resumes with tf-stop --resume." % reason.rstrip("."), True)
        return
    handle(mode, inp, lib, time.time())


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except BaseException:  # noqa: BLE001  a hook never breaks a session
        pass
    try:
        sys.stdout.flush()
    except Exception:  # noqa: BLE001
        pass
    os._exit(0)
