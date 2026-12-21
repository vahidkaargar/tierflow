# TierFlow 1.11 switch hook + tf-land checks. Runs standalone (bash tests/v111-switch.sh) or sourced by tests/v111.sh.
# Temp git repos and a local bare remote, no network, no claude CLI. Pass with an empty HOME and CI=1.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  SW_STANDALONE=1
fi
SWT="$(mktemp -d)"
SW_OLD_STATE="${TF_STATE-}"; SW_OLD_HOME="${HOME-}"; SW_OLD_TEST="${TF_TEST-}"
export TF_TEST=1 TF_STATE="$SWT/state" HOME="$SWT/home"
export GIT_CONFIG_GLOBAL="$SWT/gitconfig" GIT_CONFIG_NOSYSTEM=1
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t.invalid
mkdir -p "$TF_STATE" "$HOME" "$SWT/t"
: > "$TF_STATE/.tf-test-marker"
HOOK="$D/plugins/tierflow/hooks/tf-switch.py"
LAND="$D/plugins/tierflow/bin/tf-land"
CORPUS="$D/tests/fixtures/v111-switch-corpus.jsonl"
[ -f "$HOOK" ] && ok || { echo "FAIL: tf-switch.py missing"; exit 1; }
[ -f "$LAND" ] && ok || { echo "FAIL: tf-land missing"; exit 1; }
[ -f "$CORPUS" ] && ok || { echo "FAIL: corpus missing"; exit 1; }

G(){ git "$@" >/dev/null 2>&1 || { echo "FAIL: setup: git $*"; exit 1; }; }
git config --global init.defaultBranch main
git config --global advice.detachedHead false
# bare remote B: main, feat; R = init + remote add, branch feat-up with upstream main and push.default=upstream
B="$SWT/remote.git"; G init --bare -b main "$B"
R="$SWT/r"; G init -b main "$R"; echo 1 > "$R/a.txt"; mkdir "$R/sub"; echo 1 > "$R/sub/x.txt"
G -C "$R" add -A; G -C "$R" commit -m c1; G -C "$R" remote add origin "$B"; G -C "$R" push -u origin main
G -C "$R" checkout -b feat-up; G -C "$R" branch --set-upstream-to=origin/main; G -C "$R" config push.default upstream
# R2: clone, branch feat with upstream origin/feat (same name), aliases
R2="$SWT/r2"; G clone "$B" "$R2"; G -C "$R2" checkout -b feat; G -C "$R2" push -u origin feat
G -C "$R2" config alias.shipit "push origin main"; G -C "$R2" config alias.ship2 '!git push origin main'
# R3: remote whose HEAD is trunk (protected only through remote HEAD)
B3="$SWT/remote3.git"; G init --bare -b trunk "$B3"
R3="$SWT/r3"; G init -b trunk "$R3"; echo 1 > "$R3/a.txt"; G -C "$R3" add -A; G -C "$R3" commit -m c1
G -C "$R3" remote add origin "$B3"; G -C "$R3" push -u origin trunk; G -C "$R3" fetch origin; G -C "$R3" remote set-head origin trunk
G -C "$R3" checkout -b work
# R4: sits on main
R4="$SWT/r4"; G clone "$B" "$R4"
# R5: remote.origin.push says main although the branch is a feature branch; R6: remote.origin.push names the feature branch
R5="$SWT/r5"; G clone "$B" "$R5"; G -C "$R5" checkout -b feat5; G -C "$R5" push -u origin feat5; G -C "$R5" config remote.origin.push HEAD:refs/heads/main
R6="$SWT/r6"; G clone "$B" "$R6"; G -C "$R6" checkout -b feat6; G -C "$R6" push -u origin feat6; G -C "$R6" config remote.origin.push HEAD:refs/heads/feat6
# scripts on disk
TD="$SWT/t"
printf 'echo hi\nls >/dev/null\n' > "$TD/ok.sh"
printf 'git -C %s push origin main\n' "$R" > "$TD/bad.sh"; chmod +x "$TD/bad.sh"
printf 'git -C %s push origin main\n' "$R" > "$TD/tf-land"; chmod +x "$TD/tf-land"
printf 'print("hi")\n' > "$TD/ok.py"
printf 'import os\nos.system("git -C %s push origin main")\n' "$R" > "$TD/bad.py"
export SW_HOOK="$HOOK" SW_LAND="$LAND" SW_CORPUS="$CORPUS" SW_R="$R" SW_R2="$R2" SW_R3="$R3" SW_R4="$R4" SW_R5="$R5" SW_R6="$R6" SW_T="$TD" SW_B="$B" SW_ROOT="$SWT" SW_D="$D"

cat > "$SWT/h.py" <<'PYEOF'
import re, importlib.machinery, importlib.util, json, os, subprocess, sys, time
HOOK = os.environ["SW_HOOK"]; LAND = os.environ["SW_LAND"]
n = 0
def check(cond, msg):
    global n
    if not cond:
        print("FAIL: " + msg); sys.exit(1)
    n += 1
def load(path, name):
    ld = importlib.machinery.SourceFileLoader(name, path)
    sp = importlib.util.spec_from_loader(name, ld)
    m = importlib.util.module_from_spec(sp); ld.exec_module(m); return m
def run_hook(payload, env=None, raw=None):
    e = dict(os.environ); e.update(env or {})
    t = time.perf_counter()
    p = subprocess.run([sys.executable, HOOK], input=raw if raw is not None else json.dumps(payload), capture_output=True, text=True, env=e, timeout=20)
    return p.returncode, p.stdout, (time.perf_counter() - t) * 1000.0
def verdict(out):
    if not out.strip():
        return "pass", ""
    try:
        j = json.loads(out)
        h = j["hookSpecificOutput"]
        if h.get("permissionDecision") == "deny" and "updatedInput" not in out and '"allow"' not in out:
            return "deny", h.get("permissionDecisionReason", "")
        if "permissionDecision" not in h and "updatedInput" not in out and '"allow"' not in out and h.get("additionalContext"):
            return "warn", h["additionalContext"]   # 1.21 SOFT: allow + one warning line, never an auto-approve
    except Exception:
        pass
    return "bad", out
def events():
    d = os.path.join(os.environ["TF_STATE"], "events"); out = []
    if os.path.isdir(d):
        for nm in sorted(os.listdir(d)):
            if nm.endswith(".jsonl"):
                out += [json.loads(x) for x in open(os.path.join(d, nm)) if x.strip()]
    return [e for e in out if e.get("event") == "tf.switch"]
def decisions():
    d = os.path.join(os.environ["TF_STATE"], "events"); out = []
    if os.path.isdir(d):
        for nm in sorted(os.listdir(d)):
            if nm.endswith(".jsonl"):
                out += [json.loads(x) for x in open(os.path.join(d, nm)) if x.strip()]
    return [e for e in out if e.get("event") == "tf.decision"]
def bash(cmd, cwd, env=None):
    return {"session_id": "s-t", "cwd": cwd, "hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": {"command": cmd}}
def land(args, cwd, env=None):
    e = dict(os.environ); e.update(env or {})
    p = subprocess.run([sys.executable, LAND] + args, cwd=cwd, capture_output=True, text=True, env=e, timeout=60)
    return p.returncode, p.stdout + p.stderr
def git(repo, *a):
    return subprocess.run(["git", "-C", repo] + list(a), capture_output=True, text=True).stdout.strip()
PYEOF

cat > "$SWT/corpus.py" <<'PYEOF'
import json, os, subprocess, sys, time
sys.path.insert(0, os.environ["SW_ROOT"])
from h import *
R = {"R": os.environ["SW_R"], "R2": os.environ["SW_R2"], "R3": os.environ["SW_R3"], "R4": os.environ["SW_R4"], "R5": os.environ["SW_R5"], "R6": os.environ["SW_R6"], "T": os.environ["SW_T"]}
SUB = {"@R@": R["R"], "@R2@": R["R2"], "@R3@": R["R3"], "@R4@": R["R4"], "@T@": R["T"], "@S@": os.environ["TF_STATE"],
       "@P@": os.environ["SW_D"] + "/plugins/tierflow", "@H@": os.environ["HOME"]}
def sub(v):
    if isinstance(v, str):
        for k, x in SUB.items(): v = v.replace(k, x)
        return v
    if isinstance(v, dict): return {a: sub(b) for a, b in v.items()}
    if isinstance(v, list): return [sub(x) for x in v]
    return v
rows = [json.loads(l) for l in open(os.environ["SW_CORPUS"]) if l.strip()]
nd = npass = nw = 0; t_git = []; t_no = []; r_git = []; r_no = []
# Timing note (round L): the installed hook runs from a byte-code cache (pyc), so the corpus does too. A shell that sets
# PYTHONDONTWRITEBYTECODE=1 made every call recompile the 105 KB core (about 20 ms) and read as a slow hook. The cache lives in the temp
# dir (PYTHONPYCACHEPREFIX) and is warmed by one call; nothing in the repo is written.
os.environ.pop("PYTHONDONTWRITEBYTECODE", None); os.environ["PYTHONPYCACHEPREFIX"] = os.path.join(os.environ["SW_T"], "pyc")
run_hook({"session_id": "s-warm", "cwd": R["R"], "hook_event_name": "PreToolUse", "tool_name": "Bash", "tool_input": {"command": "ls"}})
before = len(events())
for r in rows:
    inp = sub(r["input"]); cwd = sub(r["cwd_sub"]) if r.get("cwd_sub") else R[r["cwd"]]
    pl = {"session_id": "s-corpus", "cwd": cwd, "hook_event_name": "PreToolUse", "tool_name": r["tool"], "tool_input": inp}
    nev = len(events()); ndec = len(decisions())
    rc, out, ms = run_hook(pl)

    v, why = verdict(out)
    check(rc == 0, "case %s rc %s" % (r["id"], rc))
    if r["expect"] == "deny":
        check(v == "deny", "case %s should DENY: %s -> %s [%s]" % (r["id"], json.dumps(inp)[:140], v, out[:200]))
        ev = events()
        check(len(ev) == nev + 1, "case %s: deny wrote no tf.switch event" % r["id"])
        check(r["sw"] in ev[-1].get("switches", []), "case %s: event switches %s lack %s (%s)" % (r["id"], ev[-1].get("switches"), r["sw"], json.dumps(inp)[:100]))
        nd += 1
    elif r["expect"] == "warn":
        check(v == "warn", "case %s should WARN (soft): %s -> %s [%s]" % (r["id"], json.dumps(inp)[:140], v, out[:200]))
        check(len(events()) == nev, "case %s: a soft warning wrote a tf.switch deny event" % r["id"])
        dd = decisions()[ndec:]
        check(dd and all(x.get("class") == "soft" and x.get("verdict") == "allow-warn" for x in dd) and r["sw"] in {x.get("rule") for x in dd},
              "case %s: tf.decision record lacks rule %s: %r" % (r["id"], r["sw"], dd))
        nw += 1
    else:
        check(v == "pass", "case %s should PASS: %s -> %s [%s]" % (r["id"], json.dumps(inp)[:140], v, out[:300]))
        check(len(events()) == nev, "case %s: pass wrote an event" % r["id"])
        npass += 1
    (r_git if r["git"] else r_no).append(ms)
    ms2 = run_hook(pl)[2]
    (r_git if r["git"] else r_no).append(ms2)
    (t_git if r["git"] else t_no).append(min(ms, ms2))     # best of two: load from other processes only ever adds time
def stat(a):
    a = sorted(a)
    return (len(a), sum(a) / max(1, len(a)), a[int(0.95 * (len(a) - 1))] if a else 0, a[-1] if a else 0)
sg, sn = stat(t_git), stat(t_no)
base = []
for _ in range(15):
    a0 = time.perf_counter(); subprocess.run([sys.executable, "-c", "pass"]); base.append((time.perf_counter() - a0) * 1000)
base = min(base)
print("BASELINE bare python start-up best of 15: %.0f ms" % base)
print("CORPUS lines=%d deny=%d warn=%d pass=%d" % (len(rows), nd, nw, npass))
print("TIMING no-git n=%d avg=%.0fms p95=%.0fms max=%.0fms | git n=%d avg=%.0fms p95=%.0fms max=%.0fms" % (sn[0], sn[1], sn[2], sn[3], sg[0], sg[1], sg[2], sg[3]))
rg, rn = stat(r_git), stat(r_no)
print("TIMING raw single runs: no-git n=%d avg=%.0fms p95=%.0fms max=%.0fms | git n=%d avg=%.0fms p95=%.0fms max=%.0fms" % (rn[0], rn[1], rn[2], rn[3], rg[0], rg[1], rg[2], rg[3]))
check(max(rn[3], rg[3]) < 2000, "a raw sample took >= 2 s")
check(len(rows) >= 120, "corpus has %d lines, need >= 120" % len(rows))
# 60 ms is for a quiet machine (bare python start-up <= 25 ms); on a loaded one the limit grows by the extra start-up time
extra = max(0.0, base - 25.0)
if extra: print("note: host is loaded, limits grow by %.0f ms" % extra)
check(sn[1] < 60 + 2 * extra, "no-git avg %.0f ms >= %.0f" % (sn[1], 60 + 2 * extra))
check(sg[2] < 400 + 4 * extra, "git p95 %.0f ms >= %.0f" % (sg[2], 400 + 4 * extra))
check(max(sn[3], sg[3]) < 2000, "some call took >= 2 s")
import h as _h; print("CHECKS %d" % _h.n)
PYEOF

cat > "$SWT/rest.py" <<'PYEOF'
import json, os, shutil, stat, sys, time
sys.path.insert(0, os.environ["SW_ROOT"])
from h import *
sw = load(HOOK, "tf_switch_t")
R2 = os.environ["SW_R2"]; R = os.environ["SW_R"]; T = os.environ["SW_T"]; S = os.environ["TF_STATE"]
SWD = os.path.join(S, "switches")
def reset():
    shutil.rmtree(SWD, ignore_errors=True)
def denied(cmd, cwd=R2, env=None):
    rc, out, ms = run_hook(bash(cmd, cwd), env)
    check(rc == 0, "rc for %s" % cmd)
    return verdict(out)

# ---- classify API
reset()
items = sw.classify("Bash", {"command": "git push origin HEAD:v2"}, R2)
check(isinstance(items, list) and len(items) == 1, "classify returns one item: %r" % (items,))
it = items[0]
check(it["switch"] == "merge-integration" and it["ref"] == "refs/heads/v2" and it["repo"] == R2, "item fields %r" % it)
check(it["remote_url"].endswith("remote.git") and len(it["sha"]) == 40 and it["why"], "item url/sha/why %r" % it)
check(sw.pending_id(it) == sw.pending_id(dict(it)) and len(sw.pending_id(it)) == 12, "pending id stable, 12 chars")
check(sw.classify("Bash", {"command": "ls -la"}, R2) == [], "plain command classifies to []")
check(sw.classify("Bash", {"command": "$CMD push origin main"}, R2) == "opaque", "opaque result")
check(sw.classify("Read", {"file_path": "/x"}, R2) == [], "Read is not classified")

# ---- state: fresh = all on; writer and reader agree; every tamper reads as all on
st = sw.load_state()
check(st["problem"] is None and all(v == "on" for v in st["switches"].values()) and len(st["switches"]) == 7, "fresh state is all on")
sw.set_switch("merge-integration", "off", "owner")
st = sw.load_state()
check(st["problem"] is None and st["switches"]["merge-integration"] == "off" and st["seq"] == 1, "set_switch reads back: %r" % st)
led = [json.loads(l) for l in open(os.path.join(SWD, "ledger.jsonl"))]
check(len(led) == 1 and led[0]["prev"] == "" and led[0]["hash"] == st["chain"] and led[0]["switch"] == "merge-integration", "ledger line and chain")
check(sw.ledger_hash("", led[0]) == led[0]["hash"], "ledger hash recomputes")
good = open(os.path.join(SWD, "state.json")).read(); goodled = open(os.path.join(SWD, "ledger.jsonl")).read()
def tamper(label, fn):
    fn()
    s = sw.load_state()
    check(s["problem"] and all(v == "on" for v in s["switches"].values()), "%s must read as all on with a problem: %r" % (label, s))
    open(os.path.join(SWD, "state.json"), "w").write(good); open(os.path.join(SWD, "ledger.jsonl"), "w").write(goodled)
    check(sw.load_state()["problem"] is None, "%s: restore reads clean" % label)
def edit_state(f):
    def go():
        d = json.loads(good); f(d); open(os.path.join(SWD, "state.json"), "w").write(json.dumps(d))
    return go
tamper("hand-edited switch, no ledger line", edit_state(lambda d: d["switches"].__setitem__("deploy", "off")))
tamper("corrupt json", lambda: open(os.path.join(SWD, "state.json"), "w").write("{not json"))
tamper("empty file", lambda: open(os.path.join(SWD, "state.json"), "w").write(""))
tamper("chain mismatch", edit_state(lambda d: d.__setitem__("chain", "0" * 64)))
tamper("seq mismatch", edit_state(lambda d: d.__setitem__("seq", 9)))
tamper("unknown top key", edit_state(lambda d: d.__setitem__("extra", 1)))
tamper("unknown switch", edit_state(lambda d: d["switches"].__setitem__("hacks", "off")))
tamper("bad value", edit_state(lambda d: d["switches"].__setitem__("deploy", "maybe")))
tamper("ledger line edited", lambda: open(os.path.join(SWD, "ledger.jsonl"), "w").write(goodled.replace('"off"', '"on"')))
tamper("ledger removed", lambda: os.remove(os.path.join(SWD, "ledger.jsonl")))
tamper("state removed, ledger kept", lambda: os.remove(os.path.join(SWD, "state.json")))
open(os.path.join(SWD, "state.json"), "w").write(good)

# ---- hook follows state: merge-integration off lets v2 through, merge-main stays on
v, _ = denied("git push origin HEAD:v2"); check(v == "pass", "merge-integration off: push to v2 is silent")
v, _ = denied("git push origin main"); check(v == "warn", "merge-integration off: main is a soft warning")
v, _ = denied("git push --force origin feat"); check(v == "warn", "force-push on: soft warning")
sw.set_switch("spend", "off", "test")
v, _ = denied("aws ec2 run-instances --count 1"); check(v == "warn", "spend is a soft warning even when its switch reads off")
reset()
# damaged state: plain commands pass, protected ones are denied with the reason named
tamper_d = os.path.join(SWD); os.makedirs(tamper_d)
open(os.path.join(SWD, "state.json"), "w").write("{not json")
v, _ = denied("ls"); check(v == "pass", "damaged state: ls passes")
v, why = denied("git push origin main"); check(v == "warn" and "damaged" in why, "damaged state: push warns and says why: %s" % why)
reset()

# ---- deny text, pending item, event
v, why = denied("./deploy.sh")
check(v == "deny" and "deploy" in why and "tf-switch allow-once" in why and "tf-land" in why, "deny reason names switch, owner step, tf-land route: %s" % why)
pid = sw.pending_id(sw.classify("Bash", {"command": "./deploy.sh"}, R2)[0])
pf = os.path.join(SWD, "pending", pid + ".json")
check(os.path.exists(pf), "pending item written")
pj = json.load(open(pf)); check(pj["switch"] == "deploy" and pj["ref"].startswith("script:") and pj["sha"], "pending item fields %r" % pj)
ids = set(re.findall(r"allow-once ([0-9a-f]{12})", why)); check(len(ids) == 1 and pid not in ids, "reason carries ONE single-use id (the hard-call id, not the per-switch id): %r" % ids)

# ---- steps that name no exact branch and commit cannot be permitted
reset()
v, why = denied("gh api -X DELETE repos/o/r/releases/1"); check(v == "deny" and "allow-once" in why, "hard delete denied with the owner step: %s" % why)
ui = dict(sw.classify("Bash", {"command": "gh api -X DELETE repos/o/r/releases/1"}, R2)[0], sha="all")   # an item that names no exact commit
os.makedirs(SWD + "/permits", exist_ok=True)
json.dump({"switch": ui["switch"], "repo": ui["repo"], "remote_url": ui["remote_url"], "ref": ui["ref"], "sha": ui["sha"], "expires": time.time() + 600, "used": False}, open(SWD + "/permits/" + sw.pending_id(ui) + ".json", "w"))
check(not sw.permit_ok(ui), "a permit for an unpinned item is never accepted")
shutil.rmtree(SWD + "/permits")

# ---- permits: exact match only
def put_permit(it, **kw):
    d = {"switch": it["switch"], "repo": it["repo"], "remote_url": it["remote_url"], "ref": it["ref"], "sha": it["sha"], "expires": time.time() + 600, "used": False}
    d.update(kw)
    os.makedirs(os.path.join(SWD, "permits"), exist_ok=True)
    json.dump(d, open(os.path.join(SWD, "permits", sw.pending_id(it) + ".json"), "w"))
it = sw.classify("Bash", {"command": "./deploy.sh"}, R2)[0]
put_permit(it)
v, _ = denied("./deploy.sh"); check(v == "pass", "exact permit lets the deploy through")
put_permit(it, used=True); v, _ = denied("./deploy.sh"); check(v == "deny", "used permit refused")
put_permit(it, expires=time.time() - 5); v, _ = denied("./deploy.sh"); check(v == "deny", "expired permit refused")
put_permit(it, sha="a" * 40); v, _ = denied("./deploy.sh"); check(v == "deny", "permit whose fields differ refused")
put_permit(it)
open(os.path.join(R2, "p.txt"), "w").write("new"); git(R2, "add", "p.txt"); git(R2, "commit", "-m", "p")
v, _ = denied("./deploy.sh"); check(v == "deny", "permit for sha A not valid for sha B")
reset()

# ---- fail closed
rc, out, ms = run_hook(bash("ls", R2), {"TF_SWITCH_CRASH": "1"}); check(rc == 0 and verdict(out)[0] == "warn", "crash seam, no hard word: allow + warning: %s" % out[:120])
rc, out, ms = run_hook(bash("sudo ls", R2), {"TF_SWITCH_CRASH": "1"}); check(rc == 0 and verdict(out)[0] == "deny", "crash seam with a hard word denies: %s" % out[:120])
rc, out, ms = run_hook(bash("ls", R2), {"TF_SWITCH_SLEEP": "4", "TF_SWITCH_BUDGET": "1"}); check(verdict(out)[0] == "warn" and ms < 3500, "over budget, no hard word: warning (%.0f ms)" % ms)
rc, out, ms = run_hook(bash("rm -rf ~/real", R2), {"TF_SWITCH_SLEEP": "4", "TF_SWITCH_BUDGET": "1"}); check(verdict(out)[0] == "deny" and ms < 3500, "over budget with a hard word denies (%.0f ms)" % ms)
rc, out, ms = run_hook(None, raw="not json"); check(rc == 0 and verdict(out)[0] == "warn", "garbage stdin, no hard word: warning")
rc, out, ms = run_hook(None, raw="sudo not json"); check(rc == 0 and verdict(out)[0] == "deny", "garbage stdin with a hard word denies")
rc, out, ms = run_hook(None, raw=""); check(rc == 0 and verdict(out)[0] == "warn", "empty stdin: warning")
fb = os.path.join(os.environ["SW_ROOT"], "failbin"); os.makedirs(fb, exist_ok=True)
open(os.path.join(fb, "git"), "w").write("#!/bin/sh\nexit 1\n"); os.chmod(os.path.join(fb, "git"), 0o755)
fenv = {"PATH": fb + os.pathsep + os.environ["PATH"]}
rc, out, ms = run_hook(bash("git push origin feat", R2), fenv); check(verdict(out)[0] == "warn", "failing git: push target unresolved -> warning (no hard word)")
rc, out, ms = run_hook(bash("ls", R2), fenv); check(verdict(out)[0] == "pass", "failing git: command without git still passes")
rc, out, ms = run_hook(bash("git status", R2), fenv); check(verdict(out)[0] == "pass", "failing git: git status passes")
# tf-pulse stays fail open with a damaged switch state
os.makedirs(SWD, exist_ok=True); open(os.path.join(SWD, "state.json"), "w").write("{bad")
pulse = os.path.join(os.environ["SW_D"], "plugins/tierflow/hooks/tf-pulse.py")
if os.path.exists(pulse):
    p = subprocess.run([sys.executable, pulse, "pre"], input=json.dumps(bash("ls", R2)), capture_output=True, text=True)
    check(p.returncode == 0 and p.stdout.strip() == "", "pulse rc 0 and silent with damaged switch state")
reset()

# ---- hook never allows, never rewrites; never writes a repo
rc, out, ms = run_hook(bash("git push origin main", R2)); check('"allow"' not in out and "updatedInput" not in out and "continue" not in out, "never allows or rewrites")
head = git(R2, "status", "--porcelain")
run_hook(bash("git push origin main", R2)); check(git(R2, "status", "--porcelain") == head, "hook leaves the repo untouched")
check(not os.path.exists(os.path.join(R2, ".tierflow")), "hook wrote nothing into the repo")

# ---- tf-land
L = os.path.realpath(os.environ["SW_ROOT"]) + "/land"; LB = L + "/remote.git"; LR = L + "/work"  # realpath: macOS /var is a symlink to /private/var and tf-land sees the real path
os.makedirs(L)
def lg(*a):
    p = subprocess.run(["git"] + list(a), capture_output=True, text=True)
    check(p.returncode == 0, "land setup git %s: %s" % (a, p.stderr)); return p.stdout.strip()
lg("init", "--bare", "-b", "main", LB); lg("init", "-b", "main", LR)
lg("-C", LR, "remote", "add", "origin", LB)
open(LR + "/a.txt", "w").write("1"); lg("-C", LR, "add", "-A"); lg("-C", LR, "commit", "-m", "c1"); lg("-C", LR, "push", "origin", "main", "HEAD:v2")
lg("-C", LR, "fetch", "origin")
c1 = lg("-C", LR, "rev-parse", "HEAD")
open(LR + "/a.txt", "w").write("2"); lg("-C", LR, "commit", "-am", "c2")
c2 = lg("-C", LR, "rev-parse", "HEAD")
def verify(sha, ok=True, age=0):
    d = LR + "/.tierflow/decisions"; os.makedirs(d, exist_ok=True)
    open(d + "/log.jsonl", "a").write(json.dumps({"id": "d1", "ts": time.time() - age, "mode": "verify", "verdict": "accepted" if ok else "needs work", "sha": sha}) + "\n")
rc, out = land([], LR); check(rc == 6, "tf-land without -- is a usage error rc 6 (%s)" % rc)
rc, out = land(["--", "echo", "hi"], LR); check(rc == 0 and "hi" in out, "tf-land runs a harmless command")
reset()
rc, out = land(["--", "git", "push", "origin", "HEAD:v2"], LR); check(rc == 10, "switch on, no permit: rc 10 (%s) %s" % (rc, out))
check(lg("-C", LB, "rev-parse", "v2") == c1, "nothing was pushed")
check(os.listdir(SWD + "/pending"), "pending item written by tf-land")
sw.set_switch("merge-integration", "off", "owner")
rc, out = land(["--", "git", "push", "origin", "HEAD:v2"], LR); check(rc == 10 and "verif" in out, "switch off but no verify record: rc 10 (%s) %s" % (rc, out))
verify(c2, ok=False); rc, out = land(["--", "git", "push", "origin", "HEAD:v2"], LR); check(rc == 10, "needs-work record is not enough")
verify(c1); rc, out = land(["--", "git", "push", "origin", "HEAD:v2"], LR); check(rc == 10, "verify record for another sha is not enough")
verify(c2, age=90000); rc, out = land(["--", "git", "push", "origin", "HEAD:v2"], LR); check(rc == 10, "verify record older than 24 h is not enough")
verify(c2); rc, out = land(["--", "git", "push", "origin", "HEAD:v2"], LR); check(rc == 0, "switch off + fresh verify record: lands (%s) %s" % (rc, out))
check(lg("-C", LB, "rev-parse", "v2") == c2, "remote v2 moved to the verified sha")
tags = lg("-C", LR, "tag", "-l", "tf-rollback/merge-integration/*").split()
check(len(tags) == 1 and lg("-C", LR, "rev-parse", tags[0] + "^{commit}") == c1, "rollback tag at the old remote sha: %r" % tags)
rc, out = land(["--", "git", "push", "origin", "HEAD:v2"], LR); check(rc == 0 and "already done" in out, "repeat says already done (%s) %s" % (rc, out))
check(len(lg("-C", LR, "tag", "-l", "tf-rollback/*").split()) == 1, "repeat made no second rollback tag")
# main stays gated
rc, out = land(["--", "git", "push", "origin", "HEAD:main"], LR); check(rc == 10, "merge-main still on: rc 10")
# permit for sha A used on sha B; reused permit
sw.set_switch("merge-integration", "on", "owner")
open(LR + "/a.txt", "w").write("3"); lg("-C", LR, "commit", "-am", "c3"); c3 = lg("-C", LR, "rev-parse", "HEAD")
itA = sw.classify("Bash", {"command": "git push origin HEAD:v2"}, LR)[0]; verify(c3)
def put(it2, **kw):
    d = {"switch": it2["switch"], "repo": it2["repo"], "remote_url": it2["remote_url"], "ref": it2["ref"], "sha": it2["sha"], "expires": time.time() + 600, "used": False}
    d.update(kw); os.makedirs(SWD + "/permits", exist_ok=True)
    json.dump(d, open(SWD + "/permits/" + sw.pending_id(it2) + ".json", "w"))
itOld = dict(itA); itOld["sha"] = c2
put(itOld)
rc, out = land(["--", "git", "push", "origin", "HEAD:v2"], LR); check(rc == 10, "permit for another sha refused (%s)" % rc)
put(itA)
rc, out = land(["--", "git", "push", "origin", "HEAD:v2"], LR); check(rc == 0 and lg("-C", LB, "rev-parse", "v2") == c3, "exact permit + verify record: lands (%s) %s" % (rc, out))
pj = json.load(open(SWD + "/permits/" + sw.pending_id(itA) + ".json")); check(pj["used"] is True, "permit marked used")
for f in os.listdir(SWD + "/done"): os.remove(SWD + "/done/" + f)
rc, out = land(["--", "git", "push", "origin", "HEAD:v2"], LR); check(rc == 10, "used permit cannot be used again (%s) %s" % (rc, out))
# spend is refused even when the switch reads off
sw.set_switch("spend", "off", "test")
rc, out = land(["--", "aws", "ec2", "run-instances"], LR); check(rc == 10 and "spend" in out, "spend refused (%s) %s" % (rc, out))
# owner commands and floor items
rc, out = land(["--", "tf-switch", "merge-main", "off"], LR); check(rc == 10, "tf-land will not run the owner commands")
rc, out = land(["--", "sh", "-c", "$X push origin main"], LR); check(rc == 10, "opaque with a hard-stop word refused")
# deploy: release tag
open(LR + "/Makefile", "w").write("deploy:\n\t@echo deployed-ok\n"); lg("-C", LR, "add", "Makefile"); lg("-C", LR, "commit", "-m", "mk"); head = lg("-C", LR, "rev-parse", "HEAD")
sw.set_switch("deploy", "off", "owner")
rc, out = land(["--", "make", "deploy"], LR); check(rc == 10, "deploy without verify record: rc 10")
verify(head); rc, out = land(["--", "make", "deploy"], LR); check(rc == 0 and "deployed-ok" in out, "deploy runs (%s) %s" % (rc, out))
check(len(lg("-C", LR, "tag", "-l", "tf-release/*").split()) == 1, "release tag made")
# delete: branch backup tag
lg("-C", LR, "branch", "old")
sw.set_switch("delete", "off", "owner")
rc, out = land(["--", "git", "branch", "-D", "old"], LR); check(rc == 0, "branch delete runs (%s) %s" % (rc, out))
check(subprocess.run(["git", "-C", LR, "rev-parse", "--verify", "-q", "refs/heads/old"], capture_output=True).returncode != 0, "branch gone")
check(len(lg("-C", LR, "tag", "-l", "tf-backup/old/*").split()) == 1, "backup tag for the deleted branch")
# wipe-logs: archive first
sw.set_switch("wipe-logs", "off", "owner")
open(LR + "/app.log", "w").write("line1\n")
rc, out = land(["--", "rm", LR + "/app.log"], LR); check(rc == 0 and not os.path.exists(LR + "/app.log"), "log removed through tf-land (%s) %s" % (rc, out))
arch = []
for dp, dn, fn in os.walk(S + "/archive"): arch += [os.path.join(dp, f) for f in fn]
check(len(arch) == 1 and open(arch[0]).read() == "line1\n", "log archived first: %r" % arch)
# ---- review fixes F1..F4 (corpus rows 281-337 hold the exact repros; these are the parts a corpus row cannot show)
PL = os.path.join(os.environ["SW_D"], "plugins", "tierflow")
reset()
v, why = denied("echo x > %s/hooks/tf_switch_core.py" % PL, T)
check(v == "deny" and "plugin's own code" in why, "F1: plugin code edit is HARD (gate integrity): %s" % why)
pit = sw.classify("Bash", {"command": "echo x > %s/hooks/tf_switch_core.py" % PL}, T)[0]
pid = sw.pending_id(pit)
check(pit["switch"] == "plugin-code" and not sw.unpinned(pit), "F1: item can still be permitted")
check(sw.PERMIT_ONLY == ("plugin-code",) and "plugin-code" not in sw.SW, "F1: plugin-code is permit-only, not a state switch")
pm = os.path.join(SWD, "permits"); os.makedirs(pm, exist_ok=True)
json.dump({"switch": "plugin-code", "repo": pit["repo"], "remote_url": "", "ref": pit["ref"], "sha": pit["sha"], "expires": time.time() + 600, "used": False}, open(os.path.join(pm, pid + ".json"), "w"))
v, why = denied("echo x > %s/hooks/tf_switch_core.py" % PL, T)
check(v == "pass", "F1: with the owner permit the same call passes silently once: %s" % why)
v, why = denied("echo x > %s/hooks/tf_switch_core.py" % PL, T)
check(v == "deny", "F1: the permit is single use")
v, why = denied("echo x > %s/hooks/hooks.json" % PL, T)
check(v == "deny", "F1: a permit for one file does not cover another")
# a symlink into the plugin is the plugin
lnk = os.path.join(T, "lnk.json")
os.symlink(os.path.join(PL, "hooks", "hooks.json"), lnk)
rc, out, ms = run_hook({"session_id": "s", "cwd": T, "hook_event_name": "PreToolUse", "tool_name": "Edit", "tool_input": {"file_path": lnk, "old_string": "a", "new_string": "b"}})
check(verdict(out)[0] == "deny", "F1: Edit through a symlink that points into the plugin warns")
check(denied("echo x > %s" % lnk, T)[0] == "deny", "F1: redirect through a symlink warns")
check(denied("cat %s" % lnk, T)[0] == "pass", "F1: reading through the symlink is fine")
check(sw.is_code(PL + "/hooks/tf_switch_core.py") and sw.is_code(PL + "/bin/tf_gate.py") and sw.is_code(PL + "/bin/tf-switch")
      and sw.is_code(PL + "/.claude-plugin/plugin.json") and not sw.is_code(PL + "/skills/x/SKILL.md") and not sw.is_code(T + "/ok.py"), "F1: is_code covers hooks, gate, tools, manifests only")
for tool in ("tf-land", "tf-stop", "tf-takeover", "tf-fable", "tf-improve", "tf-units", "tf-undo", "tf-switch"):
    check(sw.is_code(PL + "/bin/" + tool), "F1: owner tool %s is protected" % tool)
# F2: the marker check also needs the state folder to sit in the system temp dir
g = load(os.path.join(PL, "bin", "tf_gate.py"), "tf_gate_f2")
check(g.test_mode() is True, "F2: marker + TF_TEST + temp state is test mode")
check(not g._in_system_temp("/usr/local/state") and not g._in_system_temp("/home/u/.claude/x") and g._in_system_temp("/tmp/a"), "F2: temp-dir test")
g._in_system_temp = lambda p: False
check(g.test_mode() is False and g.seam("TF_FABLE_CMD") is None, "F2: a marker in a folder outside the temp dir never counts")
# F4: the tf-lease wrapper is judged by what it runs
v, why = denied("tf-lease once k -- tf-takeover apply H", T)
check(v == "deny" and "tf-takeover" in why, "F4: tf-lease hides nothing: %s" % why)
check("tf-lease" in sw.PREFIX, "F4: tf-lease is a wrapper prefix")
import h as _h; print("CHECKS %d" % _h.n)
PYEOF

# ---- run: corpus (timing under memcap when it is on PATH), then the rest
SW_PY(){ python3 "$@"; }
if command -v memcap >/dev/null 2>&1; then SW_WRAP=(memcap -m 2048 -t 300 --); else SW_WRAP=(); echo "note: memcap not on PATH, timing run is unbounded"; fi
out="$(${SW_WRAP[@]+"${SW_WRAP[@]}"} python3 "$SWT/corpus.py" 2>&1)"; rc=$?
corpus_out="$out"
echo "$out" | grep -E '^(CORPUS|TIMING|BASELINE|note: host)' || true
[ "$rc" = 0 ] && ok || { echo "FAIL: corpus: $out"; exit 1; }
has "$out" "CORPUS lines=" "corpus summary"
out="$(python3 "$SWT/rest.py" 2>&1)"; rc=$?
[ "$rc" = 0 ] && ok || { echo "FAIL: switch/land checks: $out"; exit 1; }
has "$out" "CHECKS" "rest summary"
echo "$out" | grep -E '^CHECKS' | sed 's/^/switch+land /'
echo "$corpus_out" | grep -E '^CHECKS' | sed 's/^/corpus /' 

rm -rf "$SWT"
[ -n "${SW_OLD_STATE}" ] && export TF_STATE="$SW_OLD_STATE" || unset TF_STATE
[ -n "${SW_OLD_HOME}" ] && export HOME="$SW_OLD_HOME" || unset HOME
[ -n "${SW_OLD_TEST}" ] && export TF_TEST="$SW_OLD_TEST" || unset TF_TEST
if [ -n "${SW_STANDALONE-}" ]; then echo "v111-switch: $n checks passed"; fi
