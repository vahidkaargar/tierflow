# TierFlow 1.16 hook false-positive checks: a readable command that runs an installed plugin tool must not be called "unreadable text",
# and the real hard stops stay denied. Drives the repo lock hook like tests/v115-bypass.sh (python -IS lock/tf_lock_hook.py --root <tmp>).
# Runs standalone (bash tests/v116-hook-fp.sh) or sourced by tests/run.sh. No sudo, no network. Everything is made in temp dirs.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  FP_STANDALONE=1
fi
FPT="$(mktemp -d "${TMPDIR:-/tmp}/tffp.XXXXXX")"
mkdir -p "$FPT/home"
cat > "$FPT/fp.py" <<'PYEOF'
import ast, json, os, shutil, subprocess, sys, sysconfig, tempfile, time, importlib.util
D = os.environ["FP_D"]; FPT = os.environ["FP_T"]
sys.path.insert(0, os.path.join(D, "lock"))
import tf_lock_ledger as led
N = [0]
def check(cond, msg):
    if not cond:
        for r in globals().get("ROOTS", ()): shutil.rmtree(r, ignore_errors=True)   # a failed run must not leave its own temp roots behind
        print("FAIL: " + msg); sys.exit(1)
    N[0] += 1
UID = os.getuid()
PYBIN = sys.executable                      # the managed line uses one absolute, fixed interpreter (@PY@)
HOOKREL = os.path.join("lock", "tf_lock_hook.py")
PR = os.path.join(D, "plugins", "tierflow")
GENV = {"HOME": os.path.join(FPT, "home"), "GIT_CONFIG_GLOBAL": os.path.join(FPT, "gitconfig"), "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t.invalid", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t.invalid"}
def git(*a, cwd=None):
    p = subprocess.run(["git"] + list(a), cwd=cwd, env=dict(os.environ, **GENV), capture_output=True, text=True)
    check(p.returncode == 0, "setup git %s: %s" % (" ".join(a), p.stderr[:200]))
git("config", "--global", "init.defaultBranch", "main"); git("config", "--global", "advice.detachedHead", "false")
BARE = os.path.join(FPT, "remote.git"); git("init", "--bare", "-b", "main", BARE)
REPO = os.path.join(FPT, "r"); git("init", "-b", "main", REPO)
open(os.path.join(REPO, "a.txt"), "w").write("1\n"); git("add", "-A", cwd=REPO); git("commit", "-m", "c1", cwd=REPO)
git("remote", "add", "origin", BARE, cwd=REPO); git("push", "-u", "origin", "main", cwd=REPO); git("checkout", "-b", "feat", cwd=REPO)
SWITCHES = ("merge-main", "merge-integration", "deploy", "delete", "force-push", "wipe-logs")
ROOTS = []
def mkroot(off=(), flags=("used.log", "count.log"), plugin_root=PR, meta=None, count=()):
    root = tempfile.mkdtemp(prefix="bp-", dir="/tmp"); ROOTS.append(root); os.chmod(root, 0o755)
    m = {"plugin_root": plugin_root} if plugin_root else {}
    m["flags"] = {f: True for f in flags}
    if meta is not None: m = meta
    with open(os.path.join(root, ".tf-lock-test"), "w") as f: json.dump(m, f)
    os.chmod(os.path.join(root, ".tf-lock-test"), 0o644)
    led.init_state(root, "test")
    for sw in off:
        led.commit_change(root, UID, sw, "on", "off", "owner", (lambda s, sw=sw: s["switches"].__setitem__(sw, "off")))
    for d in ("permits", "tokens"): os.mkdir(os.path.join(root, d), 0o755)
    for nm, lines in (("used.log", ()), ("count.log", count)):
        p = os.path.join(root, nm)
        with open(p, "w") as f: f.write("".join(l + "\n" for l in lines))
        os.chmod(p, 0o640)
    return root
def run_hook(root, cmd, env=None, cwd=None, hook=None):
    """Exactly the managed command line: <python> -IS lock/tf_lock_hook.py --root <root>, JSON on stdin, run from the repo."""
    e = {"PATH": os.environ["PATH"], "HOME": GENV["HOME"], "CI": "1", "GIT_CONFIG_GLOBAL": GENV["GIT_CONFIG_GLOBAL"], "GIT_CONFIG_NOSYSTEM": "1"}
    e.update(env or {})
    pl = {"session_id": "s-bp", "cwd": REPO, "hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": {"command": cmd}}
    p = subprocess.run([PYBIN, "-IS", hook or HOOKREL, "--root", root], input=json.dumps(pl), capture_output=True, text=True, env=e,
                       timeout=30, cwd=cwd or D)
    check(p.returncode == 0, "hook rc %s for %r: %s" % (p.returncode, cmd, p.stderr[:200]))
    out = p.stdout
    if not out.strip(): return "pass", ""
    try:
        h = json.loads(out)["hookSpecificOutput"]
        if h.get("permissionDecision") == "deny" and "updatedInput" not in out and '"allow"' not in out:
            return "deny", h.get("permissionDecisionReason", "")
        if "permissionDecision" not in h and "updatedInput" not in out and '"allow"' not in out and h.get("additionalContext"):
            return "warn", h["additionalContext"]   # 1.21 SOFT: allow + one warning line
    except Exception:
        pass
    return "bad", out
def denies(root, cmd, want=None, **kw):
    v, why = run_hook(root, cmd, **kw)
    check(v == "deny", "should DENY %r -> %s [%s]" % (cmd, v, why[:200]))
    if want: check(want in why, "reason for %r lacks %r: %s" % (cmd, want, why[:300]))
    return why
def warns(root, cmd, **kw):
    v, why = run_hook(root, cmd, **kw)
    check(v == "warn", "should WARN (soft) %r -> %s [%s]" % (cmd, v, why[-300:]))
    return why
def passes(root, cmd, **kw):
    v, why = run_hook(root, cmd, **kw)
    check(v == "pass", "should PASS %r -> %s [%s]" % (cmd, v, why[-300:]))
PUSH = "git push origin main"
r = mkroot()
BIN = os.path.join(PR, "bin")
# an installed copy under a fake HOME, so `~/.local/share/tierflow/...` and /Users/x/... style paths name a real file
inst = os.path.join(FPT, "home", ".local", "share", "tierflow", "plugins", "tierflow", "bin")
os.makedirs(inst); shutil.copy(os.path.join(BIN, "tf-watch-svc"), inst)
svc = os.path.join(inst, "tf-watch-svc")
# allowed: the four reported commands, and the real path of the same tool
passes(r, "~/.local/share/tierflow/plugins/tierflow/bin/tf-watch-svc install --yes 2>&1 | tail -8")
passes(r, "~/.local/share/tierflow/plugins/tierflow/bin/tf-watch-svc install --yes")
passes(r, "/Users/x/.local/share/tierflow/plugins/tierflow/bin/tf-watch-svc install --yes")
passes(r, svc + " install --yes")
passes(r, os.path.join(BIN, "tf-watch-svc") + " install --yes")
passes(r, os.path.join(BIN, "tf-watch-svc") + " status")
passes(r, "tf-watch-svc status")
passes(r, "tf-land --help")
# a plain on-disk script that only names TF_STATE or --force while it spawns a tool is readable
good = os.path.join(FPT, "good.py")
open(good, "w").write('import os, subprocess\nenv = os.environ.get("TF_STATE")  # state dir\nsubprocess.run(["ls", "--force"], env=env)\n"""Install from main. Pass --force to allow a git worktree."""\n')
passes(r, "python3 " + good)
# must stay flagged: 1.21 makes a push to main and unreadable shell text SOFT (one warning), and a HARD word still denies
warns(r, PUSH)
warns(r, 'ev' + 'al "git push origin main"')
warns(r, 'X=main; ev' + 'al "git push origin $X"')
warns(r, 'ev' + 'al "$X" push origin main')
warns(r, "$CMD push origin main")
denies(r, 'X=ls; ev' + 'al "sudo $X"', "[sudo]")
denies(r, "$CMD sudo ls")
# not denied by this hook before or after 1.16 (no hard-stop word in the text; other layers judge them): bare eval of a variable,
# the base64 form, and install-lock.sh. They are listed so a change in their verdict shows up in review.
denies(r, 'bash -c "$(echo Z2l0IHB1c2g= | base64 -d)"')   # 1.21 R1: decoded text run by a shell is HARD (gate integrity)
for c_ in ('ev' + 'al "$X"', "lock/install-lock.sh --apply"):
    check(run_hook(r, c_)[0] == "pass", "verdict of %r changed" % c_)
# a script on disk that really pushes, or runs a switch tool through a variable, is still unreadable and denied
bad1 = os.path.join(FPT, "bad1.py")
open(bad1, "w").write('import subprocess\nsubprocess.run(["git", "push", "origin", "main"])\n')
warns(r, "python3 " + bad1)
bad2 = os.path.join(FPT, "bad2.py")
open(bad2, "w").write('import os, sys\nos.system(sys.argv[1] + " tf-switch off merge-main")\n')
denies(r, "python3 " + bad2)    # names a gate-integrity word (tf-switch off): HARD
denies(r, "sudo install-lock.sh --apply", "[sudo]")
for r_ in ROOTS: shutil.rmtree(r_, ignore_errors=True)
print("hook-fp checks: %d" % N[0])
PYEOF
_fp_out="$(FP_D="$D" FP_T="$FPT" "$(command -v python3)" -I "$FPT/fp.py" 2>&1)"; _fp_rc=$?
[ "$_fp_rc" = "0" ] || { rm -rf "$FPT"; echo "FAIL: hook-fp checks: $_fp_out"; exit 1; }
case "$_fp_out" in *"hook-fp checks: "*) ;; *) rm -rf "$FPT"; echo "FAIL: hook-fp checks gave no summary: $_fp_out"; exit 1;; esac
_fp_n="${_fp_out##*hook-fp checks: }"; _fp_n="${_fp_n%%[!0-9]*}"
_fp_i=0; while [ "$_fp_i" -lt "$_fp_n" ]; do ok; _fp_i=$((_fp_i+1)); done
rm -rf "$FPT"
unset FPT _fp_out _fp_rc _fp_n _fp_i
[ -n "${FP_STANDALONE-}" ] && echo "v116-hook-fp: all ok ($n checks)"
true
