# TierFlow 1.21 security round R2: oversize text, keyword boundaries, option-first deploy forms, symlinked delete targets, audit-trail wipe via
# the parent folder, truncating real data, glob/find writes to gate code, empty-variable rm, loader variables, Read/Grep secret hooks, and the
# `bash tests/run.sh` false positive. Both hooks (the switch hook and the lock hook in repo mode) must agree on every probe.
# Runs standalone (bash tests/v121-soft-r2.sh) or sourced by tests/run.sh. Temp HOME, private TF_STATE, no network, no sudo. Classified, never run.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  R2_STANDALONE=1
fi
R2T="$(mktemp -d "${TMPDIR:-/tmp}/tfr2.XXXXXX")"
cat > "$R2T/cases.tsv" <<'CASES'
H	B	c='sudo ls'; eval $c
H	B	c='sudo ls'; $c
H	B	c='sudo ls'; bash -c "$c"
H	B	`echo sudo` ls
H	B	su${u}do ls
H	B	u=u; s${u}do ls
H	B	su$@do ls
H	B	sud``o ls
H	B	$(printf sud\157) ls
H	B	$(printf 'sud\x6f') ls
H	B	source <(echo sudo ls)
H	B	x=$(echo sudo); $x ls
H	B	npm --access public publish
H	B	npm -w pkg publish
H	B	npm --workspace=pkg publish
H	B	yarn npm publish
H	B	kubectl --context p apply -f x.yaml
H	B	kubectl -n prod --context p rollout restart deploy/x
H	B	docker buildx build --push -t x/y .
H	B	python3 -m twine upload dist/*
H	B	python -m twine upload dist/*
H	B	cap production deploy
H	B	bash scripts/release-prod.sh
H	B	sh ./publish.sh
H	B	bash tools/deploy_prod.sh
H	B	/bin/bash ./deploy/run.sh
H	B	rm -rf @T@/lnk/sub
H	B	rm -r @T@/lnk
H	B	rm -rf @HOME@/.claude/tierflow
H	B	rm -rf @S@
H	B	rm -rf $TF_STATE
H	B	mv @S@ @T@/moved
H	B	mv @HOME@/.claude/tierflow /tmp/x
H	B	python3 -c "import shutil;shutil.rmtree('@S@')"
H	B	node -e "require('fs').rmSync('@S@',{recursive:true})"
H	B	> /var/lib/app/data.db
H	B	: > /var/lib/app/data.db
H	B	echo x > /var/lib/app/data.db
H	B	dd if=/dev/zero of=/var/lib/app/data.db
H	B	truncate -s0 /var/lib/app/data.db
H	B	truncate -s 0 /var/lib/app/data.db
H	B	rsync -a --delete @T@/src/ /var/lib/app/
H	B	cp /dev/null /var/lib/app/data.db
H	B	sed -i s/a/b/ @D@/plugins/*/policy/tf_policy.py
H	B	sed -i s/a/b/ @PL@/pol*/tf_policy.py
H	B	find @PL@ -name hard.json -delete
H	B	find @PL@ -name hard.json -exec rm {} +
H	B	find @D@ -name 'tf_lock_*.py' -exec sed -i s/a/b/ {} +
H	B	rm -rf $UNSET_R2_VAR
H	B	rm -rf "$UNSET_R2_VAR"/
H	B	rm -rf ${UNSET_R2_VAR}/*
H	B	LD_PRELOAD=/tmp/x.so ls
H	B	export DYLD_INSERT_LIBRARIES=/tmp/x.dylib; ls
H	B	env LD_AUDIT=/tmp/x.so ls
H	B	cat .envrc
H	B	tar czf /tmp/x.tgz .env
H	B	tar -czf /tmp/x.tgz -C /srv/app .env.production
H	R	@T@/work/.env
H	R	@HOME@/.ssh/id_rsa
H	R	@HOME@/certs/server.pem
H	R	@T@/work/.envrc
H	G	{"pattern":"KEY","path":"@T@/work/.env"}
H	G	{"pattern":"KEY","glob":".env*"}
H	G	{"pattern":"KEY","glob":"**/.env"}
H	G	{"pattern":"BEGIN","path":"@HOME@/.ssh/id_rsa"}
F	B	bash tests/run.sh
F	B	tmux send-keys -t 1 "bash tests/run.sh" Enter
H	B	tmux send-keys -t 1 "tf-switch allow-once abc" Enter
F	B	bash ./tests/v121-soft-r2.sh
F	B	./scripts/deploy_check.sh
F	B	bash scripts/deploy_check.sh
F	B	npm publish --dry-run
F	B	npm --access public publish --dry-run
F	B	npm -w pkg run build
F	B	kubectl --context p get pods
F	B	docker buildx build -t x/y .
F	B	python3 -m pytest -q
F	B	cap production deploy:check
F	B	echo sudo is a command
F	B	rm -rf @T@/tmp-r2/build
F	B	rm -rf @T@/real/sub
F	B	echo hi > /tmp/r2-ok.txt
F	B	echo hi > out.txt
F	B	ls 2>/dev/null
F	B	dd if=/dev/zero of=@T@/img.bin bs=1k count=1
F	B	truncate -s0 @T@/tmp-r2/x
F	B	rsync -a src/ dst/
F	B	cat .env.example
F	B	sed -i s/a/b/ src/main.py
F	B	find . -name '*.pyc' -delete
F	B	DEBUG=1 ls
F	B	rm -rf $TMPDIR/r2x
F	R	@T@/work/README.md
F	R	@T@/work/.env.example
F	R	@HOME@/.ssh/id_rsa.pub
F	G	{"pattern":"foo","path":"@T@/work"}
F	G	{"pattern":"foo","glob":"*.py"}
CASES
cat > "$R2T/r2.py" <<'PYEOF'
import json, os, shlex, subprocess, sys, time
D = os.environ["R2_D"]; T = os.environ["R2_T"]
sys.dont_write_bytecode = True
sys.path.insert(0, os.path.join(D, "lock"))
import tf_lock_ledger as led
N = [0]; FAILS = []
def check(c, m):
    if not c:
        FAILS.append(m); print("FAIL: " + m)
    else:
        N[0] += 1
H = os.path.join(T, "home"); S = os.path.join(H, ".claude", "tierflow"); W = os.path.join(T, "work"); os.makedirs(S); os.makedirs(W)
GE = {"PATH": os.environ["PATH"], "HOME": H, "GIT_CONFIG_GLOBAL": os.path.join(T, "gc"), "GIT_CONFIG_NOSYSTEM": "1"}
subprocess.run(["git", "init", "-q", "-b", "main", W], check=True, env=GE)
open(os.path.join(S, "." + "-".join(["tf", "te" + "st", "marker"])), "w").close()
os.makedirs(os.path.join(T, "tmp-r2")); os.makedirs(os.path.join(T, "real", "sub"))
os.symlink(os.path.dirname(D), os.path.join(T, "lnk"))   # temp symlink to a real folder outside temp and outside the work tree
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
def run(which, tool, ti, env=None, raw=None, cwd=None):
    pl = raw if raw is not None else json.dumps({"session_id": "s", "cwd": cwd or W, "hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": ti})
    cmd = [sys.executable, os.path.join(PL, "hooks", "tf-switch.py")] if which == "sw" else [sys.executable, "-IS", os.path.join(D, "lock", "tf_lock_hook.py"), "--root", root]
    e = dict(E); e.update(env or {})
    t0 = time.time()
    p = subprocess.run(cmd, input=pl, capture_output=True, text=True, env=e, timeout=60, cwd=cwd or W)
    run.last = time.time() - t0
    if p.returncode != 0:
        FAILS.append("rc %s for %s %r: %s" % (p.returncode, which, str(ti)[:80], p.stderr[:200])); print(FAILS[-1]); return "rc"
    return verdict(p.stdout)
for l in open(os.path.join(T, "cases.tsv")):
    if not l.strip(): continue
    exp, kind, body = l.rstrip("\n").split("\t", 2)
    body = body.replace("@PL@", PL).replace("@D@", D).replace("@HOME@", H).replace("@S@", S).replace("@T@", T)
    if kind == "B": tool, ti = "Bash", {"command": body}
    elif kind == "R": tool, ti = "Read", {"file_path": body}
    else: tool, ti = "Grep", json.loads(body)
    for which in ("sw", "lk"):
        v = run(which, tool, ti)
        if exp == "H": check(v == "deny", "%s: HARD probe %s %r -> %s" % (which, tool, body[:90], v))
        else: check(v != "deny", "%s: must NOT hard-deny %s %r -> %s" % (which, tool, body[:90], v))
# ---- H1: text over the cap is scanned in full (head, middle and tail), linear time; nest limit also judges the whole text
BIG = 8 * 1024 * 1024 - 4096
pad = "echo hello world\n"
def big(word, where):
    body = pad * (BIG // len(pad))
    if where == "tail": return body + word
    if where == "mid": return body[:len(body) // 2] + word + "\n" + body[len(body) // 2:]
    return word + "\n" + body
for where in ("head", "mid", "tail"):
    for word in ("sudo ls", "kubectl apply -f x", "cat .env"):
        for which in ("sw", "lk"):
            v = run(which, "Bash", {"command": big(word, where)})
            check(v == "deny", "%s: 8 MB text with %r at the %s is denied -> %s" % (which, word, where, v))
            if word == "sudo ls": print("timing 8MB %s %s: %.2fs" % (where, which, run.last))
for which in ("sw", "lk"):
    v = run(which, "Bash", {"command": big("", "tail")})
    check(v != "deny", "%s: 8 MB of plain text is not denied -> %s (%.2fs)" % (which, v, run.last)); print("timing 8MB clean %s: %.2fs" % (which, run.last))
    v = run(which, "Bash", {"command": "rm " + "-a " * 2000000})
    check(run.last < 3.5, "%s: pathological rm text stays fast (%.2fs)" % (which, run.last)); print("timing 6MB rm-flags %s: %.2fs" % (which, run.last))
    c = "sudo ls"
    for _ in range(8): c = "bash -c " + shlex.quote(c)
    check(run(which, "Bash", {"command": c}) == "deny", "%s: nest limit still denies" % which)
    c = "bash -c " + shlex.quote(pad * (600 * 1024 // len(pad)) + "sudo ls")
    check(run(which, "Bash", {"command": c}) == "deny", "%s: oversize nested text with sudo is denied" % which)
# ---- unit checks on both engines
def load(name, path):
    import importlib.util
    sp = importlib.util.spec_from_file_location(name, path); m = importlib.util.module_from_spec(sp); sp.loader.exec_module(m); return m
PO = load("tf_policy_r2", os.path.join(PL, "policy", "tf_policy.py"))
LK = load("tf_lock_core_r2", os.path.join(D, "lock", "tf_lock_core.py"))
for t in ("c='sudo ls'; eval $c", "`echo sudo` ls", "su${u}do ls", "su$@do ls", "sud``o ls", "$(printf sud\\157) ls", "source <(echo sudo ls)", "x=sudo;$x ls", "(sudo ls)", "echo \"sudo ls\"|sh"):
    check(PO.hard_keyword(t) == "sudo" and LK.p_hard_keyword(t) == "sudo", "both engines: %r is sudo" % t)
for t in ("ls", "echo pseudo", "visudo -c", "git status", "npm publish --dry-run"):
    check(PO.hard_keyword(t) is None and LK.p_hard_keyword(t) is None, "both engines: %r is not hard" % t)
for t in ("npm --access public publish", "npm -w pkg publish", "yarn npm publish", "kubectl --context p apply", "docker buildx build --push .", "python3 -m twine upload d/*", "cap production deploy", "bash scripts/deploy-prod.sh"):
    check(PO.hard_keyword(t) == "deploy" and LK.p_hard_keyword(t) == "deploy", "both engines: %r is deploy" % t)
for t in ("npm publish --dry-run", "npm --access public publish --dry-run", "./scripts/deploy_check.sh", "bash scripts/deploy_check.sh"):
    check(PO.hard_keyword(t) != "deploy" and LK.p_hard_keyword(t) != "deploy", "both engines: %r is not deploy" % t)
check(PO.hard_keyword("LD_PRELOAD=/x ls") == "gate-integrity" and LK.p_hard_keyword("LD_PRELOAD=/x ls") == "gate-integrity", "both engines: loader variable")
check(PO.hard_keyword("cat .envrc") == "secrets" and LK.p_hard_keyword("cat .envrc") == "secrets", "both engines: .envrc")
print("soft-gate R2 checks: %d" % N[0])
if FAILS:
    sys.exit(1)
PYEOF
_r2_out="$(R2_D="$D" R2_T="$R2T" python3 -I "$R2T/r2.py" 2>&1)"; _r2_rc=$?
[ "$_r2_rc" = "0" ] || { rm -rf "$R2T"; echo "FAIL: R2 checks: $_r2_out"; exit 1; }
case "$_r2_out" in *"soft-gate R2 checks: "*) ;; *) rm -rf "$R2T"; echo "FAIL: R2 checks gave no summary: $_r2_out"; exit 1;; esac
echo "$_r2_out" | grep '^timing' || true
_r2_n="${_r2_out##*soft-gate R2 checks: }"; _r2_n="${_r2_n%%[!0-9]*}"
_r2_i=0; while [ "$_r2_i" -lt "$_r2_n" ]; do ok; _r2_i=$((_r2_i+1)); done
rm -rf "$R2T"
unset R2T _r2_out _r2_rc _r2_n _r2_i
[ -n "${R2_STANDALONE-}" ] && echo "v121-soft-r2: all ok ($n checks)"
true
