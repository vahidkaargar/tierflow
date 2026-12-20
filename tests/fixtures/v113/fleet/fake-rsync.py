"""Fake rsync for tests: copies <alias>:<path> from fixtures/remote/<alias>/<path>. Env: TF_FAKE_LOG, TF_FAKE_FIXROOT,
TF_FAKE_DOWN (rc 255), TF_FAKE_PARTIAL=N (cut every .jsonl to N bytes, rc 23)."""
import os, shutil, sys
a = sys.argv[1:]
args, i, ssh_e = [], 0, ""
while i < len(a):
    if a[i] == "-e":
        ssh_e = a[i + 1]
        i += 2
        continue
    if not a[i].startswith("-"):
        args.append(a[i])
    i += 1
src, dst = args[-2], args[-1]
alias, _, path = src.partition(":")
log = os.environ.get("TF_FAKE_LOG")
if log:
    with open(log, "a") as f:
        f.write("rsync [%s] %s\n" % (ssh_e, src))
if alias in os.environ.get("TF_FAKE_DOWN", "").split(","):
    sys.exit(255)
root = os.path.join(os.environ["TF_FAKE_FIXROOT"], "remote", alias, path)
if not os.path.exists(root):
    sys.exit(23)
os.makedirs(dst, exist_ok=True)
rc = 0
if os.path.isdir(root):
    for nm in sorted(os.listdir(root)):
        shutil.copy(os.path.join(root, nm), os.path.join(dst, nm))
else:
    shutil.copy(root, dst)
cut = os.environ.get("TF_FAKE_PARTIAL")
if cut:
    for nm in os.listdir(dst):
        if nm.endswith(".jsonl"):
            p = os.path.join(dst, nm)
            data = open(p, "rb").read()[:int(cut)]
            open(p, "wb").write(data)
            rc = 23
sys.exit(rc)
