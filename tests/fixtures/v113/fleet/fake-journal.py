"""Fake systemd-cat: one CALL line with the argv, then the lines it was given, appended to TF_FAKE_JLOG."""
import os, sys
with open(os.environ["TF_FAKE_JLOG"], "a") as f:
    f.write("CALL %s\n" % " ".join(sys.argv[1:]))
    f.write(sys.stdin.read())
