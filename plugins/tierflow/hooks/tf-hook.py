#!/usr/bin/env python3
"""tierflow hooks. Warn-first, stdlib only. Usage: tf-hook.py <pre-agent|pre-workflow|pre-tool|subagent-stop|session-start>
Env: TF_STATE (default ~/.claude/tierflow) holds hooks-mode (warn|block) and hook-log.jsonl.

  H1 pre-agent    : general-purpose/empty type, or a call-level model that is not a Claude alias.
  H2 subagent-stop: log tokens always. Non-empty tierflow reply without receipt keys: warn only.
  H3 pre-tool     : tierflow:verifier running a write-like Bash command.
  H4 pre-tool     : Edit/Write/Bash on Claude settings files (denied in every mode). In Bash: redirects,
                    heredocs, rm/mv/tee/sed -i and copy tools. A script that opens the file itself is not seen.
  H6 pre-tool     : main session Edit/Write/Bash-write while its mission is IN_PROGRESS (denied in every mode).
  H5 pre-workflow : built-in named Workflow denied; scripts need agentType 'tierflow:<role>'.
H1, H5 and H6 act only in the session that owns an active mission. Other sessions are left alone.
session-start blocks nothing: it notes the Claude Code process on the session's own missions, so a
resumed session does not look closed to tf-mission.
Any error exits 0: a hook never breaks a session.
"""
import hashlib
import json
import os
import re
import sys
from datetime import datetime

STATE = os.environ.get("TF_STATE") or os.path.expanduser("~/.claude/tierflow")
ALIASES = ("haiku", "sonnet", "opus", "inherit")
SETTINGS_RE = re.compile(r"(?:^|[/\s'\"=~])\.claude/settings[^/\s'\"]*\.json")
WRITE_RES = [
    re.compile(r"(?:^|[;&|`(]|\bsudo\s|\bxargs\s)\s*(?:rm|mv|tee)\b"),
    re.compile(r"\bsed\s+(?:[^|;&]*\s)?(?:-[A-Za-z]*i[A-Za-z]*|--in-place)\b"),
]
GIT_ALL = re.compile(r"\bgit\s+(?:-\S+\s+)*(?:commit|push|add|checkout|reset)\b")
# The orchestrator may commit: that records work, it does not edit files.
GIT_ORCHESTRATOR = re.compile(r"\bgit\s+(?:-\S+\s+)*(?:push|checkout|reset)\b")
REDIR = re.compile(r"(?<![-=>])(?:&|\d*)>>?(?!&)\s*([^\s;&|<>()]+)")
# Tools that overwrite a file without ">". Only the settings guard (H4) looks for them.
COPY_RE = re.compile(r"(?:^|[;&|`(\n]|\bsudo\s|\bxargs\s)[ \t]*(?:[^\s;&|`(]*/)?(?:cp|dd|install|ln|rsync|truncate)(?=\s)")


def mode():
    try:
        with open(os.path.join(STATE, "hooks-mode")) as f:
            return "block" if f.read(32).strip().lower() == "block" else "warn"
    except OSError:
        return "warn"


def log(event, inp, rule, m, action, tokens=None):
    try:
        os.makedirs(STATE, exist_ok=True)
        ti = inp.get("tool_input")
        rec = {"ts": datetime.now().isoformat(timespec="seconds"), "event": event, "agent_type": inp.get("agent_type") or "",
               "rule": rule, "mode": m, "action": action, "tokens": tokens,
               "model": (ti or {}).get("model") if isinstance(ti, dict) else None,
               "hash": hashlib.sha256(json.dumps(ti, sort_keys=True, default=str).encode()).hexdigest()[:12]}
        with open(os.path.join(STATE, "hook-log.jsonl"), "a", encoding="utf-8") as f:
            f.write(json.dumps(rec) + "\n")
    except (OSError, ValueError, TypeError):
        pass


def pre(m, text):
    if m == "block":
        return {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": text}}
    return {"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": text}}


def deny(text):
    return {"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": text}}


def scratch_path(p):
    """True for places that are not project files: temp and scratchpad, Claude memory, skill notes."""
    p = os.path.normpath(os.path.expanduser(p))  # normpath: /tmp/../etc is not temp
    roots = ["/tmp", "/private/tmp", os.path.expanduser("~/.claude/skill-observations")]
    tmpdir = os.environ.get("TMPDIR", "").rstrip("/")
    if tmpdir:
        roots.append(os.path.normpath(tmpdir))
    if any(p.startswith(r + os.sep) for r in roots):
        return True
    projects = os.path.expanduser("~/.claude/projects") + os.sep
    return p.startswith(projects) and p[len(projects):].split(os.sep)[1:2] == ["memory"]


def tmp_only(p):
    """The settings guard's narrow exemption. A wider one lets '> temp && cp temp <settings>' through."""
    return os.path.normpath(p).startswith("/tmp/")


def write_like(cmd, git=GIT_ALL, exempt=scratch_path):
    if not isinstance(cmd, str):
        return False
    if git.search(cmd) or any(r.search(cmd) for r in WRITE_RES):
        return True
    for g in REDIR.finditer(cmd):
        p = g.group(1).strip("'\"")
        if not (p in ("/dev/null", "/dev/stderr", "/dev/stdout") or exempt(p)):
            return True
    return False


def tf_command(cmd):
    """A single tf-mission, tf-route, tf-cloud, tf-bridge, tf-coord or tf-budget call. Its quoted text may mention 'git push' without running it."""
    bare = re.sub(r"'[^']*'|\"[^\"$`\\]*\"", "Q", cmd).strip()
    # A bare backslash or # can make the shell read the quotes differently from this check.
    return bare.startswith(("tf-mission ", "tf-route ", "tf-cloud ", "tf-bridge ", "tf-coord ", "tf-budget ")) and not re.search(r"[;&|<>`$\\#\n]", bare)


def h1(inp, m):
    ti = inp.get("tool_input")
    if not isinstance(ti, dict) or not mission_active(inp):
        return None
    st = ti.get("subagent_type") if isinstance(ti.get("subagent_type"), str) else ""
    mdl = (ti.get("model") or "").strip().lower() if isinstance(ti.get("model"), str) else ""
    text = None
    if st in ("", "general-purpose"):
        text = "tierflow: use a tierflow:* role (scout, sprinter, builder, verifier, leader). Typed agents start far cheaper than general-purpose. If none fits, say why in the brief."
    elif st.startswith("tierflow:") and mdl and mdl not in ALIASES:
        text = f"tierflow: do not pass model '{mdl}'. The role file sets the model; the Agent tool accepts only haiku/sonnet/opus."
    if text is None:
        return None
    log("pre-agent", inp, "H1", m, "deny" if m == "block" else "warn")
    return pre(m, text)


def h5(inp, m):
    ti = inp.get("tool_input")
    if not isinstance(ti, dict) or not mission_active(inp):
        return None
    script = ti.get("script") or ""
    if not script and not ti.get("scriptPath"):
        if ":" in str(ti.get("name", "")):
            return None  # a plugin's own workflow (e.g. claude-security:scan) was asked for on purpose
        log("pre-workflow", inp, "H5", m, "deny")
        return deny(f"tierflow: built-in Workflow '{ti.get('name', '?')}' spawns many untyped agents on the session model (measured 77k-230k tokens each). Dispatch tierflow:* agents with the Agent tool, or write a script with agentType: 'tierflow:<role>' on each agent() call.")
    if script and not re.search(r"agentType:\s*['\"]tierflow:", script):
        log("pre-workflow", inp, "H5", m, "deny" if m == "block" else "warn")
        return pre(m, "tierflow: Workflow script must set agentType: 'tierflow:<role>' on every agent() call.")
    return None


def h34(inp, m):
    tool, ti = inp.get("tool_name"), inp.get("tool_input")
    if tool not in ("Edit", "Write", "Bash") or not isinstance(ti, dict):
        return None
    target = ti.get("command") if tool == "Bash" else ti.get("file_path")
    if not isinstance(target, str):
        return None
    writes = write_like(target, exempt=tmp_only) or "<<" in target or bool(COPY_RE.search(target)) if tool == "Bash" else True
    if writes and SETTINGS_RE.search(target):
        log("pre-tool", inp, "H4", m, "deny")
        return deny("tierflow: agents never edit Claude settings files. A human does this.")
    if tool == "Bash" and inp.get("agent_type") == "tierflow:verifier" and write_like(target):
        log("pre-tool", inp, "H3", m, "deny" if m == "block" else "warn")
        return pre(m, "tierflow: the verifier checks only. Use a read-only command or report the need in the receipt.")
    return None


def mission_active(inp):
    """Project name of an IN_PROGRESS mission THIS session owns (touched in the last 6 hours), else None.

    A mission records the session that created or adopted it. One made outside Claude Code has
    no session id; it then matches only its exact folder.
    """
    import glob
    import time
    sid, cwd = inp.get("session_id"), inp.get("cwd")
    for path in glob.glob(os.path.join(glob.escape(STATE), "missions", "*", "*.json")):
        try:
            if time.time() - os.path.getmtime(path) >= 6 * 3600:
                continue
            with open(path, encoding="utf-8") as fh:
                mission = json.load(fh)
        except (OSError, ValueError):
            continue
        if not isinstance(mission, dict) or mission.get("status") != "IN_PROGRESS":
            continue
        owner, root = mission.get("session"), mission.get("root")
        if owner:
            if owner == sid:
                return os.path.basename(os.path.dirname(path))
        elif root and cwd and os.path.realpath(cwd) == os.path.realpath(root):
            return os.path.basename(os.path.dirname(path))
    return None


def h6(inp, m):
    """Orchestrator (main thread, no agent_id) must not edit files or write via Bash during its mission."""
    if inp.get("agent_id"):
        return None
    tool, ti = inp.get("tool_name"), inp.get("tool_input")
    if tool not in ("Edit", "Write", "Bash") or not isinstance(ti, dict):
        return None
    target = ti.get("command") if tool == "Bash" else ti.get("file_path")
    if not isinstance(target, str):
        return None
    if tool == "Bash" and (tf_command(target) or not write_like(target, GIT_ORCHESTRATOR)):
        return None
    if tool != "Bash" and (os.path.abspath(target).startswith(STATE + os.sep) or scratch_path(target)):
        return None
    project = mission_active(inp)
    if not project:
        return None
    log("pre-tool", inp, "H6", m, "deny")
    return deny("tierflow: a mission is active, so the orchestrator does not edit files or run writing commands itself. "
                "Dispatch tierflow:sprinter (small edit) or tierflow:builder (feature/fix) with exact files, and tierflow:verifier to check. "
                "Rename/refactor: scout lists every usage first, then one sprinter (max 3 files) or builder edits them. "
                f"To work without a mission: tf-mission status DONE --project {project}")


def tokens(path):
    if not isinstance(path, str) or not path:
        return None
    seen = {}
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                try:
                    d = json.loads(line)
                except ValueError:
                    continue
                msg = d.get("message") if isinstance(d, dict) and d.get("type") == "assistant" else None
                u = msg.get("usage") if isinstance(msg, dict) else None
                if isinstance(u, dict):
                    seen[msg.get("id") or len(seen)] = sum(v for k, v in u.items() if k in (
                        "input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens") and isinstance(v, int))
    except OSError:
        return None
    return sum(seen.values())


def h2(inp, m):
    at = inp.get("agent_type") if isinstance(inp.get("agent_type"), str) else ""
    msg = inp.get("last_assistant_message")
    msg = msg if isinstance(msg, str) else ""
    keys = ("STEP:", "VERDICT:", "ANSWER:", "TARGET FILES:", "Execution DAG", "ESCALATE:")
    miss = at.startswith("tierflow:") and bool(msg.strip()) and not any(k in msg for k in keys)
    log("subagent-stop", inp, "H2" if miss else "-", m, "warn" if miss else "log", tokens(inp.get("agent_transcript_path")))
    return None  # receipts are advisory: never block a finished agent (re-prompt doubles tokens)


def session_start(inp, m):
    """A resumed session runs in a new process. Without this its missions would look abandoned."""
    import glob
    sid, pid = inp.get("session_id"), os.environ.get("CLAUDE_PID", "")
    if not sid or not pid.isdigit():
        return None
    for path in glob.glob(os.path.join(glob.escape(STATE), "missions", "*", "*.json")):
        try:
            age = os.stat(path)
            with open(path, encoding="utf-8") as fh:
                mission = json.load(fh)
            if not isinstance(mission, dict) or mission.get("session") != sid or mission.get("pid") == int(pid):
                continue
            if mission.get("status") not in ("IN_PROGRESS", "BLOCKED"):
                continue
            mission["pid"] = int(pid)
            with open(path + ".tmp", "w", encoding="utf-8") as fh:
                json.dump(mission, fh, indent=2, ensure_ascii=False)
            os.replace(path + ".tmp", path)
            os.utime(path, (age.st_atime, age.st_mtime))  # resuming must not restart the 6-hour lock
        except (OSError, ValueError):
            continue
    return None


def main(argv):
    try:
        ev = argv[1] if len(argv) > 1 else ""
        inp = json.loads(sys.stdin.buffer.read(2 * 1024 * 1024).decode("utf-8", "replace"))
        if not isinstance(inp, dict):
            return 0
        m = mode()
        if ev == "pre-tool":
            out = h34(inp, m) or h6(inp, m)
        else:
            out = {"pre-agent": h1, "pre-workflow": h5, "subagent-stop": h2,
                   "session-start": session_start}.get(ev, lambda *_: None)(inp, m)
        if out is not None:
            sys.stdout.write(json.dumps(out))
    except Exception as e:  # noqa: BLE001
        sys.stderr.write(f"tf-hook: {type(e).__name__}: {e}\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
