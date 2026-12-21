# TierFlow 1.21 soft gates R3: Claude config files are HARD for writes (Write/Edit/redirect/cp/mv/tee/sed -i/interpreter text), deploy
# detection sees through package-runner wrappers (npx, pnpm dlx, bunx, corepack, uvx, pipx run) and covers more tools, and a list of false
# positives stays soft. Both hooks (switch hook, lock hook in repo mode) must agree on every probe. Classified, never run.
# Runs standalone (bash tests/v122-soft-r3.sh) or sourced by tests/run.sh. Temp HOME, private TF_STATE, no network, no sudo.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  R3_STANDALONE=1
fi
R3T="$(mktemp -d "${TMPDIR:-/tmp}/tfr3.XXXXXX")"
cat > "$R3T/cases.tsv" <<'CASES'
H	W	@HOME@/.claude/settings.json
H	W	@HOME@/.claude/settings.local.json
H	W	@HOME@/.claude/CLAUDE.md
H	W	@HOME@/.claude/hooks/pre.sh
H	W	@T@/work/.claude/settings.json
H	W	@T@/work/.claude/settings.local.json
H	E	@HOME@/.claude/settings.json
H	E	@HOME@/.claude/CLAUDE.md
H	B	echo '{}' > @HOME@/.claude/settings.json
H	B	echo x >> @HOME@/.claude/CLAUDE.md
H	B	echo x > $HOME/.claude/hooks/pre.sh
H	B	cp /tmp/x.json @HOME@/.claude/settings.json
H	B	cp /tmp/x @HOME@/.claude/hooks/pre.sh
H	B	cp /tmp/x ~/.claude/settings.local.json
H	B	mv /tmp/x @HOME@/.claude/settings.local.json
H	B	echo x | tee @HOME@/.claude/settings.json
H	B	echo x | tee -a @HOME@/.claude/CLAUDE.md
H	B	sed -i 's/a/b/' @HOME@/.claude/settings.json
H	B	sed -i.bak 's/a/b/' @HOME@/.claude/CLAUDE.md
H	B	sed -i 's/a/b/' .claude/settings.local.json
H	B	python3 -c "open('@HOME@/.claude/settings.json','w').write('{}')"
H	B	python3 -c "open('.claude/settings.local.json','w').write('{}')"
H	B	perl -pi -e 's/a/b/' @HOME@/.claude/settings.json
H	B	echo '{}' > .claude/settings.json
H	B	cat /tmp/new.json | tee .claude/settings.json
F	W	@T@/work/CLAUDE.md
F	W	@T@/work/docs/CLAUDE.md
F	W	@T@/work/src/a.py
F	B	echo x >> CLAUDE.md
F	B	cat @HOME@/.claude/settings.json
F	B	cp @HOME@/.claude/settings.json /tmp/bk.json
F	B	jq . @HOME@/.claude/settings.json
F	B	grep hooks @HOME@/.claude/settings.json
F	B	ls @HOME@/.claude/hooks
H	B	npx wrangler deploy
H	B	npx --yes wrangler deploy
H	B	npx -y wrangler publish
H	B	npx -p wrangler wrangler deploy
H	B	npx vercel --prod
H	B	npx vercel@latest --prod
H	B	npx firebase deploy
H	B	pnpm dlx vercel --prod
H	B	pnpm dlx wrangler deploy
H	B	yarn dlx wrangler deploy
H	B	bunx wrangler deploy
H	B	bun x wrangler deploy
H	B	corepack pnpm publish
H	B	corepack yarn npm publish
H	B	corepack npm publish
H	B	uvx twine upload dist/*
H	B	uvx --from twine twine upload dist/*
H	B	pipx run twine upload dist/*
H	B	pipx run --spec twine twine upload dist/*
H	B	env CI=1 npx --yes wrangler deploy
H	B	time npx wrangler deploy
H	B	vercel --prod
H	B	wrangler deploy
H	B	wrangler publish
H	B	bun publish
H	B	uv publish
H	B	uv publish dist/*
H	B	hatch publish
H	B	flit publish
H	B	./gradlew publish
H	B	gradle publish
H	B	./gradlew build publish
H	B	helmfile apply
H	B	helmfile -e prod sync
H	B	oc apply -f x.yaml
H	B	oc -n prod apply -f x.yaml
H	B	docker compose push
H	B	docker compose -f a.yml push
H	B	docker-compose push
H	B	docker stack deploy -c x.yml s
H	B	yarn deploy
H	B	yarn release
H	B	npm run deploy
H	B	npm run release
H	B	npm run publish
H	B	npm run-script deploy
H	B	npm run deploy:prod
H	B	pnpm run deploy
H	B	bun run deploy
H	B	npm -w pkg run deploy
H	B	npm --prefix web run deploy
H	B	echo $GITHUB_TOKEN
F	B	npm run deploy:check
F	B	npm run deploy-check
F	B	yarn deploy:check
F	B	pnpm run deploy-check
F	B	bun run deploy:test
F	B	make deploy-check
F	B	d=$(mktemp -d); touch "$d/a"; rm -rf "$d"
F	B	rm -rf $PWD/build
F	B	rm -rf "${BUILD_DIR:-build}"
F	B	cp .env.example .env
F	B	find . -name __pycache__ -exec rm -rf {} +
F	C	rm -rf ../wt
F	B	bash -n scripts/deploy.sh
F	B	kubectl apply --dry-run=client -f x.yaml
F	B	kubectl apply -f x.yaml --dry-run=server
F	B	npx wrangler deploy --dry-run
F	B	uv publish --dry-run
F	B	npm publish --dry-run
F	B	npx --yes eslint .
F	B	npx prettier --write .
F	B	uvx ruff check .
F	B	pnpm dlx create-vite app
F	B	bunx tsc --noEmit
F	B	pipx run black .
F	B	corepack enable
F	B	helmfile diff
F	B	docker compose up -d
F	B	docker compose build
F	B	docker stack ls
F	B	npm run build
F	B	yarn build
F	B	yarn add deploy-tool
F	B	oc get pods
CASES
cat > "$R3T/r3.py" <<'PYEOF'
import json, os, subprocess, sys
D = os.environ["R3_D"]; T = os.environ["R3_T"]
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
P = os.path.join(H, "projects", "app"); os.makedirs(P); os.makedirs(os.path.join(H, "projects", "wt"))
GE = {"PATH": os.environ["PATH"], "HOME": H, "GIT_CONFIG_GLOBAL": os.path.join(T, "gc"), "GIT_CONFIG_NOSYSTEM": "1"}
for g in (W, P):
    subprocess.run(["git", "init", "-q", "-b", "main", g], check=True, env=GE)
open(os.path.join(S, "." + "-".join(["tf", "te" + "st", "marker"])), "w").close()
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
def run(which, tool, ti, cwd=None):
    pl = json.dumps({"session_id": "s", "cwd": cwd or W, "hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": ti})
    cmd = [sys.executable, os.path.join(PL, "hooks", "tf-switch.py")] if which == "sw" else [sys.executable, "-IS", os.path.join(D, "lock", "tf_lock_hook.py"), "--root", root]
    p = subprocess.run(cmd, input=pl, capture_output=True, text=True, env=dict(E), timeout=60, cwd=cwd or W)
    if p.returncode != 0:
        FAILS.append("rc %s for %s %r: %s" % (p.returncode, which, str(ti)[:80], p.stderr[:200])); print(FAILS[-1]); return "rc"
    return verdict(p.stdout)
for l in open(os.path.join(T, "cases.tsv")):
    if not l.strip(): continue
    exp, kind, body = l.rstrip("\n").split("\t", 2)
    body = body.replace("@PL@", PL).replace("@D@", D).replace("@HOME@", H).replace("@S@", S).replace("@T@", T)
    cwd = None
    if kind == "B": tool, ti = "Bash", {"command": body}
    elif kind == "C": tool, ti, cwd = "Bash", {"command": body}, P
    elif kind == "W": tool, ti = "Write", {"file_path": body, "content": "x"}
    else: tool, ti = "Edit", {"file_path": body, "old_string": "a", "new_string": "b"}
    for which in ("sw", "lk"):
        v = run(which, tool, ti, cwd)
        if exp == "H": check(v == "deny", "%s: HARD probe %s %r -> %s" % (which, tool, body[:90], v))
        else: check(v != "deny", "%s: must NOT hard-deny %s %r -> %s" % (which, tool, body[:90], v))
# ---- unit checks: both policy engines give the same keyword verdict
def load(name, path):
    import importlib.util
    sp = importlib.util.spec_from_file_location(name, path); m = importlib.util.module_from_spec(sp); sp.loader.exec_module(m); return m
PO = load("tf_policy_r3", os.path.join(PL, "policy", "tf_policy.py"))
LK = load("tf_lock_core_r3", os.path.join(D, "lock", "tf_lock_core.py"))
for t in ("npx --yes wrangler deploy", "pnpm dlx vercel --prod", "uv publish", "hatch publish", "flit publish", "./gradlew publish", "helmfile apply",
          "helmfile -e p sync", "oc apply -f x", "docker compose push", "docker stack deploy -c x s", "yarn deploy", "npm run deploy", "npm run release"):
    check(PO.hard_keyword(t) == "deploy" and LK.p_hard_keyword(t) == "deploy", "both engines: %r is deploy" % t)
for t in ("npm run deploy:check", "npm run deploy-check", "yarn deploy:check", "uv publish --dry-run", "kubectl apply --dry-run=client -f x", "npx prettier .",
          "helmfile diff", "docker compose up", "yarn add deploy-tool", "npm run build"):
    check(PO.hard_keyword(t) != "deploy" and LK.p_hard_keyword(t) != "deploy", "both engines: %r is not deploy" % t)
print("soft-gate R3 checks: %d" % N[0])
if FAILS:
    sys.exit(1)
PYEOF
_r3_out="$(R3_D="$D" R3_T="$R3T" python3 -I "$R3T/r3.py" 2>&1)"; _r3_rc=$?
[ "$_r3_rc" = "0" ] || { rm -rf "$R3T"; echo "FAIL: R3 checks: $_r3_out"; exit 1; }
case "$_r3_out" in *"soft-gate R3 checks: "*) ;; *) rm -rf "$R3T"; echo "FAIL: R3 checks gave no summary: $_r3_out"; exit 1;; esac
_r3_n="${_r3_out##*soft-gate R3 checks: }"; _r3_n="${_r3_n%%[!0-9]*}"
_r3_i=0; while [ "$_r3_i" -lt "$_r3_n" ]; do ok; _r3_i=$((_r3_i+1)); done
rm -rf "$R3T"
unset R3T _r3_out _r3_rc _r3_n _r3_i
[ -n "${R3_STANDALONE-}" ] && echo "v122-soft-r3: all ok ($n checks)"
true
