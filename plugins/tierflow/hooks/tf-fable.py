#!/usr/bin/env python3
"""tierflow Fable gate (PreToolUse hook for Agent|Task|Bash, JSON on stdin). Python 3.9+, stdlib only.

Usage: tf-fable.py pre

Only the leader may reach Fable, and only through `tf-fable ask` (wallet + question, 3 calls a day, 40k tokens a call).
This hook only ever DENIES. It never approves a call and never changes the call it was given.
Denied: an Agent or Task call whose model or subagent_type names fable (for every session, the leader's too: the answer
would be a subagent that runs on Fable outside the limits); a Bash command that runs claude with a fable model;
`tf-fable ask` from a session that is not the leader or from any subagent (agent_id present).
Silent (exit 0, no output) for everything else.

Speed: stdin is read as bytes and the call exits at once when it does not contain the word fable. Nothing but os and
sys is imported before that check. FAILS CLOSED after a match: any error, bad JSON, a damaged leader file, means deny.

The leader is one session id in $TF_STATE/switches/fable-leader.json, written only by `tf-fable leader set` (owner
terminal + typed word). The switches folder is one of the trail folders the switch hook keeps agents out of.
Each denial adds one tf.fable event (verdict deny, no command text).
Also denied: an Agent/Task call whose agent file (frontmatter `model:`) pins a fable model, and a claude call whose model name is
split by quotes. Residual (documented): a model id built from a variable or base64 with no fable word in the text.
Test seam (via tf_gate.seam(), so only on throwaway state with TF_TEST=1): TF_FABLE_CRASH raises inside the check after a match.
Env: TF_STATE (default ~/.claude/tierflow).
"""
import os
import sys

MAX_IN = 8 * 1024 * 1024
WORD = b"fable"
REASON = ("TierFlow blocked this call: Fable is reached only through `tf-fable ask`, and only the leader session may use it "
          "(3 calls a day). A worker that needs Fable can run `tf-fable request`.")


def state_dir():
    return os.environ.get("TF_STATE") or os.path.expanduser("~/.claude/tierflow")


def leader_path():
    return os.path.join(state_dir(), "switches", "fable-leader.json")


def read_leader():
    """-> the leader's session id, or None when no leader is set. Raises when the file is damaged (the caller denies)."""
    import json
    try:
        with open(leader_path(), "rb") as f:
            data = f.read(4096)
    except FileNotFoundError:
        return None
    v = json.loads(data)
    sid = v.get("session_id") if isinstance(v, dict) else None
    if not isinstance(sid, str):
        raise ValueError("leader file has no session_id")
    return sid or None


def day_file(ts=None):
    import time
    return os.path.join(state_dir(), "events", time.strftime("%Y-%m-%d", time.localtime(ts)) + ".jsonl")


def log_event(rec):
    """One O_APPEND line into today's event file. Returns True when written."""
    import json
    import time
    rec = dict(rec)
    rec.update({"ts": round(time.time(), 3), "v": 1, "event": "tf.fable"})
    path = day_file(rec["ts"])
    os.makedirs(os.path.dirname(path), mode=0o700, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_APPEND | os.O_CREAT, 0o600)
    try:
        os.write(fd, (json.dumps(rec, separators=(",", ":")) + "\n").encode("utf-8"))
        os.fsync(fd)
    finally:
        os.close(fd)
    return True


def is_leader_thread(inp):
    sid = inp.get("session_id")
    if inp.get("agent_id") or not isinstance(sid, str) or not sid:
        return False
    return read_leader() == sid


def _seam(name):
    """A test seam, read only through tf_gate.seam() (TF_TEST=1, marker file, throwaway state). Loaded after a match only."""
    import importlib.machinery
    import importlib.util
    ld = importlib.machinery.SourceFileLoader("tf_gate_fh", os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "bin", "tf_gate.py"))
    sp = importlib.util.spec_from_loader("tf_gate_fh", ld)
    m = importlib.util.module_from_spec(sp)
    ld.exec_module(m)
    return m.seam(name)


def agent_pins_fable(name, cwd):
    """True when the agent file for `name` (frontmatter `model:`) resolves to a fable model."""
    if not name or not name[0].isalnum() or any(not (ch.isalnum() or ch in ":._-") for ch in name):
        return False
    base = name.split(":")[-1]
    roots = [os.path.join(cwd or os.getcwd(), ".claude", "agents"), os.path.expanduser("~/.claude/agents")]
    here = os.path.normpath(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "agents"))
    roots.append(here)
    for r in roots:
        try:
            with open(os.path.join(r, base + ".md"), "r", encoding="utf-8", errors="replace") as f:
                head = f.read(4096)
        except OSError:
            continue
        if head.startswith("---"):
            fm = head.split("---", 2)[1] if head.count("---") >= 2 else head
            for ln in fm.splitlines():
                k, _, v = ln.partition(":")
                if k.strip().lower() == "model" and "fable" in v.lower():
                    return True
    return False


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


def hard_word(raw):
    """Fail mode: when the check itself broke, deny only if a HARD keyword is in the call text (no policy: deny)."""
    pol = _policy()
    if pol is None:
        return "unknown"
    try:
        import json
        d = json.loads(raw)
        ti = d.get("tool_input") if isinstance(d, dict) else None
        txt = "\n".join(str(v) for v in ti.values() if isinstance(v, str)) if isinstance(ti, dict) else ""
    except BaseException:  # noqa: BLE001
        txt = raw.decode("utf-8", "replace") if isinstance(raw, bytes) else str(raw)
    return pol.hard_keyword(txt)


def decide(raw):
    """-> a plain reason to deny, or None to stay silent. May raise: the caller turns any error into a deny."""
    import json
    inp = json.loads(raw)
    if not isinstance(inp, dict):
        raise ValueError("input is not an object")
    if "TF_FABLE_CRASH" in os.environ and _seam("TF_FABLE_CRASH"):
        raise RuntimeError("crash seam")
    tool = inp.get("tool_name")
    ti = inp.get("tool_input")
    if tool in ("Agent", "Task"):
        if not isinstance(ti, dict):
            raise ValueError("tool_input is not an object")
        named = " ".join(str(ti.get(k) or "") for k in ("model", "subagent_type")).lower()
        if "fable" in named or agent_pins_fable(str(ti.get("subagent_type") or ""), inp.get("cwd")):
            return REASON
        return None
    if tool != "Bash":
        return None
    cmd = ti.get("command") if isinstance(ti, dict) else None
    if not isinstance(cmd, str):
        raise ValueError("command is not text")
    import re
    c = cmd.lower()
    flat = re.sub(r"[\"'\\]", "", c)
    if re.search(r"(?<![\w-])claude(?![\w-])", flat) and re.search(r"(?:--[\w-]*model|\s-m)[=\s]*[\w./:@-]*f\w*able", flat) and "fable" in flat:
        return REASON  # quote-split or backslash-split name
    if re.search(r"(?<![\w-])claude(?![\w-])", c) and re.search(r"--model[=\s]*[$`]|base64", c) and "fable" in c:
        return REASON  # variable or encoded model next to the fable word
    if re.search(r"(?<![\w-])claude(?![\w-])", c) and re.search(
            r"(?:--[\w-]*model|\s-m|\w*model\w*=)[=\s'\"]*[\w./:@-]*fable", c):
        return REASON
    if re.search(r"tf-fable(?:\.py)?\s+ask\b", c):
        return None if is_leader_thread(inp) else REASON
    return None


def main(argv):
    if len(argv) < 2 or argv[1] != "pre":
        return 0
    try:
        raw = sys.stdin.buffer.read(MAX_IN)
    except (OSError, ValueError):
        return 0
    low = raw.lower()
    if WORD not in low and b'"agent"' not in low and b'"task"' not in low and not (b"claude" in low and b"model" in low and (b"$" in low or b"base64" in low)):
        return 0
    failed = False
    try:
        reason = decide(raw)
    except BaseException as e:  # noqa: BLE001  1.21: deny after a crash only when a HARD keyword is in the text
        failed = True
        reason = "TierFlow: the Fable check could not finish (%s)." % type(e).__name__
    if reason:
        import json
        hard = hard_word(raw) if failed else None
        if hard:
            try:
                log_event({"verdict": "deny"})
            except BaseException:  # noqa: BLE001
                pass
            sys.stdout.write(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                                                                "permissionDecisionReason": reason + " The text holds a hard-class word (%s), so it stops when it cannot be sure." % hard}}))
            return 0
        try:
            log_event({"verdict": "warn"})
        except BaseException:  # noqa: BLE001
            pass
        try:
            pol = _policy()
            if pol is not None:
                pol.log_decision(os.environ.get("TF_STATE") or os.path.expanduser("~/.claude/tierflow"), "tf-fable-check" if failed else "tf-fable", "", "", "")
        except BaseException:  # noqa: BLE001
            pass
        text = reason.replace("TierFlow blocked this call:", "TierFlow warning:") + (" Allowed, and noted in the decision log." if not failed else " The call was not checked; nothing in it is in a hard class.")
        sys.stdout.write(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext": text}}))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
