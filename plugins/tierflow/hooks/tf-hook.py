#!/usr/bin/env python3
"""tierflow hooks. Warn-first, stdlib only. Usage: tf-hook.py <pre-agent|pre-workflow|pre-tool|subagent-stop|session-start|user-prompt|post-tool>
Env: TF_STATE (default ~/.claude/tierflow) holds hooks-mode (warn|block) and hook-log.jsonl.

  H1 pre-agent    : general-purpose/empty type, or a call-level model that is not a Claude alias.
  H2 subagent-stop: log tokens always, and one ledger row ($TF_STATE/metrics/ledger.jsonl: model, turns, wall,
                    brief lines, result, step; effort from the matching dispatch). Missing receipt keys: warn only.
  pre-agent also notes each dispatch's effort and model (metrics/dispatch.jsonl) so the stop row can carry them.
  H3 pre-tool     : tierflow:verifier running a write-like Bash command.
  H4 pre-tool     : Edit/Write/Bash on Claude settings files (denied in every mode). In Bash: redirects,
                    heredocs, rm/mv/tee/sed -i and copy tools. A script that opens the file itself is not seen.
  H6 pre-tool     : main session Edit/Write/Bash-write while its mission is IN_PROGRESS (denied in every mode).
  H5 pre-workflow : built-in named Workflow denied; scripts need agentType 'tierflow:<role>'.
H1, H5 and H6 act only in the session that owns an active mission. Other sessions are left alone.
session-start blocks nothing: it notes the Claude Code process on the session's own missions, so a
resumed session does not look closed to tf-mission, and every 6 hours it starts one detached measuring and
tuning pass (tf-metrics ingest-watch, tf-tune tick --quiet) that returns at once.
user-prompt / post-tool (tf-watchd): print at most one line (<= 240 chars) of new tf-watch notices and findings for
this session, from $TF_STATE/watch (notices.jsonl, findings.jsonl, cursors/<sid>). Main session only; subagents see
nothing. Unchanged files cost two stat calls. Also: a once-an-hour "tf-watchd is down" line, a Bash/Monitor inbox
hint for the daemon, and the session-start hand-off summary.
Any error exits 0: a hook never breaks a session.
"""
import fcntl
import hashlib
import json
import os
import re
import sys
import time
import zlib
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


def _seam(name):
    """Test seam: read only through tf_gate.seam() (TF_TEST=1, marker file, throwaway state). Loaded only when asked for."""
    if name not in os.environ:
        return None
    try:
        import importlib.machinery
        import importlib.util
        ld = importlib.machinery.SourceFileLoader("tf_gate_h", os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "bin", "tf_gate.py"))
        sp = importlib.util.spec_from_loader("tf_gate_h", ld)
        m = importlib.util.module_from_spec(sp)
        ld.exec_module(m)
        return m.seam(name)
    except BaseException:  # noqa: BLE001
        return None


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


def _policy():
    """policy/tf_policy.py (1.21 soft gates). None when it cannot load: the warning still goes out, only the decision record is lost."""
    try:
        import importlib.util
        p = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "policy", "tf_policy.py")
        sp = importlib.util.spec_from_file_location("tf_policy_hook", os.path.normpath(p))
        m = importlib.util.module_from_spec(sp)
        sp.loader.exec_module(m)
        return m
    except BaseException:  # noqa: BLE001
        return None


def soft(inp, rule, text):
    """SOFT verdict (1.21): the call goes through with one warning line, and one tf.decision record (class=soft, verdict allow-warn)."""
    try:
        pol = _policy()
        ti = inp.get("tool_input")
        h = hashlib.sha256(json.dumps(ti, sort_keys=True, default=str).encode()).hexdigest()[:12]
        if pol is not None:
            pol.log_decision(STATE, rule, str(inp.get("tool_name") or ""), str(inp.get("session_id") or ""), "", h)
    except BaseException:  # noqa: BLE001
        pass
    return {"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": text}}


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
    return bare.startswith(("tf-mission ", "tf-route ", "tf-cloud ", "tf-bridge ", "tf-coord ", "tf-budget ", "tf-metrics ",
                            "tf-tune ")) and not re.search(r"[;&|<>`$\\#\n]", bare)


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
    log("pre-agent", inp, "H1", m, "warn")
    return soft(inp, "H1", text)


def h5(inp, m):
    ti = inp.get("tool_input")
    if not isinstance(ti, dict) or not mission_active(inp):
        return None
    script = ti.get("script") or ""
    if not script and not ti.get("scriptPath"):
        if ":" in str(ti.get("name", "")):
            return None  # a plugin's own workflow (e.g. claude-security:scan) was asked for on purpose
        log("pre-workflow", inp, "H5", m, "warn")
        return soft(inp, "H5", f"tierflow: built-in Workflow '{ti.get('name', '?')}' spawns many untyped agents on the session model (measured 77k-230k tokens each). Dispatch tierflow:* agents with the Agent tool, or write a script with agentType: 'tierflow:<role>' on each agent() call.")
    if script and not re.search(r"agentType:\s*['\"]tierflow:", script):
        log("pre-workflow", inp, "H5", m, "warn")
        return soft(inp, "H5", "tierflow: Workflow script must set agentType: 'tierflow:<role>' on every agent() call.")
    return None


_INTERP = re.compile(r"^(?:python[0-9.]*|node|nodejs|ruby|perl|php|lua|deno|bun|osascript)$")
_WRAP = ("sudo", "env", "nohup", "time", "command", "exec", "nice", "doas", "builtin")


def write_targets(cmd, depth=0):
    """Real write targets of a Bash command: redirect targets, tee args, the last arg of cp/install/ln/rsync, mv and rm
    args, dd of=, sed -i files, truncate args. Mentions (echo, grep, cat, a commit message) are not targets.
    -> list of path words, or None when the text cannot be split (the caller then uses the old whole-text rule)."""
    import shlex
    if depth > 3:
        return None
    text = re.sub(r"<<-?\s*(['\"]?)(\w+)\1[^\n]*\n.*?\n\s*\2(?=\n|$)", lambda mo: "<<" + mo.group(2), cmd, flags=re.S)
    # an unquoted newline ends a command, like ';' (shlex would read it as plain whitespace and hide the next command)
    buf, q, esc = [], "", False
    for ch in text:
        if esc:
            esc = False
        elif ch == "\\" and q != "'":
            esc = True
        elif q:
            q = "" if ch == q else q
        elif ch in "'\"":
            q = ch
        elif ch == "\n":
            ch = " ; "
        buf.append(ch)
    text = "".join(buf)
    try:
        lx = shlex.shlex(text, posix=True, punctuation_chars=";&|<>()")
        lx.whitespace_split = True
        lx.commenters = ""
        toks = list(lx)
    except ValueError:
        return None
    segs, cur = [], []
    for t in toks:
        if t and set(t) <= set(";&|()"):
            segs.append(cur)
            cur = []
        else:
            cur.append(t)
    segs.append(cur)
    out = []
    for words in segs:
        k = 0
        while k < len(words):
            w = words[k]
            if w and set(w) <= set("<>") and w != "<" and not w.startswith("<<") and k + 1 < len(words):
                out.append(words[k + 1])
                del words[k:k + 2]
                continue
            k += 1
        words = [w for w in words if not (w and set(w) <= set("<>"))]
        while words and (re.match(r"^[A-Za-z_]\w*=", words[0]) or os.path.basename(words[0]) in _WRAP):
            words = words[1:]
        if not words:
            continue
        base, args = os.path.basename(words[0]), words[1:]
        pos = [a for a in args if not a.startswith("-")]
        if base == "tee":
            out += pos
        elif base in ("cp", "install", "ln", "rsync"):
            if "-t" in args or any(a.startswith("--target-directory") for a in args):
                out += pos
            elif pos:
                out.append(pos[-1])
        elif base == "mv" or base in ("rm", "unlink", "shred", "truncate"):
            out += pos
        elif base == "dd":
            out += [a[3:] for a in args if a.startswith("of=")]
        elif base == "sed" and any(re.match(r"^-[A-Za-z]*i|^--in-place", a) for a in args):
            out += pos if any(a in ("-e", "-f") for a in args) else pos[1:]
        elif base in ("sh", "bash", "zsh", "dash", "eval", "xargs"):
            for a in args:
                if " " in a or ">" in a:
                    sub = write_targets(a, depth + 1)
                    if sub is None:
                        return None
                    out += sub
        elif _INTERP.match(base):
            for a in args:
                if " " in a and (write_like(a) or (SETTINGS_RE.search(a) and re.search(r"open|write|copy|rename|replace|dump", a))):
                    out.append(a)
    return out


def settings_write(cmd):
    """True when a Bash command writes a Claude settings file (real targets only; unresolved variables count)."""
    tg = write_targets(cmd)
    if tg is None:
        return (write_like(cmd, exempt=tmp_only) or "<<" in cmd or bool(COPY_RE.search(cmd))) and bool(SETTINGS_RE.search(cmd))
    names = dict(re.findall(r"(?:^|[;&|\s])([A-Za-z_]\w*)=([^\s;&|]+)", cmd))
    for t in tg:
        for _ in range(3):
            t = re.sub(r"\$\{?([A-Za-z_]\w*)\}?", lambda mo: names.get(mo.group(1), mo.group(0)), t)
        if SETTINGS_RE.search(t):
            return True
        if re.search(r"[$`*?\[]", t) and SETTINGS_RE.search(cmd):
            return True
    return False


def h34(inp, m):
    tool, ti = inp.get("tool_name"), inp.get("tool_input")
    if tool not in ("Edit", "Write", "Bash") or not isinstance(ti, dict):
        return None
    target = ti.get("command") if tool == "Bash" else ti.get("file_path")
    if not isinstance(target, str):
        return None
    hit = settings_write(target) if tool == "Bash" else bool(SETTINGS_RE.search(target))
    if hit:
        log("pre-tool", inp, "H4", m, "deny")
        return deny("tierflow: agents never edit Claude settings files. A human does this.")
    if tool == "Bash" and inp.get("agent_type") == "tierflow:verifier" and write_like(target):
        log("pre-tool", inp, "H3", m, "warn")
        return soft(inp, "H3", "tierflow: the verifier checks only. Use a read-only command or report the need in the receipt.")
    return None


def mission_active(inp):
    """Project name of an IN_PROGRESS mission THIS session owns (touched in the last 6 hours), else None."""
    found = _active(inp)
    return found[0] if found else None


def _active(inp):
    """(project, mission id) of the IN_PROGRESS mission this session owns, else None.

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
                return os.path.basename(os.path.dirname(path)), str(mission.get("id", ""))
        elif root and cwd and os.path.realpath(cwd) == os.path.realpath(root):
            return os.path.basename(os.path.dirname(path)), str(mission.get("id", ""))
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
    log("pre-tool", inp, "H6", m, "warn")
    return soft(inp, "H6", "tierflow: a mission is active, so the orchestrator does not edit files or run writing commands itself. "
                "Dispatch tierflow:sprinter (small edit) or tierflow:builder (feature/fix) with exact files, and tierflow:verifier to check. "
                "Rename/refactor: scout lists every usage first, then one sprinter (max 3 files) or builder edits them. "
                f"To work without a mission: tf-mission status DONE --project {project}")


USAGE_KEYS = ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens", "output_tokens")
SCAN_MAX = 64 * 1024 * 1024
MDIR = os.path.join(STATE, "metrics")


def _ts(v):
    try:
        return datetime.fromisoformat(str(v).replace("Z", "+00:00")).timestamp()
    except (ValueError, TypeError):
        return None


def _text(content):
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return "\n".join(str(b.get("text", "")) for b in content if isinstance(b, dict) and b.get("type", "text") == "text")
    return ""


def scan(path):
    """One pass over a subagent transcript: tokens, model, turns (API calls), wall seconds, the brief."""
    r = {"tokens": None, "model": None, "turns": None, "wall_s": None, "brief_lines": None, "brief_hash": None}
    if not isinstance(path, str) or not path:
        return r
    seen, first, last, read = {}, None, None, 0
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            for line in f:
                read += len(line)
                if read > SCAN_MAX:
                    break
                try:
                    d = json.loads(line)
                except ValueError:
                    continue
                if not isinstance(d, dict):
                    continue
                t = d.get("timestamp")
                if t:
                    first = first or t
                    last = t
                msg = d.get("message") if isinstance(d.get("message"), dict) else None
                if d.get("type") == "user" and r["brief_lines"] is None and msg is not None:
                    brief = _text(msg.get("content")).strip()
                    if brief:
                        r["brief_lines"] = brief.count("\n") + 1
                        r["brief_hash"] = hashlib.sha256(brief.encode()).hexdigest()[:16]
                if d.get("type") != "assistant" or msg is None:
                    continue
                if isinstance(msg.get("model"), str) and msg["model"] and not msg["model"].startswith("<"):
                    r["model"] = msg["model"]
                u = msg.get("usage")
                if isinstance(u, dict):
                    seen[msg.get("id") or len(seen)] = sum(v for k, v in u.items() if k in USAGE_KEYS and isinstance(v, int))
    except OSError:
        return r
    if seen:
        r["tokens"], r["turns"] = sum(seen.values()), len(seen)
    a, b = _ts(first), _ts(last)
    if a is not None and b is not None:
        r["wall_s"] = round(max(0.0, b - a))
    return r


def tokens(path):
    return scan(path)["tokens"]


def short_model(m):
    m = (m or "").lower()
    for k in ("opus", "sonnet", "haiku", "fable"):
        if k in m:
            return k
    return m[:24] or None


def max_turns(role):
    """maxTurns from the plugin's agent file for a tierflow role, else None."""
    name = role.split(":", 1)[1] if role.startswith("tierflow:") else ""
    if not re.fullmatch(r"[a-z]+", name):
        return None
    try:
        with open(os.path.join(os.path.dirname(os.path.dirname(os.path.realpath(__file__))), "agents", name + ".md"), encoding="utf-8") as f:
            m = re.search(r"(?m)^maxTurns:\s*(\d+)", f.read(4000))
        return int(m.group(1)) if m else None
    except OSError:
        return None


def outcome(msg):
    """Result from a worker's receipt: pass, fail, partial, escalate, blocked, or None without one."""
    if re.search(r"(?m)^\s*ESCALATE\b|RESULT:\s*ESCALATE", msg):
        return "escalate"
    v = re.search(r"VERDICT:\s*(PASS|FAIL)", msg)
    if v:
        return v.group(1).lower()
    v = re.search(r"RESULT:\s*(done|partial|failed|blocked)", msg, re.I)
    if v:
        return {"done": "pass", "failed": "fail"}.get(v.group(1).lower(), v.group(1).lower())
    if "ANSWER:" in msg or "Execution DAG" in msg:
        return "pass"
    return None


def note_dispatch(inp):
    """pre-agent: remember the brief's hash with the effort and model asked for (the stop hook joins on it)."""
    ti = inp.get("tool_input")
    if not isinstance(ti, dict) or not isinstance(ti.get("prompt"), str):
        return
    try:
        os.makedirs(MDIR, exist_ok=True)
        role = ti.get("subagent_type") if isinstance(ti.get("subagent_type"), str) else None
        effort = ti.get("effort") if isinstance(ti.get("effort"), str) else None
        rec = {"h": hashlib.sha256(ti["prompt"].strip().encode()).hexdigest()[:16], "ts": int(datetime.now().timestamp()),
               "effort": effort, "model": ti.get("model") if isinstance(ti.get("model"), str) else None, "role": role}
        rec["kind"], rec["size"] = bucket(ti["prompt"], role, effort)
        path = os.path.join(MDIR, "dispatch.jsonl")
        with open(path, "a", encoding="utf-8") as f:
            f.write(json.dumps(rec) + "\n")
        if os.path.getsize(path) > 512 * 1024:  # keep it small: only recent dispatches are ever joined
            with open(path, encoding="utf-8") as f:
                tail = f.readlines()[-500:]
            with open(path + ".tmp", "w", encoding="utf-8") as f:
                f.writelines(tail)
            os.replace(path + ".tmp", path)
    except (OSError, ValueError, TypeError):
        pass


def bucket(prompt, role, effort):
    """(kind, size) of a brief with tf-route's own rules, so the tuner can learn per routing bucket."""
    try:
        import importlib.machinery
        import importlib.util
        path = os.path.join(os.path.dirname(os.path.dirname(os.path.realpath(__file__))), "bin", "tf-route")
        loader = importlib.machinery.SourceFileLoader("tf_route_hook", path)
        spec = importlib.util.spec_from_loader("tf_route_hook", loader)
        mod = importlib.util.module_from_spec(spec)
        loader.exec_module(mod)
        text = prompt[:4000]
        sz = mod.size(text)
        return mod.kind(text, role or "", effort or "medium", sz), sz
    except Exception:  # noqa: BLE001
        return None, None


def find_dispatch(h):
    if not h:
        return {}
    try:
        with open(os.path.join(MDIR, "dispatch.jsonl"), "rb") as f:
            f.seek(0, 2)
            f.seek(max(0, f.tell() - 128 * 1024))
            lines = f.read().decode("utf-8", "replace").splitlines()
    except OSError:
        return {}
    for line in reversed(lines):
        try:
            d = json.loads(line)
        except ValueError:
            continue
        if isinstance(d, dict) and d.get("h") == h:
            return d
    return {}


def ledger_row(inp, at, msg, sc):
    try:
        res = outcome(msg)
        mt = max_turns(at)
        if res is None and mt and sc["turns"] and sc["turns"] >= mt:
            res = "capped"
        step = re.search(r"STEP:\s*([A-Za-z0-9._-]+)", msg)
        disp = find_dispatch(sc["brief_hash"])
        act = _active(inp) or ("", "")
        row = {"ts": int(datetime.now().timestamp()), "src": "hook", "role": at or None, "side": "local",
               "model": short_model(sc["model"]) or short_model(disp.get("model")), "effort": disp.get("effort"),
               "kind": disp.get("kind"), "size": disp.get("size"),
               "tokens": sc["tokens"], "turns": sc["turns"], "wall_s": sc["wall_s"], "brief_lines": sc["brief_lines"],
               "result": res, "step": step.group(1) if step else None, "project": act[0] or None, "mission": act[1] or None}
        os.makedirs(MDIR, exist_ok=True)
        with open(os.path.join(MDIR, "ledger.jsonl"), "a", encoding="utf-8") as f:
            f.write(json.dumps({k: v for k, v in row.items() if v is not None}, sort_keys=True) + "\n")
    except (OSError, ValueError, TypeError):
        pass


def h2(inp, m):
    at = inp.get("agent_type") if isinstance(inp.get("agent_type"), str) else ""
    msg = inp.get("last_assistant_message")
    msg = msg if isinstance(msg, str) else ""
    keys = ("STEP:", "VERDICT:", "ANSWER:", "TARGET FILES:", "Execution DAG", "ESCALATE:")
    miss = at.startswith("tierflow:") and bool(msg.strip()) and not any(k in msg for k in keys)
    sc = scan(inp.get("agent_transcript_path"))
    log("subagent-stop", inp, "H2" if miss else "-", m, "warn" if miss else "log", sc["tokens"])
    ledger_row(inp, at, msg, sc)
    return None  # receipts are advisory: never block a finished agent (re-prompt doubles tokens)


TUNE_EVERY = 6 * 3600


def tune_in_background():
    """At most every 6 hours: ingest the watcher registry and run one tuner pass, detached. Returns at once."""
    try:
        if hb_state() == "fresh":
            return  # tf-watchd is alive and does the tuning duty
        stamp = os.path.join(STATE, "tuning", "last-run.txt")
        if os.path.exists(stamp) and datetime.now().timestamp() - os.path.getmtime(stamp) < TUNE_EVERY:
            return
        os.makedirs(os.path.dirname(stamp), exist_ok=True)
        with open(stamp, "w", encoding="utf-8") as f:  # first, so two sessions starting together run it once
            f.write(datetime.now().isoformat(timespec="seconds") + " started by session-start\n")
        import shlex
        import subprocess
        bindir = os.path.join(os.path.dirname(os.path.dirname(os.path.realpath(__file__))), "bin")
        cmd = _seam("TF_TUNE_CMD") or " ; ".join(
            f"{shlex.quote(sys.executable)} -I {shlex.quote(os.path.join(bindir, t))} {a}"
            for t, a in (("tf-doctor", "probe --save"), ("tf-metrics", "ingest-watch"), ("tf-tune", "tick --quiet")))
        with open(os.path.join(STATE, "tuning", "last-run.log"), "a", encoding="utf-8") as log_f:
            subprocess.Popen(["/bin/sh", "-c", cmd], stdin=subprocess.DEVNULL, stdout=log_f, stderr=subprocess.STDOUT,
                             start_new_session=True, close_fds=True)
    except Exception:  # noqa: BLE001 - never break a session start
        pass


def session_start(inp, m):
    """A resumed session runs in a new process. Without this its missions would look abandoned."""
    import glob
    tune_in_background()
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
            with open(os.path.join(os.path.dirname(path), ".lock"), "a") as lk:
                end = time.monotonic() + 2.0  # same lock as tf-mission; never block the 5 s hook
                while True:
                    try:
                        fcntl.flock(lk, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        break
                    except OSError:
                        if time.monotonic() >= end:
                            lk = None
                            break
                        time.sleep(0.05)
                if lk is None:
                    continue  # busy: skip the write
                with open(path, encoding="utf-8") as fh:  # read again under the lock
                    mission = json.load(fh)
                if not isinstance(mission, dict) or mission.get("session") != sid or mission.get("status") not in ("IN_PROGRESS", "BLOCKED"):
                    continue
                mission["pid"] = int(pid)
                with open(path + ".tmp", "w", encoding="utf-8") as fh:
                    json.dump(mission, fh, indent=2, ensure_ascii=False)
                os.replace(path + ".tmp", path)
                os.utime(path, (age.st_atime, age.st_mtime))  # resuming must not restart the 6-hour lock
        except (OSError, ValueError):
            continue
    return None


# ---- tf-watchd delivery (UserPromptSubmit, PostToolUse) and hand-off (SessionStart) ----
WATCH = os.path.join(STATE, "watch")
SID_OK = re.compile(r"^[A-Za-z0-9._-]{1,128}$")
LINE_MAX = 240
DOWN_EVERY = 3600
READ_MAX = 65536  # bytes read per file per call: a huge notices file never stalls a prompt
# tf-mask:begin  one masking rule; this block is the same text in tf-hook.py, tf-watch-advise and tf-watch-triage
_MASK_NAME = r"[A-Za-z0-9_.-]*(?:pass(?!ed|ing)|token|secret|key|auth|credential)[A-Za-z0-9_.-]*"
_MASK_RES = [
    (re.compile(r"(?i)\b([a-z][a-z0-9+.-]*://)[^\s/@:]+:[^\s/@]*@"), r"\1***@"),
    (re.compile(r'(?i)("' + _MASK_NAME + r'"\s*:\s*)("(?:[^"\\]|\\.)*"|[^\s,}\]]+)'), r'\1"***"'),
    (re.compile(r"(?i)(--" + _MASK_NAME + r")(\s+)(\"[^\"]*\"|'[^']*'|[^\s-]\S*)"), r"\1\2***"),
    (re.compile(r"(?i)(?<![A-Za-z0-9_.-])(" + _MASK_NAME + r")(\s*[=:]\s*)"
                r"((?:(?:bearer|basic)\s+)?(?:\"[^\"]*\"|'[^']*'|[^\s,;&\"']+))"), r"\1\2***"),
    (re.compile(r"(?i)\b(bearer)\s+[A-Za-z0-9._~+/=-]{6,}"), r"\1 ***"),
    (re.compile(r"(?i)\b(basic)\s+[A-Za-z0-9+/]{8,}={0,2}"), r"\1 ***"),
    (re.compile(r"\b(?:sk|pk|rk)-[A-Za-z0-9_-]{6,}"), "***"),
    (re.compile(r"\bgh[pousr]_[A-Za-z0-9]{6,}"), "***"),
    (re.compile(r"\bgithub_pat_[A-Za-z0-9_]{6,}"), "***"),
    (re.compile(r"\bxox[abprso]-[A-Za-z0-9-]{4,}"), "***"),
    (re.compile(r"\bAKIA[0-9A-Z]{8,}"), "***"),
    (re.compile(r"\b[0-9a-fA-F]{32,}\b"), "***"),
    (re.compile(r"[A-Za-z0-9+/_-]{40,}={0,2}"), "***"),
]


def mask_secrets(s):
    s = str(s)
    for rx, rep in _MASK_RES:
        s = rx.sub(rep, s)
    return s
# tf-mask:end

BAD_STATES = ("failed", "stuck", "lost", "killed", "orphan", "gone", "timeout")


def mask(text):
    return mask_secrets(text)


def hb_state():
    """'none' (no heartbeat), 'fresh' or 'stale' (mtime older than 3 intervals; interval from the file, default 60)."""
    hb = os.path.join(WATCH, "heartbeat")
    try:
        st = os.stat(hb)
    except OSError:
        return "none"
    iv = 60
    try:
        with open(hb, encoding="utf-8") as f:
            d = json.loads(f.read(4096))
        iv = int(float(d.get("interval", 60)))
        if isinstance(d.get("failStreak"), int) and d["failStreak"] >= 3:
            return "stale"  # the daemon runs but its sections keep failing: as good as down
    except (OSError, ValueError, TypeError, AttributeError):
        pass
    return "fresh" if time.time() - st.st_mtime <= 3 * min(max(iv, 5), 3600) else "stale"


def task_scan_failing():
    """True when the daemon reports a task whose scan has raised for 3 loops in a row (heartbeat taskFails)."""
    try:
        with open(os.path.join(WATCH, "heartbeat"), encoding="utf-8") as f:
            tf = json.loads(f.read(8192)).get("taskFails")
        return isinstance(tf, dict) and any(isinstance(v, int) and not isinstance(v, bool) and v >= 3
                                            for v in tf.values())
    except (OSError, ValueError, TypeError, AttributeError):
        return False


def _sig(path):
    try:
        st = os.stat(path)
        return "%d.%d" % (st.st_size, st.st_mtime_ns)
    except OSError:
        return "-"


def _read_cursor(path):
    try:
        with open(path, encoding="utf-8") as f:
            d = json.loads(f.read(4096))
        return d if isinstance(d, dict) else {}
    except (OSError, ValueError):
        return {}


def _put(path, text):
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    tmp = "%s.%d.tmp" % (path, os.getpid())
    fd = os.open(tmp, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(text)
    os.replace(tmp, path)


def _chunk(path, off, ident=None):
    """Complete lines of path from byte off (a line start) on, at most READ_MAX bytes. -> (records, new_off, ident).
    off past the end (truncated or rotated), not at a line start, or a different file than the cursor saw (inode or
    first bytes changed; ident = {"i": inode, "h": crc of the first l bytes, "l": l}): read from 0. A fresh reader
    (off None) starts at the last READ_MAX bytes. The last partial line is left for the next call."""
    try:
        with open(path, "rb") as f:
            st = os.fstat(f.fileno())
            size = st.st_size
            nl = min(32, size)
            new_ident = {"i": st.st_ino, "h": zlib.crc32(f.read(nl)) & 0xffffffff, "l": nl}
            skip_first = False
            if off is None:
                off = max(0, size - READ_MAX)
                skip_first = off > 0
            elif off > size:
                off = 0
            elif off > 0:
                if isinstance(ident, dict) and isinstance(ident.get("l"), int):
                    f.seek(0)
                    if ident.get("i") != st.st_ino or ident.get("h") != (zlib.crc32(f.read(ident["l"])) & 0xffffffff):
                        off = 0
                if off > 0:
                    f.seek(off - 1)
                    if f.read(1) != b"\n":
                        off = 0
            f.seek(off)
            data = f.read(READ_MAX)
    except OSError:
        return [], off or 0, ident
    end = data.rfind(b"\n") + 1
    if end == 0 and len(data) >= READ_MAX:
        end = len(data)  # one giant line: skip it rather than stall
    body = data[:end]
    if skip_first:
        body = body[body.find(b"\n") + 1:]
    recs = []
    for ln in body.split(b"\n"):
        try:
            d = json.loads(ln)
        except ValueError:
            continue
        if isinstance(d, dict):
            recs.append(d)
    return recs, off + end, new_ident


def _sev(d, is_finding):
    if is_finding:
        try:
            return min(3, max(1, int(d.get("severity", 2))))
        except (TypeError, ValueError):
            return 2
    st, rc = str(d.get("state", "")), d.get("rc")
    if st in BAD_STATES or (isinstance(rc, int) and rc != 0):
        return 3
    return 1 if st == "done" else 2


def _wtext(d, is_finding):
    if is_finding:
        return str(d.get("line") or "%s %s" % (d.get("id", "?"), d.get("pattern", "")))
    s = "%s %s" % (d.get("id", "?"), d.get("state", ""))
    if isinstance(d.get("rc"), int):
        s += " rc%d" % d["rc"]
    r = str(d.get("reason") or "").strip()
    return s + (" (%s)" % r[:60] if r else "")


def _compose(items):
    """items: [(sev, ts, text)] -> one line <= LINE_MAX, most severe first, '+N more' when it does not all fit."""
    items.sort(key=lambda x: (-x[0], -x[1]))
    head, used = "tf-watch: ", []
    for i, it in enumerate(items):
        rest = len(items) - i - 1
        cand = head + ", ".join(used + [it[2]])
        tail = " (+%d more: tf-watch advise)" % rest if rest else ""
        if len(cand) + len(tail) > LINE_MAX:
            if not used:
                return (head + it[2])[:LINE_MAX - 3 - len(tail)] + "..." + (" (+%d more: tf-watch advise)" % rest if rest else "")
            left = len(items) - i
            return head + ", ".join(used) + " (+%d more: tf-watch advise)" % left
        used.append(it[2])
    return head + ", ".join(used)


def _news(sid, cur, now):
    """New records for this session from notices.jsonl and findings.jsonl; updates cur offsets and seqs."""
    items = []
    fresh_cut = now - 3600
    for key, name, is_f in (("n", "notices.jsonl", False), ("f", "findings.jsonl", True)):
        recs, new_off, ident = _chunk(os.path.join(WATCH, name), cur.get(key + "o"), cur.get(key + "i"))
        first = cur.get(key + "o") is None
        seqs = [r.get("seq") for r in recs if isinstance(r.get("seq"), int)]
        last = cur.get(key, 0)
        if seqs and max(seqs) < last:
            last = 0  # seq restarted (file replaced)
        top = last
        for r in recs:
            q = r.get("seq")
            if not isinstance(q, int) or q <= last:
                continue
            top = max(top, q)
            rs = r.get("sid")
            ts = r.get("ts") if isinstance(r.get("ts"), (int, float)) else now
            if rs == sid or (not rs and (not first or ts >= fresh_cut)):
                if rs == sid and first and ts < fresh_cut:
                    continue  # history from before this session's first prompt hour
                items.append((_sev(r, is_f), ts, _wtext(r, is_f), (r.get("id"), r.get("pattern"))))
        cur[key], cur[key + "o"] = top, new_off
        if isinstance(ident, dict):
            cur[key + "i"] = ident
    seen, out = set(), []
    for it in sorted(items, key=lambda x: (-x[0], -x[1])):
        if it[3] in seen:
            continue
        seen.add(it[3])
        out.append(it[:3])
    return out


def watch_hook(inp, event, emit=None):
    """Print at most one line for the main session. Fast path: both files unchanged since the last call -> only the
    optional down check. Subagents (agent_id) deliver nothing and move no cursor. The cursor (and the down-line
    stamp) move only after the line was composed and handed to emit() (main prints it); without emit the result is
    returned instead."""
    sid = inp.get("session_id")
    if not isinstance(sid, str) or not SID_OK.match(sid):
        return None
    if event == "PostToolUse":
        inbox_hint(inp, sid)
    if inp.get("agent_id"):
        return None
    cdir = os.path.join(WATCH, "cursors")
    nf, ff = os.path.join(WATCH, "notices.jsonl"), os.path.join(WATCH, "findings.jsonl")
    sig = _sig(nf) + "|" + _sig(ff)
    spath = os.path.join(cdir, sid + ".stat")
    try:
        with open(spath, encoding="utf-8") as f:
            changed = f.read(256).strip() != sig
    except OSError:
        changed = sig != "-|-"
    line = None
    commits = []
    if changed:
        cur = _read_cursor(os.path.join(cdir, sid))
        items = _news(sid, cur, time.time())
        if items:
            line = _compose(items)
        commits.append(lambda: (_put(os.path.join(cdir, sid), json.dumps(cur, separators=(",", ":"))), _put(spath, sig)))
    if line is None and os.path.exists(os.path.join(WATCH, "installed")) and hb_state() == "stale":
        stamp = os.path.join(cdir, sid + ".down")
        try:
            due = time.time() - os.stat(stamp).st_mtime >= DOWN_EVERY
        except OSError:
            due = True
        if due:
            commits.append(lambda: _put(stamp, "1"))
            line = "tf-watchd is down: tf-watch check"
    elif line is None and os.path.exists(os.path.join(WATCH, "installed")) and hb_state() == "fresh" \
            and task_scan_failing():
        stamp = os.path.join(cdir, sid + ".taskfail")
        try:
            due = time.time() - os.stat(stamp).st_mtime >= DOWN_EVERY
        except OSError:
            due = True
        if due:
            commits.append(lambda: _put(stamp, "1"))
            line = "watch: task scan failing (tf-watch check)"
    out = {"hookSpecificOutput": {"hookEventName": event, "additionalContext": line}} if line is not None else None
    if out is not None and emit is not None:
        emit(out)
    for c in commits:
        c()
    return None if emit is not None else out


def inbox_hint(inp, sid):
    """Bash and Monitor calls leave a small record for the daemon (label harness tasks, see behaviour).
    Skipped when no daemon is alive: nobody would read it and the directory would only grow."""
    tool = inp.get("tool_name")
    if tool not in ("Bash", "Monitor") or hb_state() != "fresh":
        return
    ti = inp.get("tool_input") if isinstance(inp.get("tool_input"), dict) else {}
    resp = inp.get("tool_response")
    tid = None
    if isinstance(resp, dict):
        tid = resp.get("backgroundTaskId") or resp.get("taskId")
    elif isinstance(resp, str):
        mo = re.search(r"\bb[a-z0-9]{8}\b", resp)
        tid = mo.group(0) if mo else None
    if tid is not None and not isinstance(tid, str):
        tid = None
    rec = {"sid": sid, "ts": int(time.time()), "tool": tool, "cmd": mask(str(ti.get("command") or ""))[:200],
           "run_in_background": bool(ti.get("run_in_background")), "backgroundTaskId": tid}
    name = "%s-%d-%d.json" % (sid, int(time.time() * 1000), os.getpid())
    _put(os.path.join(WATCH, "inbox", name), json.dumps(rec, separators=(",", ":")))


def _project_names(cwd):
    names, d = [], cwd
    if isinstance(cwd, str) and cwd:
        names.append(os.path.basename(cwd.rstrip("/")))
        while d and d != "/" and d != os.path.dirname(d):
            if os.path.exists(os.path.join(d, ".git")):
                names.insert(0, os.path.basename(d))
                break
            d = os.path.dirname(d)
    return [n for n in dict.fromkeys(names) if n and SID_OK.match(n)]


def handoff_line(inp):
    """One summary line from handoff/<project>.md (project = git root name or cwd name), shown once, then
    renamed to .seen."""
    for name in _project_names(inp.get("cwd")):
        p = os.path.join(WATCH, "handoff", name + ".md")
        try:
            with open(p, encoding="utf-8", errors="replace") as f:
                text = f.read(4096)
            os.rename(p, p + ".seen")
        except OSError:
            continue
        body = " ".join(x.strip() for x in text.splitlines() if x.strip() and not x.lstrip().startswith("#"))
        if body:
            return {"hookSpecificOutput": {"hookEventName": "SessionStart",
                                           "additionalContext": ("tf-watch hand-off: " + mask(body))[:LINE_MAX]}}
    return None


INDEX_FRESH = 6 * 3600   # a saved index check younger than this is trusted
INDEX_WAIT = 2.0         # seconds for a fresh `tf-doctor index --save` run


def _git_root(cwd):
    d = cwd if isinstance(cwd, str) and os.path.isabs(cwd) else None
    while d and d != os.path.dirname(d):
        if os.path.exists(os.path.join(d, ".git")):
            return os.path.realpath(d)
        d = os.path.dirname(d)
    return None


def index_line(inp):
    """G1: one SessionStart line when the code index check of this repo has problems. Silent when ok, when cwd is not
    a git repo, or when the check cannot finish in INDEX_WAIT seconds."""
    root = _git_root(inp.get("cwd"))
    if not root:
        return None
    path = os.path.join(STATE, "index-status", re.sub(r"[^A-Za-z0-9._-]+", "_", root.strip("/")) + ".json")
    try:
        fresh = time.time() - os.stat(path).st_mtime < INDEX_FRESH
    except OSError:
        fresh = False
    if not fresh:
        import shlex
        import subprocess
        bindir = os.path.join(os.path.dirname(os.path.dirname(os.path.realpath(__file__))), "bin")
        cmd = [sys.executable, "-I", os.path.join(bindir, "tf-doctor"), "index", "--save", "--repo", root]
        seam = _seam("TF_HOOK_INDEX_CMD")  # test-only seam
        if seam:
            cmd = shlex.split(seam)
        try:
            subprocess.run(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                           timeout=INDEX_WAIT)
        except (OSError, subprocess.SubprocessError):
            return None
    try:
        with open(path, encoding="utf-8") as f:
            st = json.load(f)
        probs = [str(x) for x in st.get("problems") or [] if str(x).strip()]
    except (OSError, ValueError, AttributeError):
        return None
    if not probs:
        return None
    more = " (+%d more: tf-doctor index)" % (len(probs) - 1) if len(probs) > 1 else ""
    head = "tierflow: code index problem: "
    first = " ".join(probs[0].split())[:max(20, LINE_MAX - len(head) - len(more))]
    return {"hookSpecificOutput": {"hookEventName": "SessionStart", "additionalContext": head + first + more}}


def _emit(out):
    sys.stdout.write(json.dumps(out))
    sys.stdout.flush()


def main(argv):
    try:
        ev = argv[1] if len(argv) > 1 else ""
        inp = json.loads(sys.stdin.buffer.read(2 * 1024 * 1024).decode("utf-8", "replace"))
        if not isinstance(inp, dict):
            return 0
        m = mode()
        if ev == "pre-agent":
            note_dispatch(inp)
        if ev == "pre-tool":
            out = h34(inp, m) or h6(inp, m)
        elif ev in ("user-prompt", "post-tool"):
            out = watch_hook(inp, "UserPromptSubmit" if ev == "user-prompt" else "PostToolUse", emit=_emit)
        elif ev == "session-start":
            session_start(inp, m)
            out = handoff_line(inp) or index_line(inp)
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
