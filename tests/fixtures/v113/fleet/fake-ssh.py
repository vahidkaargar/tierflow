"""Fake ssh for tests: logs the call, answers by alias. Env: TF_FAKE_LOG, TF_FAKE_DOWN (aliases, rc 255), TF_FAKE_HANG (aliases)."""
import os, sys, time
a = sys.argv[1:]
i = 0
while i < len(a) and a[i] == "-o":
    i += 2
opts = " ".join(a[:i])
if i < len(a) and a[i] == "--":
    i += 1
alias, cmd = a[i], " ".join(a[i + 1:])
log = os.environ.get("TF_FAKE_LOG")
if log:
    with open(log, "a") as f:
        f.write("ssh [%s] %s %s\n" % (opts, alias, cmd))
if alias in os.environ.get("TF_FAKE_HANG", "").split(","):
    time.sleep(30)
if alias in os.environ.get("TF_FAKE_DOWN", "").split(","):
    print("ssh: connect to host timed out", file=sys.stderr)
    sys.exit(255)
if cmd.startswith("tf-fleet accept"):
    body = sys.stdin.read()
    if log:
        with open(log + ".stdin", "a") as f:
            f.write(body)
    if os.environ.get("TF_FAKE_ACCEPT_RC"):
        sys.exit(int(os.environ["TF_FAKE_ACCEPT_RC"]))
    print("accepted")
elif cmd == "echo tf-fleet-ok":
    print("tf-fleet-ok")
