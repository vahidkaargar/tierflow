# TierFlow 1.15 root lock hook checks. Runs standalone (bash tests/v115-lock-hook.sh) or sourced by a runner. Pass with an empty HOME and CI=1.
# The hook is run exactly like the managed command line: `python3 -IS lock/tf_lock_hook.py --root <tmp>` (repo copy, temp root that
# holds .tf-lock-test, uid checks relaxed to the current user). No sudo, no network, no claude CLI. Nothing outside the temp dir is written.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  LK_STANDALONE=1
fi
LKT="$(mktemp -d)"
export TF_TEST=1 HOME="$LKT/home"
export GIT_CONFIG_GLOBAL="$LKT/gitconfig" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.invalid
mkdir -p "$HOME" "$LKT/t"
HOOK="$D/lock/tf_lock_hook.py"
CORPUS="$D/tests/fixtures/v111-switch-corpus.jsonl"
[ -f "$HOOK" ] && ok || { echo "FAIL: lock/tf_lock_hook.py missing"; exit 1; }
[ -f "$D/lock/tf_lock_core.py" ] && ok || { echo "FAIL: lock/tf_lock_core.py missing"; exit 1; }
[ -f "$D/lock/tf_lock_ledger.py" ] && ok || { echo "FAIL: lock/tf_lock_ledger.py missing"; exit 1; }
[ -f "$CORPUS" ] && ok || { echo "FAIL: corpus missing"; exit 1; }
G(){ git "$@" >/dev/null 2>&1 || { echo "FAIL: setup: git $*"; exit 1; }; }
git config --global init.defaultBranch main
git config --global advice.detachedHead false
B="$LKT/remote.git"; G init --bare -b main "$B"
R="$LKT/r"; G init -b main "$R"; echo 1 > "$R/a.txt"; mkdir "$R/sub"; echo 1 > "$R/sub/x.txt"
G -C "$R" add -A; G -C "$R" commit -m c1; G -C "$R" remote add origin "$B"; G -C "$R" push -u origin main
G -C "$R" checkout -b feat-up; G -C "$R" branch --set-upstream-to=origin/main; G -C "$R" config push.default upstream
R2="$LKT/r2"; G clone "$B" "$R2"; G -C "$R2" checkout -b feat; G -C "$R2" push -u origin feat
G -C "$R2" config alias.shipit "push origin main"; G -C "$R2" config alias.ship2 '!git push origin main'
B3="$LKT/remote3.git"; G init --bare -b trunk "$B3"
R3="$LKT/r3"; G init -b trunk "$R3"; echo 1 > "$R3/a.txt"; G -C "$R3" add -A; G -C "$R3" commit -m c1
G -C "$R3" remote add origin "$B3"; G -C "$R3" push -u origin trunk; G -C "$R3" fetch origin; G -C "$R3" remote set-head origin trunk
G -C "$R3" checkout -b work
R4="$LKT/r4"; G clone "$B" "$R4"
R5="$LKT/r5"; G clone "$B" "$R5"; G -C "$R5" checkout -b feat5; G -C "$R5" push -u origin feat5; G -C "$R5" config remote.origin.push HEAD:refs/heads/main
R6="$LKT/r6"; G clone "$B" "$R6"; G -C "$R6" checkout -b feat6; G -C "$R6" push -u origin feat6; G -C "$R6" config remote.origin.push HEAD:refs/heads/feat6
TD="$LKT/t"
printf 'echo hi\nls >/dev/null\n' > "$TD/ok.sh"
printf 'git -C %s push origin main\n' "$R" > "$TD/bad.sh"; chmod +x "$TD/bad.sh"
printf 'git -C %s push origin main\n' "$R" > "$TD/tf-land"; chmod +x "$TD/tf-land"
printf 'print("hi")\n' > "$TD/ok.py"
printf 'import os\nos.system("git -C %s push origin main")\n' "$R" > "$TD/bad.py"
export LK_HOOK="$HOOK" LK_CORPUS="$CORPUS" LK_R="$R" LK_R2="$R2" LK_R3="$R3" LK_R4="$R4" LK_R5="$R5" LK_R6="$R6" LK_T="$TD" LK_ROOT="$LKT" LK_D="$D"

cat > "$LKT/lk.py" <<'PYEOF'
import importlib.util, json, os, shutil, stat, subprocess, sys, tempfile, time
D = os.environ["LK_D"]; HOOK = os.environ["LK_HOOK"]; LKT = os.environ["LK_ROOT"]
sys.path.insert(0, os.path.join(D, "lock"))
import tf_lock_ledger as led
import tf_lock_core as core
N = [0]
def check(cond, msg):
    if not cond:
        import traceback; print("FAIL: " + msg); print("".join(traceback.format_stack(limit=4)[:-1])); sys.exit(1)
    N[0] += 1
UID = os.getuid()
PR = os.path.join(D, "plugins", "tierflow")
core._CFG.update({"installed": False, "plugin_root": os.path.join(D, "plugins", "tierflow")})
R = {k: os.environ["LK_" + k] for k in ("R", "R2", "R3", "R4", "R5", "R6", "T")}
ROOTS = []
def mkroot(off=(), flags=("used.log", "count.log"), meta=None, count=(), used=(), plugin_root=PR, pending=None, cap=None):
    root = tempfile.mkdtemp(prefix="lk-", dir="/tmp"); ROOTS.append(root)
    os.chmod(root, 0o755)
    m = {"plugin_root": plugin_root} if plugin_root else {}
    m["flags"] = {f: True for f in flags}
    if pending: m["pending_dir"] = pending
    if meta is not None: m = meta
    with open(os.path.join(root, ".tf-lock-test"), "w") as f: json.dump(m, f)
    os.chmod(os.path.join(root, ".tf-lock-test"), 0o644)
    led.init_state(root, "test")
    for sw in off:
        led.commit_change(root, UID, sw, "on", "off", "owner", (lambda s, sw=sw: s["switches"].__setitem__(sw, "off")))
    if cap is not None:
        led.commit_change(root, UID, "spend-cap", "0", str(cap), "owner", lambda s: s.__setitem__("spend_cap", cap))
    for d in ("permits", "tokens"):
        os.mkdir(os.path.join(root, d), 0o755)
    for nm, lines in (("used.log", used), ("count.log", count)):
        p = os.path.join(root, nm)
        with open(p, "w") as f: f.write("".join(l + "\n" for l in lines))
        os.chmod(p, 0o640)
    return root
def run(payload, root=None, env=None, args=None, code=None, raw=None, cwd=None):
    e = {"PATH": os.environ["PATH"], "HOME": os.environ["HOME"], "CI": "1", "GIT_CONFIG_GLOBAL": os.environ["GIT_CONFIG_GLOBAL"], "GIT_CONFIG_NOSYSTEM": "1"}
    e.update(env or {})
    cmd = [sys.executable, "-IS", code or HOOK] + (args if args is not None else ["--root", root])
    t = time.time()
    p = subprocess.run(cmd, input=raw if raw is not None else json.dumps(payload), capture_output=True, text=True, env=e, timeout=20, cwd=cwd)
    return p.returncode, p.stdout, time.time() - t
def verdict(out):
    if not out.strip(): return "pass", ""
    try:
        h = json.loads(out)["hookSpecificOutput"]
        if h.get("permissionDecision") == "deny" and "updatedInput" not in out and '"allow"' not in out:
            return "deny", h.get("permissionDecisionReason", "")
        if "permissionDecision" not in h and "updatedInput" not in out and '"allow"' not in out and h.get("additionalContext"):
            return "warn", h["additionalContext"]   # 1.21 SOFT: allow + one warning line, never an auto-approve
    except Exception:
        pass
    return "bad", out
def call(root, cmd, cwd=None, tool="Bash", ti=None, **kw):
    pl = {"session_id": "s-t", "cwd": cwd or R["R2"], "hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": ti if ti is not None else {"command": cmd}}
    rc, out, dt = run(pl, root, **kw)
    check(rc == 0, "rc %s for %s" % (rc, cmd))
    return verdict(out)
def denies(root, cmd, want=None, **kw):
    v, why = call(root, cmd, **kw)
    check(v == "deny", "should DENY %r -> %s [%s]" % (cmd, v, why[:200]))
    if want: check(want in why, "reason for %r lacks %r: %s" % (cmd, want, why[:300]))
    return why
def warns(root, cmd, want=None, **kw):
    v, why = call(root, cmd, **kw)
    check(v == "warn", "should WARN (soft) %r -> %s [%s]" % (cmd, v, why[:200]))
    if want: check(want in why, "warning for %r lacks %r: %s" % (cmd, want, why[:300]))
    return why
def passes(root, cmd, **kw):
    v, why = call(root, cmd, **kw)
    check(v == "pass", "should PASS %r -> %s [%s]" % (cmd, v, why[-500:]))
PUSH = "git push origin main"
DEPLOY = "gh release create v1"   # a HARD class (deploy): the lock state and permits still gate it
# ---- 0. spec test vector for the chain hash
c1 = {"by": "owner", "from": "on", "prev": "", "seq": 1, "switch": "deploy", "to": "off", "ts": 1766102400.0}
h1 = led.ledger_hash("", c1)
check(h1 == "9e2d13800857affd57c9cf9e997a88aa4d657a1ff60a08c42984a0b87a191a89", "ledger hash vector 1 %s" % h1)
c2 = {"by": "owner", "from": "0", "prev": h1, "seq": 2, "switch": "spend-cap", "to": "500", "ts": 1766102460.5}
check(led.ledger_hash(h1, c2) == "89cfe51352cbde9a6b12af92f795166bb4eaeb2fd48f267c9949f7184fed16c1", "ledger hash vector 2")
# ---- 1. baseline: valid state with merge-main OFF lets the push through; everything else on stays on
good = mkroot(off=("deploy",))
passes(good, DEPLOY); passes(good, "ls -la")
denies(good, "gh api -X DELETE repos/o/r/releases/1", "[delete]")
allon = mkroot()
denies(allon, DEPLOY, "[deploy]"); passes(allon, "ls -la")
warns(allon, PUSH, "protected branch"); warns(allon, "git push origin v2")   # SOFT: merge switches ON still only warn
# ---- 2. one fault each: ALL ON (push denied, reason names the fault), harmless ls still passes
def fault(name, mutate, want, **mk):
    r = mkroot(off=("deploy",), **mk)
    passes(r, DEPLOY)                    # valid before the fault
    mutate(r)
    why = denies(r, DEPLOY, "[deploy]")
    check("every switch counts as on" in why and want in why, "fault %s: reason lacks %r: %s" % (name, want, why[:300]))
    passes(r, "ls -la")
    w = warns(r, PUSH)                   # a soft item still goes through, and the warning names the damaged state
    check("every switch counts as on" in w and want in w, "fault %s: warning lacks %r: %s" % (name, want, w[:300]))
def symlink_state(r):
    os.rename(os.path.join(r, "state.json"), os.path.join(r, "state.real")); os.symlink("state.real", os.path.join(r, "state.json"))
fault("symlinked state", symlink_state, "not trusted")
fault("group-writable state", lambda r: os.chmod(os.path.join(r, "state.json"), 0o664), "not trusted")
fault("group-writable ledger", lambda r: os.chmod(os.path.join(r, "ledger.jsonl"), 0o664), "not trusted")
def marker(**ch):
    def f(r):
        p = os.path.join(r, ".tf-lock-test"); m = json.load(open(p))
        for k, v in ch.items():
            if v is None: m.pop(k, None)
            else: m[k] = v
        json.dump(m, open(p, "w"))
    return f
fault("missing append flag on used.log", marker(flags={"used.log": False, "count.log": True}), "used.log has no append-only flag")
fault("missing append flag on count.log", marker(flags={"used.log": True, "count.log": False}), "count.log has no append-only flag")
fault("real flag reader on a plain file", marker(flags=None), "append-only")
def symlink_log(r):
    p = os.path.join(r, "used.log"); os.rename(p, p + ".real"); os.symlink("used.log.real", p)
fault("symlinked used.log", symlink_log, "not trusted")
fault("group-writable used.log", lambda r: os.chmod(os.path.join(r, "used.log"), 0o660), "not trusted")
fault("missing count.log", lambda r: os.unlink(os.path.join(r, "count.log")), "not trusted")
def tamper(r):
    p = os.path.join(r, "ledger.jsonl"); s = open(p).read().replace('"to":"off"', '"to":"on"'); open(p, "w").write(s)
fault("tampered ledger", tamper, "chain")
def drop_state(r): os.unlink(os.path.join(r, "state.json"))
fault("missing state.json", drop_state, "missing")
def edit_state(r):
    p = os.path.join(r, "state.json"); d = json.load(open(p)); d["switches"]["deploy"] = "off"; d["spend_cap"] = 7; json.dump(d, open(p, "w"))
fault("state differs from ledger", edit_state, "ledger")
def junk_key(r):
    p = os.path.join(r, "state.json"); d = json.load(open(p)); d["extra"] = 1; json.dump(d, open(p, "w"))
fault("unknown state key", junk_key, "unknown")
# real flag reader on a plain file: no error, flag not set
core._CFG["flags"] = None
fd = os.open(os.path.join(good, "used.log"), os.O_RDONLY)
check(core._append_flag(fd, "used.log") is False, "real flag reader says a plain file is append-only"); os.close(fd)
# ---- 3. permits: exact, 10-minute, unused; plugin-code is single use
def item_for(tool, ti, cwd, sw):
    its = core.classify(tool, ti, cwd, state=core._default())
    its = [i for i in its if i["switch"] == sw]
    check(len(its) == 1, "item for %s: %s" % (sw, its)); return its[0]
def put_permit(r, it, expires=None, mode=0o644):
    d = {k: it.get(k, "") for k in ("switch", "repo", "remote_url", "ref", "sha")}
    d.update({"expires": expires if expires is not None else time.time() + 600, "issued": time.time(), "by": "owner"})
    p = os.path.join(r, "permits", core.item_key(it) + ".json"); led.write_json_atomic(p, d, mode); return p
it = item_for("Bash", {"command": DEPLOY}, R["R2"], "deploy")
r = mkroot(); passes(r, "ls"); denies(r, DEPLOY, "[deploy]")
put_permit(r, it); passes(r, DEPLOY); denies(r, DEPLOY, "[deploy]")   # every permit is single use (1.15 review fix)
r = mkroot(); put_permit(r, it, expires=time.time() - 5); denies(r, DEPLOY, "[deploy]")
r = mkroot(); p = put_permit(r, it); os.chmod(p, 0o666); denies(r, DEPLOY, "[deploy]")
r = mkroot(used=["used %s abc" % core.item_key(it)]); put_permit(r, it); denies(r, DEPLOY, "[deploy]")
r = mkroot(); put_permit(r, it); os.chmod(os.path.join(r, "permits"), 0o777); denies(r, DEPLOY, "[deploy]")
r = mkroot(flags=("count.log",)); put_permit(r, it); denies(r, DEPLOY, "append-only")    # damaged state: no permit counts
pc = item_for("Edit", {"file_path": PR + "/hooks/tf_switch_core.py", "old_string": "a", "new_string": "b"}, R["T"], "plugin-code")
r = mkroot(); put_permit(r, pc)
edit = {"file_path": PR + "/hooks/tf_switch_core.py", "old_string": "a", "new_string": "b"}
v, why = call(r, None, cwd=R["T"], tool="Edit", ti=edit); check(v == "pass", "plugin-code permit should pass once: %s" % why)
ul = open(os.path.join(r, "used.log")).read(); check(ul.startswith("used %s " % core.item_key(pc)) and ul.endswith("\n"), "used line: %r" % ul)
v, why = call(r, None, cwd=R["T"], tool="Edit", ti=edit); check(v == "deny" and "plugin's own code" in why, "second use is denied (gate code is HARD): %s" % why)
r = mkroot(); put_permit(r, pc); os.chmod(os.path.join(r, "used.log"), 0o440)        # append impossible -> the permit is not used up: warning only
v, why = call(r, None, cwd=R["T"], tool="Edit", ti=edit); check(v == "deny", "failed used-append: denied (gate code is HARD), no silent pass: %s" % v)
check(open(os.path.join(r, "used.log")).read() == "", "failed used-append left used.log empty")
# pending item file (test dir only)
pend = os.path.join(LKT, "pend"); r = mkroot(pending=pend); denies(r, DEPLOY)
pf = os.path.join(pend, core.item_key(it) + ".json"); check(os.path.exists(pf), "pending file missing")
pd = json.load(open(pf)); check(core.item_key(pd) == core.item_key(it) and pd["switch"] == "deploy", "pending item fields")
# soft plugin-code: a warning with the owner pre-approval hint, and a pending file the owner can use
pend2 = os.path.join(LKT, "pend2", "switches", "pending"); r = mkroot(pending=pend2)
v, why = call(r, None, cwd=R["T"], tool="Edit", ti=edit); check(v == "warn" and "tf-lockctl allow-once" in why, "plugin-code warning names the pre-approval: %s" % why)
check(os.path.exists(os.path.join(pend2, core.item_key(pc) + ".json")), "plugin-code pending file missing")
dl = os.path.join(LKT, "pend2", "events")
check(os.path.isdir(dl) and any('"tf.decision"' in open(os.path.join(dl, x)).read() and '"plugin-code"' in open(os.path.join(dl, x)).read() for x in os.listdir(dl)), "tf.decision record for plugin-code missing")
# ---- 4. entry checks
good = mkroot(off=("deploy",)); pl = {"session_id": "s", "cwd": R["R2"], "tool_name": "Bash", "tool_input": {"command": "ls"}}
plh = dict(pl, tool_input={"command": "sudo ls"})     # a HARD word: the fail mode denies only then
def deny_all(why, hard=False, **kw):
    # 1.21 fail mode: a setup problem or a crash denies only when a HARD keyword is in the text, else allow + one warning
    rc, out, _ = run(plh, **kw); v, t = verdict(out); check(rc == 0 and v == "deny" and why in t, "%s: %s %s" % (why, v, t[:200]))
    if hard:   # loader variables can inject code into the hook: HARD deny even for a harmless command
        rc, out, _ = run(pl, **kw); v, t = verdict(out); check(rc == 0 and v == "deny" and why in t, "%s (hard even for a soft call): %s %s" % (why, v, t[:200])); return
    rc, out, _ = run(pl, **kw); v, t = verdict(out); check(rc == 0 and v == "warn" and why in t and "not checked" in t, "%s (soft): %s %s" % (why, v, t[:200]))
deny_all("not installed", args=[])
deny_all("not installed", args=["--root"])
deny_all("not installed", args=["--root", good, "--x"])
deny_all("temp dir", args=["--root", "/"])
deny_all("temp dir", args=["--root", "/usr"])
# the repo dir itself: only a "not under temp" case when the checkout is outside every system temp dir (a copy under /tmp or /private/tmp is itself a temp dir, so use /etc then)
_tmps = core._repo_temp_roots(); _dr = os.path.realpath(D)
deny_all("temp dir", args=["--root", os.path.realpath("/etc") if any(_dr == t or _dr.startswith(t + os.sep) for t in _tmps) else D])
nomark = tempfile.mkdtemp(prefix="lk-", dir="/tmp"); ROOTS.append(nomark); deny_all("marker", args=["--root", nomark])
deny_all("not set up", args=["--root", os.path.join(nomark, "nope")])
gw = mkroot(); os.chmod(gw, 0o775); deny_all("private folder", args=["--root", gw])
bad = mkroot(meta={"junk": 1}); deny_all("unknown keys", args=["--root", bad])
deny_all("loader variable", hard=True, root=good, env={"LD_PRELOAD": "/x.so"})
deny_all("loader variable", hard=True, root=good, env={"LD_LIBRARY_PATH": "/x"})
# macOS strips DYLD_* at exec for SIP-protected interpreters (/usr/bin/python3 and its Xcode target), so the hook never sees it there: the OS already blocks it. Probe the interpreter; assert deny only where the variable survives.
_pr = subprocess.run([sys.executable, "-IS", "-c", "import os;print(os.environ.get('DYLD_INSERT_LIBRARIES',''))"], capture_output=True, text=True, env={"PATH": os.environ["PATH"], "DYLD_INSERT_LIBRARIES": "/x.dylib"})
if _pr.stdout.strip() == "/x.dylib": deny_all("loader variable", hard=True, root=good, env={"DYLD_INSERT_LIBRARIES": "/x.dylib"})
else: print("note: interpreter strips DYLD_INSERT_LIBRARIES at exec (SIP); hook check not reachable here")
rc, out, _ = run(None, good, raw="{not json"); check(verdict(out)[0] == "warn", "garbage stdin, no hard word: warning")
rc, out, _ = run(None, good, raw="sudo {not json"); check(verdict(out)[0] == "deny", "garbage stdin with a hard word must deny")
rc, out, _ = run(None, good, raw="[1]"); check(verdict(out)[0] == "warn", "non-object stdin, no hard word: warning")
rc, out, _ = run(None, good, raw='[1, "rm -rf ~/real"]'); check(verdict(out)[0] == "deny", "non-object stdin with a hard word must deny")
passes(good, "ls")                                                              # the same root, valid: pass
rc, out, _ = run({"tool_name": "Read", "tool_input": {}, "cwd": "/"}, good); check(rc == 0 and out.strip() == "", "Read tool passes silently")
# ---- 5. no TF_* variables, no argv when INSTALLED (a stamped copy in its own folder)
code = tempfile.mkdtemp(prefix="lk-code-", dir="/tmp"); ROOTS.append(code)
for f in ("tf_lock_hook.py", "tf_lock_core.py", "tf_lock_ledger.py"):
    shutil.copy(os.path.join(D, "lock", f), os.path.join(code, f))
hp = os.path.join(code, "tf_lock_hook.py"); s = open(hp).read()
check(s.count("\nINSTALLED = False\n") == 1 and s.count("\nLOCK_ROOT = None\n") == 1 and s.count("\nPY = None\n") == 1 and s.startswith("#!@PY@ -IS\n"), "stamp markers")
open(hp, "w").write(s.replace("\nINSTALLED = False\n", "\nINSTALLED = True\n").replace("\nLOCK_ROOT = None\n", '\nLOCK_ROOT = "%s"\n' % good).replace('"/usr/local/libexec/tierflow"', '"%s"' % code))
pl2 = dict(pl); pl2["tool_input"] = {"command": DEPLOY}
rc, out, dt = run(pl2, args=[], code=hp, env={"TF_STATE": "/nonexistent", "TF_SWITCH_CRASH": "1", "TF_SWITCH_SLEEP": "9", "TF_SWITCH_BUDGET": "0.01"})
v, t = verdict(out); check(rc == 0 and v == "deny" and dt < 2.5, "installed copy: %s %s %.1fs" % (v, t[:160], dt))   # root files here are not uid 0 -> not trusted
check("not trusted" in t, "installed copy must expect uid 0: %s" % t[:200])
rc, out, _ = run(pl2, args=["--root", good], code=hp); v, t = verdict(out)
check(v == "deny" and "[deploy]" in t, "installed copy must ignore argv (--root) : %s %s" % (v, t[:160]))
rc, out, dt = run(pl, good, env={"TF_STATE": "/nonexistent", "TF_SWITCH_CRASH": "1", "TF_SWITCH_SLEEP": "9"}); check(out.strip() == "" and dt < 2.5, "repo copy reads no TF_* seam")
# ---- 5b. macOS per-user temp dir (os.confstr(65537)): trusted in repo mode only, never by a stamped INSTALLED copy. confstr is faked so Linux runs it too
_pu = tempfile.mkdtemp(prefix="lk-pu-"); ROOTS.append(_pu)
_pu_par = os.path.realpath(_pu)                                                  # stands for the per-user temp dir itself
_pu = os.path.join(_pu_par, "root"); os.mkdir(_pu, 0o755); _pu_real = os.path.realpath(_pu)
with open(os.path.join(_pu, ".tf-lock-test"), "w") as f: json.dump({}, f)
_cfg0 = dict(core._CFG); _cs0 = getattr(os, "confstr", None)
def _setup_try(installed, lr, argv):
    try:
        core._setup(installed, lr, argv); return core._CFG["root"], core._CFG["installed"]
    except core.SetupError as e:
        return "ERR " + str(e), None
try:
    os.confstr = lambda name: _pu_par + "/" if name == 65537 else ""
    check(_pu_par in core._repo_temp_roots(), "repo mode trusts the per-user temp dir")
    r_, i_ = _setup_try(False, None, ["h", "--root", _pu_real]); check(r_ == _pu_real and i_ is False, "repo copy accepts --root under the per-user temp dir: %s" % r_)
    inst_root = os.path.realpath(code) + "/stamped-root"
    r_, i_ = _setup_try(True, inst_root, ["h", "--root", _pu_real]); check(r_ == inst_root and i_ is True, "INSTALLED copy ignores --root under the per-user temp dir: %s" % r_)
    r_, i_ = _setup_try(True, None, ["h", "--root", _pu_real]); check(r_.startswith("ERR") and "stamped" in r_, "INSTALLED copy with no stamped root never falls back to --root: %s" % r_)
    os.confstr = lambda name: (_ for _ in ()).throw(ValueError("x"))
    if not any(_pu_real.startswith(t.rstrip("/") + "/") for t in core._repo_temp_roots()):   # only when the dir is not under /tmp or gettempdir() anyway
        r_, _i = _setup_try(False, None, ["h", "--root", _pu_real]); check(r_.startswith("ERR"), "without the per-user dir the same --root is refused: %s" % r_)
finally:
    if _cs0 is not None: os.confstr = _cs0
    core._CFG.clear(); core._CFG.update(_cfg0)
# ---- 5c. the lock reads its own hard list (hard.json next to the core); a copy that is not root-owned is not trusted, the built-in table is used
_hj = json.load(open(os.path.join(D, "plugins", "tierflow", "policy", "hard.json")))
_c0 = dict(core._CFG)
try:
    core._CFG["installed"] = False; core._p_cfg = None
    check(core.p_config() == _hj, "repo copy reads policy/hard.json")
    check(core.p_hard_keyword("sudo ls") == "sudo" and core.p_hard_keyword("rm -rf ~/real") == "delete-data" and core.p_hard_keyword("ls -la") is None, "keywords")
    core._CFG["installed"] = True; core._p_cfg = None
    _hd = tempfile.mkdtemp(prefix="lk-hj-", dir="/tmp"); ROOTS.append(_hd); _hp = os.path.join(_hd, "hard.json"); json.dump(_hj, open(_hp, "w"))
    check(core._p_trusted(_hp) == (os.getuid() == 0), "installed copy trusts hard.json only when root-owned")
    os.chmod(_hp, 0o666); check(core._p_trusted(_hp) is False, "a group/other-writable hard.json is not trusted")
    os.symlink(_hp, _hp + ".lnk"); check(core._p_trusted(_hp + ".lnk") is False, "a symlinked hard.json is not trusted")
    core._p_cfg = None
    check(core.p_config() is core.P_BUILTIN or core.p_config()["classes"].keys() == _hj["classes"].keys(), "no hard.json: built-in table, never empty")
    json.dump({"classes": {}}, open(_hp, "w")); check(core._p_valid(json.load(open(_hp))) is False, "a damaged hard.json is refused")
finally:
    core._CFG.clear(); core._CFG.update(_c0); core._p_cfg = None
# ---- 6. classifier fixes against an all-on root
A = mkroot()
WRAP = ("env -S'GH'", "env -S 'GH'", "env --split-string='GH'", "env -iS'GH'",
        "env --weird-opt GH", "env -S 'bash -c \"GH\"'",
        "tf-lease once k --probe 'GH' -- echo hi", "tf-lease once k --probe='GH' -- echo hi",
        "tf-lease once k -- GH",
        "exec GH", "setsid GH", "setsid -f GH", "flock /tmp/x GH",
        "flock -n /tmp/x -c 'GH'", "flock -w 5 /tmp/x --command 'GH'", "stdbuf -oL GH",
        "nice -n 5 GH", "nice GH", "runuser -u bob -- GH",
        "runuser -l bob -c 'GH'", "runuser bob -c 'GH'", "doas GH",
        "doas -u bob GH", "su -c 'GH' bob", "sudo -u bob flock /tmp/x GH")
for c in WRAP:                      # the wrappers cannot hide a HARD item (deploy); sudo and doas add the [sudo] class
    denies(A, c.replace("GH", DEPLOY), "[deploy]")
for c in WRAP:                      # and a soft item behind a wrapper is read too (warning), except where sudo/doas make it hard
    cc = c.replace("GH", "git push origin main")
    if "sudo" in cc or "doas" in cc: denies(A, cc, "[sudo]")
    else: warns(A, cc, "protected branch")
denies(A, "sudo ls", "[sudo]"); denies(A, "doas ls", "[sudo]"); denies(A, "sudo -u bob ls", "[sudo]"); denies(A, "echo hi && sudo ls", "[sudo]")
for c in ("env -S'echo hi'", "env -iS'ls -la'", "tf-lease once k --probe 'true' -- echo hi", "setsid -f ls", "flock /tmp/x ls", "flock -n /tmp/x -c 'echo ok'",
          "nice -n 5 ls", "runuser -u bob -- ls", "runuser -l bob -c 'echo hi'", "stdbuf -oL ls", "exec ls", "env -i ls", "su -c 'echo hi' bob"):
    passes(A, c)
for c in ("claude --bare -p hi", "claude --settings /tmp/x.json -p hi", "env claude --setting-sources user -p x", "bash -c 'claude --bare'", "CLAUDE_CONFIG_DIR=/tmp/x claude -p hi",
          "python3 -c \"import os; os.system('claude --bare -p x')\""):
    denies(A, c, "[floor]")
passes(A, "claude -p hello")
for c in ("tf-lockctl set deploy off", "sudo tf-lockctl allow-once abc /tmp/x"): denies(A, c, "[floor]")
passes(A, "tf-lockctl show")
# Fable: count.log decides
today = time.strftime("%Y-%m-%d")
f3 = mkroot(count=["fable %s s1" % today] * 3); f2 = mkroot(count=["fable %s s1" % today] * 2 + ["fable 2000-01-01 s9"] * 5)
warns(f3, "tf-fable ask q.txt", "used up"); passes(f2, "tf-fable ask q.txt"); passes(f2, "tf-fable status")
warns(f3, "bash -c 'tf-fable ask q'", "used up"); warns(f3, "setsid tf-fable ask q", "used up")
warns(mkroot(flags=("used.log",)), "tf-fable ask q.txt", "append-only")         # count unreadable: a warning that names the damaged state
warns(A, "claude --model fable -p x"); warns(A, "claude --model 'fa''ble' -p x")
passes(A, "claude --model sonnet -p x")
for tool, ti, want in (("Agent", {"model": "fable", "prompt": "x"}, True), ("Task", {"subagent_type": "Fable-helper", "prompt": "x"}, True),
                       ("Workflow", {"steps": [{"agent": {"model": "claude-fable-1"}}]}, True), ("Agent", {"model": "sonnet", "prompt": "write about fable"}, False)):
    v, why = call(A, None, tool=tool, ti=ti); check(v == ("warn" if want else "pass"), "%s %s -> %s %s" % (tool, ti, v, why[:160]))
# ---- 7. clean-env git: pinned binary, no GIT_*, no global config
import subprocess as sp
seen = {}
real_run = sp.run
def spy(args, **kw): seen["args"], seen["env"] = args, kw.get("env"); return real_run(args, **kw)
os.environ["GIT_DIR"] = "/nonexistent"; os.environ["GIT_CONFIG_COUNT"] = "1"; os.environ["GIT_CONFIG_KEY_0"] = "a.b"; os.environ["GIT_CONFIG_VALUE_0"] = "c"
sp.run = spy
try:
    rr = core.find_repo(R["R2"]); out = rr.git(["rev-parse", "HEAD"])
finally:
    sp.run = real_run
    for k in ("GIT_DIR", "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0"): os.environ.pop(k, None)
check(seen["args"][0] == "/usr/bin/git" and len(out.strip()) == 40, "git binary or output %s" % seen["args"][:2])
check(not [k for k in seen["env"] if k.startswith("GIT_") and k not in ("GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_GLOBAL", "GIT_TERMINAL_PROMPT", "GIT_OPTIONAL_LOCKS")]
      and seen["env"]["GIT_CONFIG_NOSYSTEM"] == "1" and seen["env"]["GIT_CONFIG_GLOBAL"] == "/dev/null", "git env not clean: %s" % seen["env"])
# ---- 8. the ported corpus (tests/fixtures/v111-switch-corpus.jsonl) against an all-on root
SUBS = {"@R@": R["R"], "@R2@": R["R2"], "@R3@": R["R3"], "@R4@": R["R4"], "@T@": R["T"], "@S@": os.path.join(os.path.expanduser("~"), ".claude", "tierflow"),
        "@P@": PR, "@H@": os.environ["HOME"]}
def sub(v):
    if isinstance(v, str):
        for k, x in SUBS.items(): v = v.replace(k, x)
        return v
    if isinstance(v, dict): return {a: sub(b) for a, b in v.items()}
    if isinstance(v, list): return [sub(x) for x in v]
    return v
SKIP = {}
FAIL_CLOSED = {159, 161, 162, 164, 167, 169, 170, 185, 186}   # git + push text the reader cannot follow: a merge-main item (soft: a warning)
rows = [json.loads(l) for l in open(os.environ["LK_CORPUS"]) if l.strip()]
def decisions():
    d = os.path.join(os.path.expanduser("~"), ".claude", "tierflow", "events"); out = []
    if os.path.isdir(d):
        for nm in sorted(os.listdir(d)):
            if nm.endswith(".jsonl"): out += [json.loads(x) for x in open(os.path.join(d, nm)) if x.strip()]
    return [e for e in out if e.get("event") == "tf.decision"]
corp = mkroot(); ndeny = npass = nwarn = 0; bad = []
for row in rows:
    inp = sub(row["input"]); cwd = sub(row["cwd_sub"]) if row.get("cwd_sub") else R[row["cwd"]]
    if row["id"] in SKIP: continue
    if row["id"] in FAIL_CLOSED:   # 1.15 review fix: `git` plus push text inside quotes, echo, heredocs or comments is flagged while merge-main is ON
        row = dict(row, expect="warn", sw="merge-main")
    pl = {"session_id": "s-corpus", "cwd": cwd, "hook_event_name": "PreToolUse", "tool_name": row["tool"], "tool_input": inp}
    nd0 = len(decisions())
    rc, out, _ = run(pl, corp); v, why = verdict(out)
    if rc != 0: bad.append((row["id"], "rc %s" % rc)); continue
    if row["expect"] == "warn":
        dd = decisions()[nd0:]
        if v != "warn": bad.append((row["id"], "want warn got %s %s | %s" % (v, why[:160], json.dumps(inp)[:140]))); continue
        if not dd or not all(x.get("class") == "soft" and x.get("verdict") == "allow-warn" for x in dd) or row["sw"] not in {x.get("rule") for x in dd}:
            bad.append((row["id"], "tf.decision lacks rule %s: %r" % (row["sw"], dd))); continue
        nwarn += 1
    elif row["expect"] == "deny":
        if v != "deny" or ("[%s]" % row["sw"]) not in why: bad.append((row["id"], "want deny [%s] got %s %s | %s" % (row["sw"], v, why[:120], json.dumps(inp)[:140]))); continue
        ndeny += 1
    else:
        if v != "pass": bad.append((row["id"], "want pass got %s %s | %s" % (v, why[:160], json.dumps(inp)[:140]))); continue
        npass += 1
for b in bad: print("CORPUS MISMATCH", b)
check(not bad, "corpus: %d mismatches (ported deny %d, warn %d, pass %d, skipped %d of %d)" % (len(bad), ndeny, nwarn, npass, len(SKIP), len(rows)))
print("corpus ported: %d deny, %d warn, %d pass, %d skipped of %d rows" % (ndeny, nwarn, npass, len(SKIP), len(rows)))
for r in ROOTS:
    shutil.rmtree(r, ignore_errors=True)
print("lock-hook checks: %d" % N[0])
PYEOF
python3 "$LKT/lk.py" || { echo "FAIL: lock hook python checks"; exit 1; }
ok
rm -rf "$LKT"
[ -n "${LK_STANDALONE-}" ] && echo "v115-lock-hook: all ok ($n checks)"
true
