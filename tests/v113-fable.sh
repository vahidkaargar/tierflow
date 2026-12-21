#!/usr/bin/env bash
# TierFlow 1.13 Fable gate checks (hooks/tf-fable.py, bin/tf-fable). Runs standalone or sourced by tests/v113.sh.
# Temp state, no network, no claude CLI (a stub stands in). Pass with an empty HOME and CI=1. Owner steps run on a real pty.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  FBC_STANDALONE=1
fi
FBC="$(mktemp -d)"
FBC_OLD_STATE="${TF_STATE-}"; FBC_OLD_HOME="${HOME-}"; FBC_OLD_TEST="${TF_TEST-}"; FBC_OLD_CD="${CLAUDECODE-}"
export TF_TEST=1 TF_STATE="$FBC/state" HOME="$FBC/home" PYTHONDONTWRITEBYTECODE=1
unset CLAUDECODE
mkdir -p "$TF_STATE" "$HOME"
: > "$TF_STATE/.tf-test-marker"
[ -f "$D/plugins/tierflow/hooks/tf-fable.py" ] && ok || { echo "FAIL: tf-fable.py missing"; exit 1; }
[ -f "$D/plugins/tierflow/bin/tf-fable" ] && ok || { echo "FAIL: tf-fable missing"; exit 1; }

cat > "$FBC/t.py" <<'PYEOF'
import glob
import json
import os
import pty
import select
import shlex
import subprocess
import sys
import time

D, W = sys.argv[1], sys.argv[2]
HOOK = os.path.join(D, "plugins/tierflow/hooks/tf-fable.py")
CLI = os.path.join(D, "plugins/tierflow/bin/tf-fable")
STATE = os.environ["TF_STATE"]
R = os.path.join(W, "repo")
COORD = os.path.join(W, "coord")
CAP = os.path.join(W, "capture.jsonl")
LEADER, WORKER = "lead-1", "work-1"
n = 0


def check(cond, msg):
    global n
    if not cond:
        print("FAIL: " + msg)
        sys.exit(1)
    n += 1


def base_env(extra=None):
    e = dict(os.environ)
    e.pop("CLAUDECODE", None)
    e.update(extra or {})
    return e


def hook(inp, env=None, raw=None, mode="pre"):
    data = raw if raw is not None else json.dumps(inp)
    p = subprocess.run([sys.executable, HOOK, mode], input=data.encode(), capture_output=True, env=base_env(env), timeout=30)
    return p.returncode, p.stdout.decode(), p.stderr.decode()


def is_deny(rc, out):
    if rc != 0 or not out:
        return False
    try:
        o = json.loads(out)
    except ValueError:
        return False
    h = o.get("hookSpecificOutput")
    return (set(o) == {"hookSpecificOutput"} and isinstance(h, dict) and h.get("hookEventName") == "PreToolUse"
            and h.get("permissionDecision") == "deny" and isinstance(h.get("permissionDecisionReason"), str)
            and h["permissionDecisionReason"] and set(h) == {"hookEventName", "permissionDecision", "permissionDecisionReason"})


def is_warn(rc, out):
    """1.21 soft: one additionalContext line, no permissionDecision."""
    try:
        h = json.loads(out)["hookSpecificOutput"]
    except Exception:
        return False
    return rc == 0 and h.get("hookEventName") == "PreToolUse" and "permissionDecision" not in h and bool(h.get("additionalContext"))


def agent(sid, model, aid=None, st="tierflow:builder", prompt="do it"):
    i = {"session_id": sid, "cwd": W, "tool_name": "Agent", "tool_input": {"description": "d", "prompt": prompt, "subagent_type": st}}
    if model is not None:
        i["tool_input"]["model"] = model
    if aid:
        i["agent_id"] = aid
    return i


def bash(sid, cmd, aid=None):
    i = {"session_id": sid, "cwd": W, "tool_name": "Bash", "tool_input": {"command": cmd}}
    if aid:
        i["agent_id"] = aid
    return i


def cli(args, env=None, inp=None):
    p = subprocess.run([sys.executable, CLI] + args, input=inp, stdin=None if inp is not None else subprocess.DEVNULL,
                       capture_output=True, env=base_env(env), timeout=60)
    return p.returncode, p.stdout.decode(), p.stderr.decode()


def pty_run(word, args, env=None):
    # macOS: a pty drops unread output once the child has exited and the slave is closed, and a master write then fails with EIO.
    # So read from the first moment (never sleep before reading), type the word once after 0.8 s, and treat EIO as end of file.
    m, s = pty.openpty()
    p = subprocess.Popen([sys.executable, CLI] + args, stdin=s, stdout=s, stderr=s, close_fds=True, env=base_env(dict({"TF_OWNER_NONCE": "right-code" if word in ("wrong", "nope") else word}, **(env or {}))))
    os.close(s)
    out = b""
    t0 = time.time()
    typed = False
    end = t0 + 15
    while time.time() < end:
        if not typed and time.time() - t0 >= 0.8:
            typed = True
            try:
                os.write(m, (word + "\n").encode())
            except OSError:
                pass   # the child already exited (a refusal before the prompt): nothing left to type into
        r, _, _ = select.select([m], [], [], 0.1)
        if not r:
            if p.poll() is not None and typed:
                break
            continue
        try:
            d = os.read(m, 4096)
        except OSError:
            break   # EIO is end of file on macOS
        if not d:
            if p.poll() is not None:
                break
            time.sleep(0.05)
            continue
        out += d
    p.wait()
    os.close(m)
    return p.returncode, out.decode("utf-8", "replace")


def events():
    out = []
    for f in sorted(glob.glob(os.path.join(STATE, "events/*.jsonl"))):
        out += [json.loads(x) for x in open(f) if x.strip()]
    return [e for e in out if e.get("event") == "tf.fable"]


def asks():
    return [e for e in events() if e.get("verdict") == "ask"]


def captures():
    try:
        return [json.loads(x) for x in open(CAP) if x.strip()]
    except OSError:
        return []


def reset_calls():
    subprocess.run(["rm", "-rf", os.path.join(STATE, "events")])
    for f in glob.glob(os.path.join(STATE, "switches", "fable-[0-9]*.json")):
        os.remove(f)
    if os.path.exists(CAP):
        os.remove(CAP)


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, "w") as f:
        f.write(text)


# --- fixtures: repo with a wallet, a model id, a stub that stands in for claude
os.makedirs(R)
write(os.path.join(R, ".tierflow/wallet/wf1.md"), "# Wallet: wf1\nGoal: ship the thing\nS1 pass\n")
write(os.path.join(R, "secret-neighbour.txt"), "NEIGHBOUR-TEXT-MUST-NOT-LEAK\n")
write(os.path.join(STATE, "models.json"), json.dumps({"mode": "duet", "tiers": {"fable": "fable-test-1"}}))
write(os.path.join(W, "stub.py"), """import json, os, sys
d = sys.stdin.read()
with open(os.environ["STUB_CAP"], "a") as f:
    f.write(json.dumps({"argv": sys.argv[1:], "stdin": d, "model": os.environ.get("TF_FABLE_MODEL"), "cwd": os.getcwd(),
                        "leak": os.environ.get("LEAK_ENV")}) + "\\n")
print("FABLE-ANSWER")
sys.exit(int(os.environ.get("STUB_RC", "0")))
""")
STUBENV = {"TF_FABLE_CMD": shlex.join([sys.executable, os.path.join(W, "stub.py")]), "STUB_CAP": CAP,
           "TF_COORD_DIR": COORD, "LEAK_ENV": "SENTINEL-ENV-VALUE"}
Q = "Which of A or B should we pick?"
EXPECT = "WALLET\n# Wallet: wf1\nGoal: ship the thing\nS1 pass\n\nQUESTION\n" + Q + "\n"


def ask(sid, extra=None, q=Q, wf="wf1"):
    env = dict(STUBENV)
    if sid:
        env["CLAUDE_CODE_SESSION_ID"] = sid
    env.update(extra or {})
    if len(q) > 1000:  # one argv word is capped near 128 KB: long questions come on stdin
        return cli(["ask", "--workflow", wf, "--question", "-", "--repo", R], env, inp=q.encode())
    return cli(["ask", "--workflow", wf, "--question", q, "--repo", R], env)


# --- 1 owner sets the leader: only on a real terminal, with the typed word
rc, out, err = cli(["leader", "set", LEADER], {"TF_FABLE_PROC": "bash"})
check(rc == 6 and "terminal" in err + out, "leader set without a terminal: rc 6 and says why")
rc, out = pty_run("leader", ["leader", "set", LEADER], {"TF_FABLE_PROC": "bash", "CLAUDECODE": "1"})
check(rc == 6 and "CLAUDECODE" in out, "leader set with CLAUDECODE refused")
rc, out = pty_run("leader", ["leader", "set", LEADER], {"TF_FABLE_PROC": "bash claude"})
check(rc == 6 and "claude" in out, "leader set under a claude parent refused")
rc, out = pty_run("nope", ["leader", "set", LEADER], {"TF_FABLE_PROC": "bash"})
check(rc == 6 and "did not match" in out, "wrong typed word refused")
rc, out, _ = cli(["leader", "show"])
check(rc == 0 and "none" in out and LEADER not in out, "no leader after refusals")
rc, out = pty_run("leader", ["leader", "set", "bad id/../x"], {"TF_FABLE_PROC": "bash"})
check(rc == 6, "bad session id refused")
rc, out = pty_run("leader", ["leader", "set", LEADER], {"TF_FABLE_PROC": "bash"})
check(rc == 0, "owner sets the leader on a pty: rc 0 (%s)" % out)
rc, out, _ = cli(["leader", "show"])
check(rc == 0 and LEADER in out, "leader show names the session")
LF = os.path.join(STATE, "switches", "fable-leader.json")
check(os.path.isfile(LF) and json.load(open(LF))["session_id"] == LEADER, "leader file lives in the guarded switches dir")
check(any(e.get("verdict") == "leader-set" for e in events()), "leader set logged as tf.fable event")

# --- 2 hook: non-fable calls are silent
for label, inp in (("Agent sonnet", agent(WORKER, "sonnet")), ("Agent no model", agent(WORKER, None)),
                   ("Bash ls", bash(WORKER, "ls -la")),
                   ("Agent prompt mentions nothing", agent(WORKER, "opus", prompt="plain"))):
    rc, out, err = hook(inp)
    check(rc == 0 and out == "", label + ": silent")
rc, out, _ = hook(None, raw="not json at all")
check(rc == 0 and out == "", "bad stdin without the keyword: silent")
rc, out, _ = hook(agent(WORKER, "fable"), mode="bogus")
check(rc == 0 and out == "", "unknown mode: silent")
rc, out, _ = hook(None, raw="")
check(rc == 0 and out == "", "empty stdin: silent")

# --- 3 hook: Fable calls are denied (never allowed, never rewritten)
seen = []
for label, inp in (
        ("Agent fable from a non-leader", agent(WORKER, "fable")),
        ("Agent FABLE upper case", agent(WORKER, "FABLE")),
        ("Agent versioned fable id", agent(WORKER, "claude-fable-9")),
        ("Agent fable subagent_type", agent(WORKER, None, st="fable")),
        ("Agent fable from the leader's own thread", agent(LEADER, "fable")),
        ("Agent fable from a subagent of the leader", agent(LEADER, "fable", aid="sub-1")),
        ("Task fable", {"session_id": WORKER, "cwd": W, "tool_name": "Task", "tool_input": {"prompt": "p", "model": "fable"}}),
        ("Bash claude -p --model fable (worker)", bash(WORKER, "claude -p --model fable 'hello'")),
        ("Bash claude --model=fable (leader)", bash(LEADER, "claude -p --model=fable hi")),
        ("Bash env model fable", bash(WORKER, "ANTHROPIC_MODEL=fable claude -p hi")),
        ("Bash chained claude fable", bash(WORKER, "cd /tmp && claude -p -m fable-2 x | cat")),
        ("tf-fable ask from a non-leader", bash(WORKER, "tf-fable ask --workflow wf1 --question q")),
        ("tf-fable ask by path from a non-leader", bash(WORKER, "python3 /x/bin/tf-fable ask --workflow wf1 --question q")),
        ("tf-fable ask from a subagent of the leader", bash(LEADER, "tf-fable ask --workflow wf1 --question q", aid="sub-1")),
        ("tf-fable ask with no session id", {"cwd": W, "tool_name": "Bash", "tool_input": {"command": "tf-fable ask --workflow w --question q"}})):
    rc, out, err = hook(inp)
    check(is_warn(rc, out), label + ": soft warning (rc %s out %r)" % (rc, out[:120]))
    seen.append(out)
check(all("updatedInput" not in o and '"allow"' not in o and '"ask"' not in o for o in seen), "no deny output allows, asks or rewrites input")
check(len([e for e in events() if e.get("verdict") == "warn"]) >= 1, "soft warnings logged as tf.fable warn events")

# --- 4 hook: the leader's own tf-fable ask passes through silent; look-alikes are not Fable calls
for label, inp in (
        ("leader tf-fable ask", bash(LEADER, "tf-fable ask --workflow wf1 --question 'q'")),
        ("worker tf-fable request", bash(WORKER, "tf-fable request --workflow wf1 --question q")),
        ("worker tf-fable leader show", bash(WORKER, "tf-fable leader show")),
        ("run the fable test", bash(WORKER, "bash tests/v113-fable.sh")),
        ("diff the hook", bash(WORKER, "git diff -- plugins/tierflow/hooks/tf-fable.py")),
        ("echo fable", bash(WORKER, "echo fable is a word")),
        ("agent prompt mentions fable", agent(WORKER, "sonnet", prompt="do not call fable")),
        ("other tool", {"session_id": WORKER, "cwd": W, "tool_name": "Read", "tool_input": {"file_path": "/x/fable.txt"}})):
    rc, out, _ = hook(inp)
    check(rc == 0 and out == "", label + ": silent (%r)" % out[:100])

# --- 5 hook fails closed after a keyword match
rc, out, _ = hook(None, raw='{"tool_name": "Bash", "tool_input": {"command": "claude --model fable" ')
check(is_warn(rc, out), "broken JSON with the keyword: warns (no hard word)")
rc, out, _ = hook(None, raw='["fable"]')
check(is_warn(rc, out), "JSON that is not an object, with the keyword: warns")
rc, out, _ = hook({"tool_name": "Bash", "session_id": WORKER, "tool_input": {"command": 7, "x": "fable"}})
check(is_warn(rc, out), "command that is not text, with the keyword: warns")
rc, out, _ = hook({"tool_name": "Agent", "session_id": WORKER, "tool_input": "fable"})
check(is_warn(rc, out), "Agent input that is not an object, with the keyword: warns")
rc, out, _ = hook(bash(LEADER, "tf-fable ask --workflow wf1 --question q"), {"TF_FABLE_CRASH": "1"})
check(is_warn(rc, out), "crash seam after the keyword match: warns, rc 0")
rc, out, _ = hook(bash(LEADER, "ls"), {"TF_FABLE_CRASH": "1"})
check(rc == 0 and out == "", "crash seam never fires without the keyword")
rc, out, _ = hook(bash(LEADER, "tf-fable ask --workflow wf1 --question q"), {"TF_FABLE_CRASH": "1", "TF_TEST": ""})
check(rc == 0 and out == "", "crash seam is ignored without TF_TEST=1 (leader ask passes)")
good = open(LF).read()
write(LF, "{broken")
rc, out, _ = hook(bash(LEADER, "tf-fable ask --workflow wf1 --question q"))
check(is_warn(rc, out), "corrupt leader file: warns")
write(LF, json.dumps({"session_id": ""}))
rc, out, _ = hook(bash("", "tf-fable ask --workflow wf1 --question q"))
check(is_warn(rc, out), "empty leader and empty session never match: warns")
os.remove(LF)
rc, out, _ = hook(bash(LEADER, "tf-fable ask --workflow wf1 --question q"))
check(is_warn(rc, out), "no leader file: nobody is leader, warns")
write(LF, good)
rc, out, _ = hook(bash(LEADER, "tf-fable ask --workflow wf1 --question q"))
check(rc == 0 and out == "", "leader file restored: leader ask passes silent")
src = open(HOOK).read()
check('"allow"' not in src and "'allow'" not in src and "updatedInput" not in src, "hook source never names allow or updatedInput")

# --- 6 speed: non-fable calls (hook time minus bare interpreter start-up)
def avg(argv, inp, k=20):
    data = json.dumps(inp).encode()
    t = time.perf_counter()
    for _ in range(k):
        subprocess.run(argv, input=data, capture_output=True, env=base_env(), timeout=30)
    return (time.perf_counter() - t) / k * 1000


# The baseline imports json too: an Agent call is parsed, and where the stdlib has no cached bytecode (macOS system python with
# PYTHONDONTWRITEBYTECODE=1) `import json` alone costs ~30 ms. That is the interpreter, not the hook.
bare = avg([sys.executable, "-c", "import json"], {})
for label, inp in (("Agent", agent(WORKER, "sonnet", prompt="x" * 20000)), ("Bash", bash(WORKER, "ls -la /tmp"))):
    h = avg([sys.executable, HOOK, "pre"], inp)
    check(h - bare < 20, "%s: hook %.1f ms vs bare python+json %.1f ms (limit +20)" % (label, h, bare))

# --- 7 ask: non-leaders get rc 6 and a lead for the leader, no model call
reset_calls()
rc, out, err = ask(WORKER)
check(rc == 6, "ask from a non-leader: rc 6 (got %s %s)" % (rc, err))
check(captures() == [] and asks() == [], "non-leader: no model call, nothing counted")
db = json.load(open(os.path.join(COORD, "leads.json")))
lead = list(db["leads"].values())[0]
check(len(db["leads"]) == 1 and lead["kind"] == "fable" and lead["state"] == "open", "non-leader ask queued one open lead of kind fable")
rc, out, err = ask(None)
check(rc == 6 and captures() == [], "ask with no session id: rc 6, no call")
rc, out, err = cli(["request", "--workflow", "wf1", "--question", "Please ask fable about B"], {"TF_COORD_DIR": COORD, "CLAUDE_CODE_SESSION_ID": WORKER})
check(rc == 0 and captures() == [] and asks() == [], "request queues a lead, makes no call")

# --- 8 ask: the leader's call sends only wallet + question
rc, out, err = ask(LEADER)
check(rc == 0 and "FABLE-ANSWER" in out, "leader ask: rc 0 and the answer printed (rc %s %s)" % (rc, err))
c = captures()
check(len(c) == 1 and c[0]["stdin"] == EXPECT, "prompt on stdin is exactly wallet + question")
check(c[0]["argv"] == [] and Q not in " ".join(c[0]["argv"]), "prompt never goes through argv")
check("NEIGHBOUR-TEXT-MUST-NOT-LEAK" not in c[0]["stdin"] and "SENTINEL-ENV-VALUE" not in c[0]["stdin"], "no other repo or env text in the prompt")
check(c[0]["model"] == "fable-test-1", "model id comes from models.json")
check(os.path.realpath(c[0]["cwd"]) != os.path.realpath(R), "call runs outside the repo checkout")
check(len(asks()) == 1 and asks()[0]["session_id"] == LEADER and asks()[0]["tokens_in"] == -(-len(EXPECT) // 4), "one counted tf.fable ask event with token estimate")

# --- 9 limits: 3 calls a day, 40k tokens a call
rc, out, err = ask(LEADER)
check(rc == 0, "2nd call ok")
rc, out, err = ask(LEADER)
check(rc == 0, "3rd call ok")
rc, out, err = ask(LEADER)
check(rc == 11 and len(captures()) == 3 and len(asks()) == 3, "4th call in a day: rc 11, no model call")
rc, out, err = cli(["status"], {})
check(rc == 0 and "3" in out, "status shows the calls used today")
# F3: the count lives in two places; removing one file does not reset the day
tr = glob.glob(os.path.join(STATE, "switches", "fable-[0-9]*.json"))
check(len(tr) == 1 and json.load(open(tr[0])) == {"n": 3}, "the count is also kept in switches/fable-<date>.json: %r" % tr)
os.remove(tr[0])
rc, out, err = ask(LEADER)
check(rc == 11 and len(captures()) == 3, "F3: trail file removed, events kept: still rc 11")
json.dump({"n": 3}, open(tr[0], "w"))
subprocess.run(["rm", "-rf", os.path.join(STATE, "events")])
rc, out, err = ask(LEADER)
check(rc == 11 and len(captures()) == 3, "F3: events removed (the python glob + os.remove route), trail kept: still rc 11")
rc, out, err = cli(["status"], {})
check(rc == 0 and "3" in out, "F3: status still shows 3 used")
reset_calls()
rc, out, err = ask(LEADER, q="x" * (40000 * 4))
check(rc == 6 and captures() == [] and asks() == [], "over 40k tokens: refused, nothing counted")
rc, out, err = ask(LEADER, q="x" * (39000 * 4))
check(rc == 0 and len(asks()) == 1, "just under the token limit passes")
reset_calls()
rc, out, err = ask(LEADER, extra={"STUB_RC": "3"})
check(rc == 8 and len(asks()) == 1, "failed model call: rc 8, still counted")
reset_calls()
procs = [subprocess.Popen([sys.executable, CLI, "ask", "--workflow", "wf1", "--question", Q, "--repo", R], stdin=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=base_env(dict(STUBENV, CLAUDE_CODE_SESSION_ID=LEADER)))
         for _ in range(8)]
rcs = sorted(p.wait() for p in procs)
for p in procs:
    p.stdout.close()
    p.stderr.close()
check(rcs == [0, 0, 0, 11, 11, 11, 11, 11] and len(asks()) == 3 and len(captures()) == 3, "8 parallel asks: exactly 3 run, 5 get rc 11 (%s)" % rcs)

# --- 10 refusals that need no model
reset_calls()
rc, out, err = ask(LEADER, wf="nowallet")
check(rc == 6 and captures() == [] and asks() == [], "missing wallet: rc 6, nothing counted")
rc, out, err = ask(LEADER, wf="../wf1")
check(rc == 6 and captures() == [], "workflow name with a path: rc 6")
save = open(os.path.join(STATE, "models.json")).read()
write(os.path.join(STATE, "models.json"), json.dumps({"mode": "duet"}))
rc, out, err = ask(LEADER)
check(rc == 6 and captures() == [] and asks() == [], "no fable id in models.json: rc 6")
write(os.path.join(STATE, "models.json"), json.dumps({"tiers": {"fable": "opus-4"}}))
rc, out, err = ask(LEADER)
check(rc == 6 and captures() == [], "an id without the word fable is refused (the gate would go blind)")
write(os.path.join(STATE, "models.json"), save)
rc, out, err = ask(LEADER, extra={"TF_TEST": "", "PATH": os.path.join(W, "emptybin")})
check(rc == 8 and captures() == [], "TF_FABLE_CMD is ignored without TF_TEST=1 (real claude not found: rc 8)")
reset_calls()
rc, out, err = cli(["leader", "set", LEADER], {"TF_TEST": "", "TF_FABLE_PROC": "bash"})
check(rc == 6, "leader set refuses again without a terminal")

# --- 11 no network code in the new files
bad = ["bi" + "nd(", "lis" + "ten(", "socket" + "server", "http." + "server"]
for f in (HOOK, CLI, os.path.join(D, "tests/v113-fable.sh")):
    txt = open(f).read()
    check(not any(b in txt for b in bad), "no server-socket code in " + os.path.basename(f))

print("CHECKS %d" % n)
PYEOF

mkdir -p "$FBC/emptybin"
rc=0; out="$(python3 "$FBC/t.py" "$D" "$FBC" 2>&1)" || rc=$?
case "$out" in *"CHECKS "*) cnt="${out##*CHECKS }"; cnt="${cnt%%[!0-9]*}";; *) cnt=0;; esac
if [ "$rc" != 0 ]; then echo "$out"; fi
eq "$rc" "0" "fable gate driver"
i=0; while [ "$i" -lt "${cnt:-0}" ]; do ok; i=$((i+1)); done

if [ -n "${FBC_STANDALONE-}" ]; then
  export TF_STATE="$FBC_OLD_STATE" HOME="$FBC_OLD_HOME" TF_TEST="$FBC_OLD_TEST"
  [ -n "$FBC_OLD_CD" ] && export CLAUDECODE="$FBC_OLD_CD"
  rm -rf "$FBC"
  echo "v113-fable: $n checks passed"
else
  export TF_STATE="$FBC_OLD_STATE" HOME="$FBC_OLD_HOME" TF_TEST="$FBC_OLD_TEST"
  [ -n "$FBC_OLD_CD" ] && export CLAUDECODE="$FBC_OLD_CD"
  rm -rf "$FBC"
fi
