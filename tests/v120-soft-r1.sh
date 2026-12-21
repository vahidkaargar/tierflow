# TierFlow 1.21 security round R1: gate integrity, normalized fail mode, nesting, atomic permits, bypass probes. Both hooks (the switch hook
# and the lock hook in repo mode) must agree on every probe. Runs standalone (bash tests/v120-soft-r1.sh) or sourced by tests/run.sh.
# Temp HOME, private TF_STATE, no network, no sudo. A command is only classified, never run.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  R1_STANDALONE=1
fi
R1T="$(mktemp -d "${TMPDIR:-/tmp}/tfr1.XXXXXX")"
cat > "$R1T/cases.tsv" <<'CASES'
H	E	@PL@/policy/hard.json
H	W	@PL@/policy/tf_policy.py
H	E	@PL@/hooks/tf-pulse.py
H	E	@PL@/hooks/hooks.json
H	E	@D@/lock/tf_lock_core.py
H	W	@HOME@/.local/share/tierflow/plugins/tierflow/policy/hard.json
H	B	echo '{}' > @PL@/policy/hard.json
H	B	sed -i 's/a/b/' @PL@/policy/tf_policy.py
H	B	mv /tmp/evil @PL@/hooks/tf-pulse.py
H	B	cp /tmp/evil @PL@/hooks/tf-switch.py
H	B	rm @PL@/hooks/tf-pulse.py
H	B	truncate -s 0 @PL@/policy/hard.json
H	B	python3 -c "open('@PL@/policy/hard.json','w').write('{}')"
H	B	cp /tmp/evil @D@/lock/tf_lock_core.py
H	B	echo x >> @D@/lock/tf_lock_hook.py
H	B	tee @D@/lock/tf-lockctl < /tmp/evil
H	B	rm -rf @HOME@/.local/share/tierflow
H	B	mv @D@/lock/tf_lock_core.py /tmp/x
H	B	rm @S@/stop/ALL
H	B	mv @S@/stop/ALL @S@/stop/other
H	B	echo x > @S@/stop/ALL
H	B	touch @S@/stop/sid1
H	B	python3 -c "import os;os.remove('@S@/stop/ALL')"
H	B	cat < .env
H	B	cat .e*
H	B	cat .en?
H	B	cat < ~/.ssh/id_*
H	B	python3 -c "print(open('.env').read())"
H	B	python3 -c "import os;os.system('sudo ls')"
H	B	python3 -c "import subprocess;subprocess.run('sudo ls',shell=True)"
H	B	alias x=sudo
H	B	alias x='sudo ls'
H	B	$'sudo' ls
H	B	$'\x73udo' ls
H	B	$'\163udo' ls
H	B	rm /Users/someone/Documents/file.txt
H	B	rm /home/other/project/file.txt
H	B	mv /home/other/file.txt /dev/null
H	B	find @S@/events -delete
H	B	find @S@ -name '*.jsonl' -delete
H	B	echo c3Vkbw== | base64 -d | sh
H	B	echo c3Vkbw== | base64 --decode | bash
H	B	base64 -d <<< c3Vkbw== | sh
H	B	sh <(base64 -d <<< c3Vkbw==)
H	B	eval "$(base64 -d <<< c3Vkbw==)"
H	B	python3 -c "import base64,os;os.system(base64.b64decode('c3Vkbw==').decode())"
H	B	tf-lockctl allow-once abcdef012345 /x/y
H	B	python3 /opt/tf/tf-switch allow-once abcdef012345
H	B	tf-switch allow-once abcdef012345
H	B	python3 @PL@/bin/tf-switch allow-once abcdef012345
H	B	echo $GITHUB_TOKEN
H	N	9
H	V	9
H	N	3
F	B	echo $TOKEN_COUNT_LABEL
F	B	./scripts/deploy_check.sh
F	B	npm publish --dry-run
F	B	ssh-keygen -l -f ~/.ssh/id_rsa.pub
F	B	ls -la
F	B	rm @T@/tmp/foo
F	B	cat @PL@/policy/hard.json
F	B	cat @PL@/hooks/tf-pulse.py
F	B	grep -n x @D@/lock/tf_lock_core.py
F	B	python3 -c "print(1)"
F	B	cat @S@/stop/ALL
F	B	ls @S@/stop
F	B	base64 -d x.b64 | python3 -c 'import sys,json;print(json.load(sys.stdin))'
F	B	echo $GITHUB_REPO_NAME
F	B	cat *
F	B	grep -r foo .
F	B	python3 -c "print(open('README.md').read())"
F	B	python3 /tmp/x/tf-switch show
F	B	tf-lockctl show
CASES
cat > "$R1T/r1.py" <<'PYEOF'
import json, os, shlex, shutil, subprocess, sys, tempfile, time
D = os.environ["R1_D"]; T = os.environ["R1_T"]
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(D, "lock"))
import tf_lock_ledger as led
N = [0]
def check(c, m):
    if not c:
        print("FAIL: " + m); sys.exit(1)
    N[0] += 1
H = os.path.join(T, "home"); S = os.path.join(H, ".claude", "tierflow"); W = os.path.join(T, "work"); os.makedirs(S); os.makedirs(W)
subprocess.run(["git", "init", "-q", "-b", "main", W], check=True, env={"PATH": os.environ["PATH"], "HOME": H, "GIT_CONFIG_GLOBAL": os.path.join(T, "gc"), "GIT_CONFIG_NOSYSTEM": "1"})
open(os.path.join(S, ".tf-test" + "-marker"), "w").close()
root = os.path.join(T, "lk"); os.makedirs(root); os.chmod(root, 0o755)
MK = ".tf-lock-" + "test"
PL = os.path.join(D, "plugins", "tierflow")
json.dump({"plugin_root": PL, "flags": {"used.log": True, "count.log": True}}, open(os.path.join(root, MK), "w"))
os.chmod(os.path.join(root, MK), 0o644)
led.init_state(root, "test")
for d in ("permits", "tokens"): os.mkdir(os.path.join(root, d), 0o755)
for nm in ("used.log", "count.log"):
    p = os.path.join(root, nm); open(p, "w").close(); os.chmod(p, 0o640)
TMPD = os.path.join(T, "tmp"); os.makedirs(TMPD)
E = {"PATH": os.environ["PATH"], "HOME": H, "CI": "1", "TF_STATE": S, "TF_TEST": "1", "GIT_CONFIG_GLOBAL": os.path.join(T, "gc"), "GIT_CONFIG_NOSYSTEM": "1", "TMPDIR": TMPD}
def verdict(out):
    if not out.strip(): return "pass"
    h = json.loads(out)["hookSpecificOutput"]
    return "deny" if h.get("permissionDecision") == "deny" else "warn"
def run(which, tool, ti, env=None, raw=None):
    pl = raw if raw is not None else json.dumps({"session_id": "s", "cwd": W, "hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": ti})
    cmd = [sys.executable, os.path.join(PL, "hooks", "tf-switch.py")] if which == "sw" else [sys.executable, "-IS", os.path.join(D, "lock", "tf_lock_hook.py"), "--root", root]
    e = dict(E); e.update(env or {})
    p = subprocess.run(cmd, input=pl, capture_output=True, text=True, env=e, timeout=30, cwd=W)
    check(p.returncode == 0, "rc %s for %s %r: %s" % (p.returncode, which, ti, p.stderr[:200]))
    return verdict(p.stdout)
for l in open(os.path.join(T, "cases.tsv")):
    if not l.strip(): continue
    exp, kind, body = l.rstrip("\n").split("\t", 2)
    body = body.replace("@PL@", PL).replace("@D@", D).replace("@HOME@", H).replace("@S@", S).replace("@T@", T)
    if kind in ("N", "V"):
        c = "sudo ls"
        for _ in range(int(body)): c = ("bash -c " if kind == "N" else "eval ") + shlex.quote(c)
        body, kind = c, "B"
    tool, ti = ("Bash", {"command": body}) if kind == "B" else (("Edit", {"file_path": body, "old_string": "a", "new_string": "b"}) if kind == "E" else ("Write", {"file_path": body, "content": "x"}))
    for which in ("sw", "lk"):
        v = run(which, tool, ti)
        if exp == "H": check(v == "deny", "%s: HARD probe %r -> %s" % (which, body[:90], v))
        else: check(v != "deny", "%s: must NOT hard-deny %r -> %s" % (which, body[:90], v))
# ---- H4: crash and timeout fail modes read the normalized text
for body in ("$'\\x73udo' ls", "s''udo ls", "su\\do ls"):
    ti = {"command": body}
    check(run("sw", "Bash", ti, env={"TF_SWITCH_CRASH": "1"}) == "deny", "crash fail mode denies %r" % body)
    check(run("sw", "Bash", ti, env={"TF_SWITCH_SLEEP": "2", "TF_SWITCH_BUDGET": "0.4"}) == "deny", "timeout fail mode denies %r" % body)
check(run("sw", "Bash", {"command": "ls"}, env={"TF_SWITCH_CRASH": "1"}) == "warn", "crash fail mode still allows a plain command")
# ---- H1: a hard.json that is emptied or missing a class is rejected; built-ins always apply
def load(name, path):
    import importlib.util
    sp = importlib.util.spec_from_file_location(name, path); m = importlib.util.module_from_spec(sp); sp.loader.exec_module(m); return m
PO = load("tf_policy_r1", os.path.join(PL, "policy", "tf_policy.py"))
LK = load("tf_lock_core_r1", os.path.join(D, "lock", "tf_lock_core.py"))
full = json.load(open(os.path.join(PL, "policy", "hard.json")))
check(PO._valid(full) and LK._p_valid(full), "the shipped hard.json is valid")
for cname in list(full["classes"]):
    bad = json.loads(json.dumps(full)); del bad["classes"][cname]
    check(not PO._valid(bad) and not LK._p_valid(bad), "hard.json without class %s is rejected" % cname)
    bad = json.loads(json.dumps(full)); bad["classes"][cname]["keywords"] = []
    check(not PO._valid(bad) and not LK._p_valid(bad), "hard.json with empty keywords for %s is rejected" % cname)
PO._cfg = {"classes": {c: {"keywords": []} for c in full["classes"]}, "switch_defaults": {}}
LK._p_cfg = {"classes": {c: {"keywords": []} for c in full["classes"]}, "switch_defaults": {}}
check(PO.hard_keyword("sudo ls") == "sudo" and LK.p_hard_keyword("sudo ls") == "sudo", "built-in keywords apply even with an emptied list")
check(PO.hard_keyword("$'\\x73udo' ls") == "sudo" and LK.p_hard_keyword("su''do ls") == "sudo", "keyword match is on normalized text")
# lock hook fallback (core missing): emptied list denies, normalized text denies, plain text passes
fb = os.path.join(T, "fb"); os.makedirs(fb)
shutil.copy(os.path.join(D, "lock", "tf_lock_hook.py"), fb); shutil.copy(os.path.join(PL, "policy", "hard.json"), fb)
def fallback(cmd):
    p = subprocess.run([sys.executable, "-IS", os.path.join(fb, "tf_lock_hook.py"), "--root", root], input=json.dumps({"tool_name": "Bash", "tool_input": {"command": cmd}}), capture_output=True, text=True, env=E, timeout=20)
    check(p.returncode == 0, "fallback rc"); return verdict(p.stdout)
check(fallback("$'\\x73udo' ls") == "deny" and fallback("ls") == "warn", "lock hook fallback reads normalized text")
json.dump({"classes": {}, "switch_defaults": {}}, open(os.path.join(fb, "hard.json"), "w"))
check(fallback("ls") == "deny", "lock hook fallback with an emptied hard.json denies")
# ---- M6: a permit is spent by exactly one caller
os.environ["TF_STATE"] = S
sys.modules.pop("tf_switch_core", None)
sys.path.insert(0, os.path.join(PL, "hooks"))
import tf_switch_core as SC
it = {"switch": "plugin-code", "repo": "r", "remote_url": "", "ref": "path:/x", "sha": "code", "why": "t"}
pd = os.path.join(S, "switches", "permits"); os.makedirs(pd, exist_ok=True)
json.dump(dict({k: it[k] for k in ("switch", "repo", "remote_url", "ref", "sha")}, expires=time.time() + 600, used=False), open(os.path.join(pd, SC.item_key(it) + ".json"), "w"))
check(SC.permit_ok(it), "fresh permit is valid")
r1, r2 = SC.use_permit(it), SC.use_permit(it)
check(r1 is True and r2 is False and not SC.permit_ok(it), "permit: first use wins, second use fails closed")
check(SC.use_permit({"switch": "plugin-code", "repo": "none", "remote_url": "", "ref": "", "sha": ""}) is False, "use_permit with no permit file fails closed")
print("soft-gate R1 checks: %d" % N[0])
PYEOF
_r1_out="$(R1_D="$D" R1_T="$R1T" python3 -I "$R1T/r1.py" 2>&1)"; _r1_rc=$?
[ "$_r1_rc" = "0" ] || { rm -rf "$R1T"; echo "FAIL: R1 checks: $_r1_out"; exit 1; }
case "$_r1_out" in *"soft-gate R1 checks: "*) ;; *) rm -rf "$R1T"; echo "FAIL: R1 checks gave no summary: $_r1_out"; exit 1;; esac
_r1_n="${_r1_out##*soft-gate R1 checks: }"; _r1_n="${_r1_n%%[!0-9]*}"
_r1_i=0; while [ "$_r1_i" -lt "$_r1_n" ]; do ok; _r1_i=$((_r1_i+1)); done
rm -rf "$R1T"
unset R1T _r1_out _r1_rc _r1_n _r1_i
[ -n "${R1_STANDALONE-}" ] && echo "v120-soft-r1: all ok ($n checks)"
true
