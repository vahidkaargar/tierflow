#!/usr/bin/env python3
"""tierflow switch hook: the seven hard-stop switches at the tool-call gate (PreToolUse hook, JSON on stdin).

This file is the hook entry and the import point (tf-land and tf-switch load it with SourceFileLoader). The code lives in
tf_switch_core.py next to it so Python can cache its byte code: a 1800-line main script is recompiled on every call
(about 40 ms), an imported module is not. FAILS CLOSED: if the core cannot load, the call is denied.
Threat model, switch format and the library API are in the docstring of tf_switch_core.py.

1.15 SHIM: when the real lock is installed (the root lock directory exists) the managed, root-owned hook is the authority
and this plugin hook exits 0 at once, without reading anything else. When it is not installed this is the old advisory check
("not locked" in the deny text). The root test below is the same rule as tf_switch_core.lock_root() (kept here so the
installed path does not load the 2000-line core); tests/v111-switch.sh checks that the two agree.
"""
import json
import os
import sys

_HERE = os.path.dirname(os.path.abspath(__file__))


def _lock_root_installed():
    """True when the real lock root exists. Test mode: TF_LOCK_ROOT (a temp dir owned by this user holding .tf-lock-test)."""
    try:
        t = os.environ.get("TF_LOCK_ROOT")
        if t:
            import tempfile
            rt = os.path.realpath(t)
            tmps = {os.path.realpath(x) for x in ("/tmp", "/private/tmp", tempfile.gettempdir())}
            try:  # macOS per-user temp dir (test mode only: TF_LOCK_ROOT)
                tmps.add(os.path.realpath(os.confstr(65537)))
            except (AttributeError, ValueError, OSError):
                pass
            real = {"linux": "/var/lib/tierflow/lock", "darwin": "/var/db/tierflow/lock"}
            reals = [os.path.realpath(v) for k, v in real.items() if sys.platform.startswith(k)]
            return (any(rt.startswith(x.rstrip("/") + "/") for x in tmps) and os.stat(rt).st_uid == os.getuid()
                    and os.path.isfile(os.path.join(rt, ".tf-lock-test")) and rt not in reals)
        for k, v in {"linux": "/var/lib/tierflow/lock", "darwin": "/var/db/tierflow/lock"}.items():
            if sys.platform.startswith(k):
                return os.path.isdir(v)
    except Exception:  # noqa: BLE001  any doubt: not installed, so the old check runs
        return False
    return False


if __name__ == "__main__" and _lock_root_installed():
    sys.exit(0)

if _HERE not in sys.path:
    sys.path.insert(0, _HERE)
try:
    import tf_switch_core as _core
except BaseException as _e:  # noqa: BLE001  fail closed
    if __name__ == "__main__":
        sys.stdout.write(json.dumps({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny",
                         "permissionDecisionReason": "TierFlow blocked this call: the switch check could not load (%s) and it stops when it cannot be sure. (Switches are not locked.)" % type(_e).__name__}}))
        sys.exit(0)
    raise
globals().update({_k: _v for _k, _v in vars(_core).items() if not _k.startswith("__")})

if __name__ == "__main__":
    _core.main()
