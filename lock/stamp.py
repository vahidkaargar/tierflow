#!/usr/bin/env python3
"""Stamp the installed copies of the lock code. Run by lock/install-lock.sh as root with `PY -IS`.

usage: stamp.py LIBEXEC_DIR LOCK_ROOT PY

In every *.py file and in tf-lockctl of LIBEXEC_DIR it rewrites, at column 0:
    INSTALLED = False|True   ->  INSTALLED = True
    LOCK_ROOT = <anything>   ->  LOCK_ROOT = "<LOCK_ROOT>"
    PY = <anything>          ->  PY = "<PY>"
and in the first line of tf-lockctl `#!@PY@ -IS` -> `#!<PY> -IS`.
tf_lock_hook.py and tf-lockctl must each hold exactly one INSTALLED line, or the stamp fails (exit 1).
When hard.json (the 1.21 hard list, root-owned copy next to the core) is in LIBEXEC_DIR it must be a regular file (no symlink) that parses
as a JSON object with a "classes" map; otherwise the stamp fails (exit 1). A missing hard.json is allowed (the core then uses its built-in table).
Idempotent. Python 3.9 compatible, stdlib only. Exit: 0 ok, 1 stamp failed, 2 usage.
"""
import json
import os
import re
import sys

SAFE = re.compile(r"^/[A-Za-z0-9/._+-]+$")
RE_INST = re.compile(r"^INSTALLED = (False|True)[ \t]*$", re.M)
RE_ROOT = re.compile(r"^LOCK_ROOT = .*$", re.M)
RE_PY = re.compile(r"^PY = .*$", re.M)
MUST = ("tf_lock_hook.py", "tf-lockctl")


def stamp_text(name, text, lock_root, py):
    n_inst = len(RE_INST.findall(text))
    text = RE_INST.sub("INSTALLED = True", text)
    text = RE_ROOT.sub(lambda m: "LOCK_ROOT = " + json.dumps(lock_root), text)
    text = RE_PY.sub(lambda m: "PY = " + json.dumps(py), text)
    if name == "tf-lockctl" and text.startswith("#!@PY@"):
        text = "#!" + py + text[len("#!@PY@"):]
    return text, n_inst


def main(argv):
    if len(argv) != 4:
        sys.stderr.write(__doc__)
        return 2
    libexec, lock_root, py = argv[1], argv[2], argv[3]
    for v in (libexec, lock_root, py):
        if not SAFE.match(v):
            sys.stderr.write("stamp: unusable path: %r\n" % v)
            return 1
    if not os.path.isdir(libexec):
        sys.stderr.write("stamp: not a directory: %s\n" % libexec)
        return 1
    names = sorted(n for n in os.listdir(libexec) if n.endswith(".py") or n == "tf-lockctl")
    for must in MUST:
        if must not in names:
            sys.stderr.write("stamp: missing %s\n" % must)
            return 1
    hj = os.path.join(libexec, "hard.json")
    if os.path.lexists(hj):
        try:
            if os.path.islink(hj):
                raise ValueError("symlink")
            with open(hj, "r", encoding="utf-8") as f:
                d = json.load(f)
            if not isinstance(d, dict) or not isinstance(d.get("classes"), dict) or not d["classes"]:
                raise ValueError("no classes map")
        except (OSError, ValueError) as e:
            sys.stderr.write("stamp: hard.json is not usable: %s\n" % e)
            return 1
        print("checked hard.json")
    for name in names:
        path = os.path.join(libexec, name)
        if os.path.islink(path):
            sys.stderr.write("stamp: refuses a symlink: %s\n" % path)
            return 1
        with open(path, "r", encoding="utf-8") as f:
            text = f.read()
        new, n_inst = stamp_text(name, text, lock_root, py)
        if name in MUST and n_inst != 1:
            sys.stderr.write("stamp: %s needs exactly one 'INSTALLED = ...' line, found %d\n" % (name, n_inst))
            return 1
        if name == "tf-lockctl" and "@PY@" in new.split("\n", 1)[0]:
            sys.stderr.write("stamp: tf-lockctl shebang still holds @PY@\n")
            return 1
        if new != text:
            tmp = path + ".stamp.tmp"
            with open(tmp, "w", encoding="utf-8") as f:
                f.write(new)
            os.chmod(tmp, os.stat(path).st_mode & 0o7777)
            os.replace(tmp, path)
        print("stamped %s" % name)
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
