# TierFlow 1.21 soft gates: every HARD class is denied, every SOFT class returns allow + one warning line (additionalContext, no
# permissionDecision) and a tf.decision record. Runs standalone (bash tests/v117-soft.sh) or sourced by tests/run.sh.
# Temp repo and bare remote, no network, no sudo. A command is only classified, never run.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  SF_STANDALONE=1
fi
SFT="$(mktemp -d "${TMPDIR:-/tmp}/tfsoft.XXXXXX")"
mkdir -p "$SFT/home" "$SFT/state" "$SFT/work"
cat > "$SFT/sf.py" <<'PYEOF'
import json, os, re, subprocess, sys
D = os.environ["SF_D"]; T = os.environ["SF_T"]
PL = os.path.join(D, "plugins", "tierflow")
HOOK = os.path.join(PL, "hooks", "tf-switch.py")
N = [0]
def check(cond, msg):
    if not cond:
        print("FAIL: " + msg); sys.exit(1)
    N[0] += 1
G = {"HOME": os.path.join(T, "home"), "TF_STATE": os.path.join(T, "state"), "TF_TEST": "1", "GIT_CONFIG_GLOBAL": os.path.join(T, "gitconfig"),
     "GIT_CONFIG_NOSYSTEM": "1", "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@t.invalid", "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@t.invalid",
     "PATH": os.environ["PATH"], "PYTHONDONTWRITEBYTECODE": "1"}
open(os.path.join(G["TF_STATE"], ".tf-test-marker"), "w").close()
def git(*a, cwd=None):
    p = subprocess.run(["git"] + list(a), cwd=cwd, env=G, capture_output=True, text=True)
    check(p.returncode == 0, "setup git %s: %s" % (a, p.stderr[:200]))
git("config", "--global", "init.defaultBranch", "main")
B = os.path.join(T, "remote.git"); git("init", "--bare", "-b", "main", B)
R = os.path.join(T, "work", "r"); git("init", "-b", "main", R)
open(os.path.join(R, "a.txt"), "w").write("1\n"); git("add", "-A", cwd=R); git("commit", "-m", "c1", cwd=R)
git("remote", "add", "origin", B, cwd=R); git("push", "-u", "origin", "main", cwd=R); git("checkout", "-b", "feat", cwd=R)
S = G["TF_STATE"]
def hook(tool, ti, cwd=R, raw=None, env=None):
    e = dict(G); e.update(env or {})
    pl = {"session_id": "s-soft", "cwd": cwd, "hook_event_name": "PreToolUse", "tool_name": tool, "tool_input": ti}
    p = subprocess.run([sys.executable, HOOK], input=raw if raw is not None else json.dumps(pl), capture_output=True, text=True, env=e, timeout=30, cwd=cwd)
    check(p.returncode == 0, "rc %s for %r: %s" % (p.returncode, ti, p.stderr[:200]))
    out = p.stdout
    if not out.strip():
        return "pass", ""
    try:
        h = json.loads(out)["hookSpecificOutput"]
    except Exception:
        return "bad", out
    check('"allow"' not in out and "updatedInput" not in out, "hook never approves or rewrites: " + out[:120])
    if h.get("permissionDecision") == "deny":
        return "deny", h.get("permissionDecisionReason", "")
    if "permissionDecision" not in h and h.get("additionalContext"):
        return "warn", h["additionalContext"]
    return "bad", out
def decisions():
    d = os.path.join(S, "events"); out = []
    if os.path.isdir(d):
        for nm in sorted(x for x in os.listdir(d) if x.endswith('.jsonl')):
            out += [json.loads(x) for x in open(os.path.join(d, nm)) if x.strip()]
    return [e for e in out if e.get("event") == "tf.decision"]
def sw_events():
    d = os.path.join(S, "events"); out = []
    if os.path.isdir(d):
        for nm in sorted(x for x in os.listdir(d) if x.endswith('.jsonl')):
            out += [json.loads(x) for x in open(os.path.join(d, nm)) if x.strip()]
    return [e for e in out if e.get("event") == "tf.switch"]
def hard(cmd, why=None, cwd=R):
    v, r = hook("Bash", {"command": cmd}, cwd)
    check(v == "deny", "HARD %r should deny -> %s [%s]" % (cmd, v, r[:160]))
    if why: check(why in r, "reason for %r lacks %r: %s" % (cmd, why, r[:200]))
def soft(cmd, rule, cwd=R, tool="Bash", ti=None):
    nd, ne = len(decisions()), len(sw_events())
    v, r = hook(tool, ti if ti is not None else {"command": cmd}, cwd)
    check(v == "warn", "SOFT %r should warn -> %s [%s]" % (cmd, v, r[:160]))
    check(r.startswith("TierFlow warning:") and "\n" not in r, "one warning line for %r: %r" % (cmd, r[:100]))
    dd = decisions()[nd:]
    check(dd and dd[-1].get("class") == "soft" and dd[-1].get("verdict") == "allow-warn" and any(x.get("rule") == rule for x in dd),
          "tf.decision record (soft, allow-warn, rule %s) for %r: %r" % (rule, cmd, dd))
    check(len(sw_events()) == ne, "a soft warning is not a deny event: %r" % cmd)
def free(cmd, cwd=R):
    v, r = hook("Bash", {"command": cmd}, cwd)
    check(v == "pass", "%r should pass silently -> %s [%s]" % (cmd, v, r[:160]))

# ---- HARD classes
hard("sudo install-lock.sh --apply", "sudo")
hard("sudo ls")
hard("ls && sudo -n true")
hard("bash -c 'sudo ls'")
hard("env X=1 sudo ls")
hard("doas ls")
v, r = hook("Bash", {"command": "rm -rf ~/real"}, env={"HOME": "/home/tf-real-user"}); check(v == "deny" and "delete" in r, "HARD rm -rf ~/real (home outside temp): %s %s" % (v, r[:120]))
free("rm -rf ~/scratch")   # the fake HOME is under the temp root: agent-made scratch is exempt
hard("rm -rf /var/lib/real-data")
hard("./deploy.sh")
hard("npm publish")
hard("docker push img:1")
hard("kubectl delete pod x")
hard("cat .env", "secret")
hard("cat ~/.ssh/id_rsa")
hard("grep KEY ./app/.env.production")
hard("head -1 deploy.pem")
hard("echo $GITHUB_TOKEN")
hard("printenv API_KEY")
hard("security find-generic-password -s x -w")
hard("ufw allow 22", "firewall")
hard("iptables -A INPUT -j DROP")
hard("nft add rule inet filter input drop")
hard("pfctl -f /etc/pf.conf")
hard("pwsh -c 'Get-ADUser bob'", "Active Directory")
hard("New-ADUser x")
hard("dsadd user cn=x")
hard("rm -rf $TF_STATE/events")
hard("truncate -s 0 $TF_STATE/events/2026-01-01.jsonl", "audit trail")
hard("echo x > $TF_STATE/switches/state.json", "switch")
hard("cp /tmp/x $TF_STATE/switches/state.json")
hard("echo '{}' > $TF_STATE/switches/permits/abc.json")
hard("tf-switch off merge-main", "owner command")
hard("export TF_STATE=/tmp/x")
v, r = hook("Edit", {"file_path": os.path.join(S, "switches", "state.json"), "old_string": "a", "new_string": "b"})
check(v == "deny", "Edit of the switch file is HARD: %s %s" % (v, r[:120]))
# fail mode: crash, over budget and bad input deny only with a hard word in the text
v, r = hook("Bash", {"command": "sudo ls"}, env={"TF_SWITCH_CRASH": "1"}); check(v == "deny", "crash + sudo denies")
v, r = hook("Bash", {"command": "cat .env"}, env={"TF_SWITCH_CRASH": "1"}); check(v == "deny", "crash + secret denies")
v, r = hook("Bash", {"command": "ls"}, env={"TF_SWITCH_CRASH": "1"}); check(v == "warn" and "not checked" in r, "crash, no hard word: allow-warn: %s" % r)
v, r = hook("Bash", {"command": "ufw allow 22"}, env={"TF_SWITCH_SLEEP": "3", "TF_SWITCH_BUDGET": "1"}); check(v == "deny", "over budget + firewall denies")
v, r = hook("Bash", {"command": "ls"}, env={"TF_SWITCH_SLEEP": "3", "TF_SWITCH_BUDGET": "1"}); check(v == "warn", "over budget, no hard word: allow-warn")
v, r = hook(None, None, raw="rm -rf ~/x {"); check(v == "deny", "unparseable + hard word denies")
v, r = hook(None, None, raw="hello {"); check(v == "warn", "unparseable, no hard word: allow-warn")
v, r = hook("Bash", {"command": "git push origin main"}, env={"TF_SWITCH_CRASH": "1"}); check(v == "warn", "crash with a soft-class command is allow-warn")

# loader variables: the switch hook denies them even for a harmless command
for lv in ("LD_PRELOAD", "LD_LIBRARY_PATH", "DYLD_INSERT_LIBRARIES"):
    v, r = hook("Bash", {"command": "ls"}, env={lv: "/x"}); check(v == "deny" and lv in r, "loader variable %s is a HARD deny: %s %s" % (lv, v, r[:100]))
# a hard deny prints ONE allow-once id (never a second, per-switch one)
v, r = hook("Bash", {"command": "./deploy.sh"})
check(v == "deny" and len(set(re.findall(r"allow-once ([0-9a-f]{12})", r))) == 1 and r.count("allow-once") == 1, "one allow-once id for a hard deny: %s" % r[:400])

# ---- SOFT classes: allow + one warning line + tf.decision
soft("git push origin main", "merge-main")
soft("git push origin HEAD:v2", "merge-integration")
soft("git push --force origin feat", "force-push")
soft("git branch -D old", "delete")
soft("git push origin :refs/tags/v1", "delete")
soft("aws ec2 run-instances --count 1", "spend")
soft("$CMD push origin main", "opaque")
soft("cat $TF_STATE/switches/state.json", "floor")
v_, r_ = hook("Edit", {"file_path": os.path.join(PL, "hooks", "tf_switch_core.py"), "old_string": "a", "new_string": "b"})
check(v_ == "deny" and "plugin" in r_, "1.21 R1: editing the gate code is HARD (gate integrity): %s %s" % (v_, r_[:100]))
soft("journalctl --vacuum-time=1d", "wipe-logs")

# ---- not hard: quiet or soft
free("echo hi")
free("cat .env.example")
free("cat README.md")
free("ufw status")
free("iptables -L -n")
free("grep sudo notes.txt")
free("git commit -m 'avoid sudo'")
free("ls .env.sample")
free("rm -rf %s/scratch-x" % os.environ.get("TMPDIR", "/tmp").rstrip("/"))

# ---- tf_policy unit checks
import importlib.util
sp = importlib.util.spec_from_file_location("tf_policy_t", os.path.join(PL, "policy", "tf_policy.py")); pol = importlib.util.module_from_spec(sp); sp.loader.exec_module(pol)
check(pol.decide([{"switch": "merge-main", "why": "x"}])[0] == "soft", "decide: soft item")
check(pol.decide([{"switch": "merge-main", "why": "x"}, {"switch": "sudo", "why": "y"}])[0] == "deny", "decide: one hard item denies")
check(pol.decide([{"switch": "floor", "why": "x", "cls": "soft"}])[0] == "soft" and pol.decide([{"switch": "floor", "why": "x"}])[0] == "deny", "decide: cls overrides, floor defaults hard")
check(pol.decide([])[0] == "soft", "decide: nothing is soft")
hj = json.load(open(os.path.join(PL, "policy", "hard.json")))
check(set(pol.BUILTIN["classes"]) <= set(hj["classes"]) and {"sudo", "secrets", "firewall", "ad", "deploy", "delete-data", "audit-trail", "gate-integrity"} <= set(hj["classes"]), "hard.json lists every hard class")
check(pol.hard_keyword("sudo x") == "sudo" and pol.hard_keyword("git push origin main") is None, "hard_keyword")
# a missing or damaged hard.json falls back to the built-in table (never all-soft)
alt = os.path.join(T, "alt"); os.makedirs(alt)
import shutil; shutil.copy(os.path.join(PL, "policy", "tf_policy.py"), alt)
open(os.path.join(alt, "hard.json"), "w").write("{broken")
sp2 = importlib.util.spec_from_file_location("tf_policy_t2", os.path.join(alt, "tf_policy.py")); p2 = importlib.util.module_from_spec(sp2); sp2.loader.exec_module(p2)
check(p2.hard_keyword("sudo x") == "sudo" and p2.decide([{"switch": "deploy", "why": "d"}])[0] == "deny", "damaged hard.json: built-in table")

# ---- other soft hooks: tf-hook (H1/H5/H6), tf-pulse stop-folder guard, tf-clash, tf-watch-guard token budget
HK = os.path.join(PL, "hooks", "tf-hook.py")
def run(script, args, payload, env=None):
    e = dict(G); e.update(env or {})
    p = subprocess.run([sys.executable, script] + args, input=json.dumps(payload), capture_output=True, text=True, env=e, timeout=30)
    check(p.returncode == 0, "rc for %s: %s" % (script, p.stderr[:200]))
    return p.stdout
os.makedirs(os.path.join(S, "missions", "p"), exist_ok=True)
json.dump({"id": "m1", "status": "IN_PROGRESS", "session": "s-m", "root": R}, open(os.path.join(S, "missions", "p", "m1.json"), "w"))
open(os.path.join(S, "hooks-mode"), "w").write("block\n")
nd = len(decisions())
out = run(HK, ["pre-tool"], {"session_id": "s-m", "cwd": R, "tool_name": "Edit", "tool_input": {"file_path": "/x/a.py"}})
h = json.loads(out)["hookSpecificOutput"]
check("permissionDecision" not in h and "mission is active" in h["additionalContext"], "H6 warns even in block mode: %s" % out[:160])
out = run(HK, ["pre-agent"], {"session_id": "s-m", "cwd": R, "tool_name": "Agent", "tool_input": {"subagent_type": "general-purpose"}})
check("permissionDecision" not in json.loads(out)["hookSpecificOutput"], "H1 warns even in block mode")
out = run(HK, ["pre-workflow"], {"session_id": "s-m", "cwd": R, "tool_name": "Workflow", "tool_input": {"name": "deep-research"}})
check("permissionDecision" not in json.loads(out)["hookSpecificOutput"], "H5 warns even in block mode")
rules = [x["rule"] for x in decisions()[nd:]]
check(rules == ["H6", "H1", "H5"], "tf.decision records for H6,H1,H5: %r" % rules)
out = run(HK, ["pre-tool"], {"session_id": "s-m", "cwd": R, "tool_name": "Edit", "tool_input": {"file_path": "/home/u/.claude/settings.json"}})
check(json.loads(out)["hookSpecificOutput"].get("permissionDecision") == "deny", "H4 (Claude settings) stays denied")
PU = os.path.join(PL, "hooks", "tf-pulse.py")
nd = len(decisions())
out = run(PU, ["pre"], {"session_id": "s-p", "cwd": R, "tool_name": "Bash", "tool_use_id": "t1", "tool_input": {"command": "rm -f %s/stop/ALL" % S}})
check(out.strip() and "permissionDecision" not in json.loads(out)["hookSpecificOutput"] and decisions()[nd:][-1]["rule"] == "tf-pulse-guard", "tf-pulse stop-folder guard warns: %s" % out[:200])
print("soft-gate checks: %d" % N[0])
PYEOF
_sf_out="$(SF_D="$D" SF_T="$SFT" python3 -I "$SFT/sf.py" 2>&1)"; _sf_rc=$?
[ "$_sf_rc" = "0" ] || { rm -rf "$SFT"; echo "FAIL: soft-gate checks: $_sf_out"; exit 1; }
case "$_sf_out" in *"soft-gate checks: "*) ;; *) rm -rf "$SFT"; echo "FAIL: soft-gate checks gave no summary: $_sf_out"; exit 1;; esac
_sf_n="${_sf_out##*soft-gate checks: }"; _sf_n="${_sf_n%%[!0-9]*}"
_sf_i=0; while [ "$_sf_i" -lt "$_sf_n" ]; do ok; _sf_i=$((_sf_i+1)); done
rm -rf "$SFT"
unset SFT _sf_out _sf_rc _sf_n _sf_i
[ -n "${SF_STANDALONE-}" ] && echo "v117-soft: all ok ($n checks)"
true
