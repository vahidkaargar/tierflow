#!@PY@ -IS
"""tierflow lock hook: the managed, root-owned PreToolUse hook (JSON on stdin). Python 3.9+, stdlib and sibling modules only.

Registered by the managed settings drop-in as `@PY@ -IS /usr/local/libexec/tierflow/tf_lock_hook.py` (exec form, no shell).
All logic lives in tf_lock_core.py next to this file (cached byte code; a long main script is recompiled on every call).
The three stamp lines below are rewritten by lock/stamp.py at install. Installed: no argv, no TF_* variable, a baked lock root.
The repo copy (flag off) needs `--root DIR` and denies everything without it. See docs/specs/2026-12-19-tierflow-1.15-real-lock.md.
1.21 soft gates: if the core cannot load, a small fallback scans the call text with the hard list (hard.json next to this file) and denies only
when a HARD keyword is in it (or the list cannot be read); anything else is allowed with one warning line.
"""
import json
import os
import sys

INSTALLED = False
LOCK_ROOT = None
PY = None


def _deny(why):
    hard = "unknown"
    try:
        import re
        raw = sys.stdin.buffer.read(8 * 1024 * 1024).decode("utf-8", "replace")
        try:   # judge the decoded command text, not its JSON escaping
            parts = [v for v in (json.loads(raw).get("tool_input") or {}).values() if isinstance(v, str)]
            if parts:
                raw = "\n".join(parts)
        except BaseException:  # noqa: BLE001
            pass
        st = os.lstat(os.path.join(os.path.dirname(os.path.abspath(__file__)), "hard.json"))
        if INSTALLED and (st.st_uid != 0 or st.st_mode & 0o022):
            raise ValueError("hard list not trusted")
        with open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "hard.json"), "r", encoding="utf-8") as f:
            classes = json.load(f)["classes"]
        need = ("sudo", "delete-data", "deploy", "secrets", "firewall", "ad", "audit-trail", "gate-integrity")
        if not all(isinstance(classes.get(c), dict) and classes[c].get("keywords") for c in need):
            raise ValueError("hard list is missing a class or has an empty keyword list")
        t = re.sub(r"\$'((?:[^'\\]|\\.)*)'", lambda m: re.sub(r"\\(x[0-9A-Fa-f]{1,2}|[0-7]{1,3}|.)", lambda e: (chr(int(e.group(1)[1:], 16)) if e.group(1)[0] == "x" and len(e.group(1)) > 1 else chr(int(e.group(1), 8) & 255) if e.group(1)[0] in "01234567" else e.group(1)), m.group(1)), raw)
        norm = re.sub(r"[ \t\f\v]+", " ", re.sub(r"[,\[\]]", " ", re.sub(r"[\\'\"]", "", t.replace("\\\n", ""))))
        hard = None
        for cid, spec in classes.items():
            if any(re.search(p, x) for p in spec.get("keywords", ()) for x in (raw, norm)):
                hard = cid
                break
    except BaseException:  # noqa: BLE001  no readable hard list: deny
        hard = "unknown"
    if hard:
        sys.stdout.write(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                         "permissionDecisionReason": "TierFlow blocked this call: the lock hook could not start (%s) and the text holds a hard-class word (%s), so it stops when it cannot be sure." % (why, hard)}}))
    else:
        sys.stdout.write(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "additionalContext":
                         "TierFlow warning: the lock hook could not start (%s), so this call was not checked. Nothing in it is in a hard class, so it is allowed." % why}}))
    sys.stdout.flush()
    os._exit(0)


if __name__ == "__main__":
    try:
        sys.path.insert(0, "/usr/local/libexec/tierflow" if INSTALLED else os.path.dirname(os.path.abspath(__file__)))
        import tf_lock_core as _core
    except BaseException as _e:  # noqa: BLE001  fail closed
        _deny(type(_e).__name__)
    _core.main(INSTALLED, LOCK_ROOT, sys.argv)
