# TierFlow 1.11 tf-ladder checks. Runs standalone (bash tests/v111-ladder.sh) or sourced by tests/v111.sh.
# Stub coach, fake clock, temp state. No network, no claude CLI.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  LD_STANDALONE=1
fi
LD="$(mktemp -d)"
LD_OLD_STATE="${TF_STATE-}"; LD_OLD_TEST="${TF_TEST-}"; LD_OLD_CMD="${TF_ARBITER_CMD-}"; LD_OLD_NOW="${TF_WATCH_NOW-}"
export TF_TEST=1
export TF_DEEP_CLAUDE=false TF_DEEP_ARBITER=false TF_DEEP_REGISTRY=false TF_DEEP_ROUTE=false TF_COORD_BIN=false
[ -f "$D/plugins/tierflow/bin/tf-ladder" ] || { echo "FAIL: tf-ladder missing"; exit 1; }
# stub coach: logs each call, sleeps LD_SLEEP s, exits LD_RC, prints LD_TEXT (default: its own arguments)
cat > "$LD/coach.sh" <<'EOF2'
#!/bin/sh
echo "$*" >> "$LD_CALLS"
[ -n "$LD_SLEEP" ] && sleep "$LD_SLEEP"
[ "${LD_RC:-0}" = 0 ] || exit "$LD_RC"
if [ -n "$LD_TEXT" ]; then printf '%s' "$LD_TEXT"; else echo "coach help for $*"; fi
EOF2
chmod +x "$LD/coach.sh"
export LD_CALLS="$LD/calls.log" TF_ARBITER_CMD="$LD/coach.sh"
cat > "$LD/t.py" <<'EOF2'
import glob, importlib.machinery, importlib.util, json, os, signal, subprocess, sys, time
n = 0
def check(cond, msg):
    global n
    if not cond:
        print("FAIL: " + msg); sys.exit(1)
    n += 1
loader = importlib.machinery.SourceFileLoader("tf_ladder", os.environ["LAD"])
spec = importlib.util.spec_from_loader("tf_ladder", loader)
L = importlib.util.module_from_spec(spec); loader.exec_module(L)
D = os.environ["LD"]
def fresh(name):
    os.environ["TF_STATE"] = os.path.join(D, name)
    os.makedirs(os.environ["TF_STATE"], exist_ok=True)
    open(os.path.join(os.environ["TF_STATE"], ".tf-test-marker"), "w").close()
    open(os.environ["LD_CALLS"], "w").close()
    return os.environ["TF_STATE"]
def calls():
    return [l for l in open(os.environ["LD_CALLS"]).read().splitlines() if l]
def wait(fn, secs=6):
    end = time.time() + secs
    while time.time() < end:
        v = fn()
        if v: return v
        time.sleep(0.05)
    return None
def reap():
    for p in glob.glob(os.environ["TF_STATE"] + "/help/*.json"):
        try: os.killpg(json.load(open(p)).get("pid"), signal.SIGKILL)
        except Exception: pass
T0 = 1000000.0

# 1. never waits for the coach
st = fresh("s1")
os.environ["LD_SLEEP"] = "5"
t = time.time()
r = L.on_loop("sidA", "k1", "loop x", False, T0)
dt = time.time() - t
check(r == "help1", "round 1 is help1: %r" % r)
check(dt < 0.2, "on_loop under 200 ms with a 5 s coach: %.3f" % dt)
check(L.deliver("k1", T0 + 1) is None, "no text while the coach runs")
check(wait(lambda: len(calls()) == 1 and "--sid sidA" in calls()[0] and "--round 1" in calls()[0]), "coach called with sid and round")
reap()

# 2. rounds: help1, help2, stop; same key answers the same
st = fresh("s2"); os.environ["LD_SLEEP"] = "0"
check(L.on_loop("s", "a", "l", False, T0) == "help1", "round 1")
check(L.on_loop("s", "a", "l", False, T0 + 1) == "help1", "same key, same round")
check(L.on_loop("s", "b", "l", False, T0 + 2) == "help2", "round 2")
check(not os.path.exists(st + "/stop/s"), "no stop yet")
check(L.on_loop("s", "c", "same loop", False, T0 + 3) == "help3", "round 3 goes to tf-ladder-deep")
sf = json.load(open(st + "/stop/s"))
check("restart with note" in sf["reason"] and sf["by"] == "ladder", "stop file says restart with note")
check(L.on_loop("s", "d", "l", False, T0 + 4) == "help4", "round 4 goes to tf-ladder-deep")

# 2b. a non-plain session id: the stop file name is tf-events safe_id (what the guard, pulse and tf-events read)
_el = importlib.machinery.SourceFileLoader("tf_events_t", os.path.join(os.path.dirname(os.environ["LAD"]), "tf-events"))
EV = importlib.util.module_from_spec(importlib.util.spec_from_loader("tf_events_t", _el)); _el.exec_module(EV)
st = fresh("s2b"); SID = "a/b c:1"
check(EV.safe_id(SID) != "a_b_c_1" and "/" not in EV.safe_id(SID), "events hashes a non-plain id")
for i, k in enumerate("abc"):
    L.on_loop(SID, k, "same loop", False, T0 + i)
check(os.path.isfile(os.path.join(st, "stop", EV.safe_id(SID))), "ladder stop file for a non-plain sid is at tf-events safe_id")
check(os.listdir(os.path.join(st, "stop")) == [EV.safe_id(SID)], "no second stop file under a private name")

# 3. each help text delivered once
st = fresh("s3"); os.environ["LD_TEXT"] = "X" * 900
check(L.on_loop("s", "a", "l", False, T0) == "help1", "r1")
tx = wait(lambda: L.deliver("a", T0 + 1))
check(tx == "X" * 600, "coach text delivered, cut to 600: %r" % (tx and len(tx)))
check(L.deliver("a", T0 + 2) is None, "round 1 text only once")
os.environ["LD_TEXT"] = "second help"
check(L.on_loop("s", "b", "l", False, T0 + 3) == "help2", "r2")
check(wait(lambda: L.deliver("b", T0 + 4)) == "second help", "round 2 text delivered")
check(L.deliver("b", T0 + 5) is None, "round 2 text only once")
check(L.deliver("nokey", T0) is None, "unknown key gives nothing")
del os.environ["LD_TEXT"]

# 4. at most 2 coaches at once
st = fresh("s4"); os.environ["LD_SLEEP"] = "4"
for s in ("p", "q", "r"):
    check(L.on_loop(s, "k" + s, "l", False, T0) == "help1", "round 1 for " + s)
time.sleep(0.5)
check(len(calls()) == 2, "only 2 coaches started: %d" % len(calls()))
check(L.deliver("kr", T0 + 1) == L.RULES[1], "third gets the rules text at once")
reap()

# 5. one coach per sid
st = fresh("s5"); os.environ["LD_SLEEP"] = "4"
check(L.on_loop("w", "k1", "l", False, T0) == "help1", "r1")
check(L.on_loop("w", "k2", "l", False, T0 + 1) == "help2", "r2 while r1 coach runs")
time.sleep(0.4)
check(len(calls()) == 1, "second coach for the same sid not started: %d" % len(calls()))
check(L.deliver("k2", T0 + 2) == L.RULES[2], "round 2 uses the rules text")
reap()
# the lock itself: four processes, same sid, same key, at once -> one round, one coach
st = fresh("s5b"); os.environ["LD_SLEEP"] = "2"
code = "import importlib.machinery as m,importlib.util as u,os;l=m.SourceFileLoader('x',os.environ['LAD']);s=u.spec_from_loader('x',l);M=u.module_from_spec(s);l.exec_module(M);print(M.on_loop('z','kk','l',False,5.0))"
ps = [subprocess.Popen([sys.executable, "-I", "-c", code], stdout=subprocess.PIPE, text=True) for _ in range(4)]
outs = [p.communicate()[0].strip() for p in ps]
check(outs == ["help1"] * 4, "parallel calls agree: %r" % outs)
time.sleep(0.4)
check(len(calls()) == 1, "parallel calls start one coach: %d" % len(calls()))
check(json.load(open(st + "/help/sid/z.json"))["round"] == 1, "one round counted")
reap()

# 6. fallback to the rules text: coach fails, prints nothing, or runs over 10 min (fake clock)
st = fresh("s6"); os.environ["LD_SLEEP"] = "0"; os.environ["LD_RC"] = "3"
L.on_loop("f", "a", "l", False, T0)
check(wait(lambda: L.deliver("a", T0 + 1)) == L.RULES[1], "failed coach -> rules text")
del os.environ["LD_RC"]; os.environ["LD_TEXT"] = "   "
L.on_loop("f", "b", "l", False, T0 + 2)
check(wait(lambda: L.deliver("b", T0 + 3)) == L.RULES[2], "empty coach output -> rules text")
del os.environ["LD_TEXT"]; os.environ["LD_SLEEP"] = "5"
st = fresh("s6b")
L.on_loop("g", "a", "l", False, T0)
check(L.deliver("a", T0 + 599) is None, "still waiting at 599 s")
check(L.deliver("a", T0 + 601) == L.RULES[1], "10 min timeout -> rules text")
check(L.deliver("a", T0 + 602) is None, "delivered once after timeout")
pid = json.load(open(st + "/help/a.json"))["pid"]
def gone():
    try:
        return os.waitpid(pid, os.WNOHANG)[0] == pid  # the killed coach is our zombie child: reaped means dead
    except ChildProcessError:
        return True
check(wait(gone, 3), "timed-out coach killed")

# 7. budget overrun stops at once
st = fresh("s7"); os.environ["LD_SLEEP"] = "0"
check(L.on_loop("h", "a", "tokens", True, T0) == "stop", "overrun stops in round 1")
check(os.path.exists(st + "/stop/h") and not calls(), "stop file written, no coach")

# 8. CLI
st = fresh("s8")
env = dict(os.environ, TF_WATCH_NOW=str(T0))
r = subprocess.run([sys.executable, "-I", os.environ["LAD"], "on-loop", "--sid", "c", "--key", "k", "--line", "x"], env=env, capture_output=True, text=True)
check(r.returncode == 0 and r.stdout.strip() == "help1", "cli on-loop: %r" % r.stdout)
r = subprocess.run([sys.executable, "-I", os.environ["LAD"], "bogus"], env=env, capture_output=True, text=True)
check(r.returncode == 6, "cli usage rc 6")
print("CHECKS %d" % n)
EOF2
out="$(LAD="$D/plugins/tierflow/bin/tf-ladder" LD="$LD" python3 -I "$LD/t.py" 2>&1)"; rc=$?
eq "$rc" "0" "ladder ($out)"
case "$out" in *"CHECKS "*) n=$((n + ${out##*CHECKS }));; *) echo "FAIL: ladder test printed no count: $out"; exit 1;; esac
pkill -f "$LD/coach.sh" 2>/dev/null || true
rm -rf "$LD"
if [ -n "$LD_OLD_STATE" ]; then export TF_STATE="$LD_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$LD_OLD_TEST" ]; then export TF_TEST="$LD_OLD_TEST"; else unset TF_TEST; fi
if [ -n "$LD_OLD_CMD" ]; then export TF_ARBITER_CMD="$LD_OLD_CMD"; else unset TF_ARBITER_CMD; fi
if [ -n "$LD_OLD_NOW" ]; then export TF_WATCH_NOW="$LD_OLD_NOW"; else unset TF_WATCH_NOW; fi
unset LD_CALLS LD_SLEEP LD_RC LD_TEXT
if [ -n "${LD_STANDALONE-}" ]; then echo "v111-ladder: $n checks passed"; fi
