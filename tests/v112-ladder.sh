# TierFlow 1.12 tf-ladder-deep checks (help rounds 3 and 4). Runs standalone (bash tests/v112-ladder.sh) or sourced by tests/v112.sh.
# Stub claude, arbiter, registry, route and coord; fake clock; temp state. No network, no claude CLI, empty HOME.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  DP_STANDALONE=1
fi
DP="$(mktemp -d)"
DP_OLD_STATE="${TF_STATE-}"; DP_OLD_TEST="${TF_TEST-}"; DP_OLD_HOME="${HOME-}"; DP_OLD_PATH="${PATH-}"
DP_OLD_SEAMS="${TF_DEEP_CLAUDE-}|${TF_DEEP_ARBITER-}|${TF_DEEP_REGISTRY-}|${TF_DEEP_ROUTE-}|${TF_COORD_BIN-}|${TF_ARBITER_CMD-}|${TF_VOICE_CLAUDE-}"
export TF_TEST=1 HOME="$DP/home"
mkdir -p "$DP/home" "$DP/bin" "$DP/prompts"
[ -f "$D/plugins/tierflow/bin/tf-ladder-deep" ] || { echo "FAIL: tf-ladder-deep missing"; exit 1; }
[ -f "$D/plugins/tierflow/bin/tf-ladder" ] || { echo "FAIL: tf-ladder missing"; exit 1; }
# stubs: every one logs its argv, one argument per line, after a --CALL marker
cat > "$DP/claude.sh" <<'EOF2'
#!/bin/sh
{ echo "--CALL"; for a in "$@"; do echo "$a"; done; } >> "$DP_CLAUDE_LOG"
model=""; prev=""
for a in "$@"; do [ "$prev" = "--model" ] && model="$a"; prev="$a"; done
cat > "$DP/prompts/$model.$$"
[ -n "$DP_SLEEP" ] && sleep "$DP_SLEEP"
case "$model" in
  opus) [ "${DP_OPUS_RC:-0}" = 0 ] || exit "$DP_OPUS_RC"; echo "OPUSMARK try a different approach: bisect the parser";;
  sonnet) [ "${DP_SON_RC:-0}" = 0 ] || exit "$DP_SON_RC"; echo "SONMARK the fix hides the real fault";;
  *) echo "OTHER $model";;
esac
EOF2
cat > "$DP/arb.sh" <<'EOF2'
#!/bin/sh
{ echo "--CALL"; for a in "$@"; do echo "$a"; done; } >> "$DP_ARB_LOG"
[ -n "$DP_ARB_SLEEP" ] && sleep "$DP_ARB_SLEEP"
echo '{"id":"A1","verdict":"needs work","wrong":"w","why":"y","fix":"SETTLEFIX use the reviewer side","confidence":0.9,"mindset":"judge","by":"model","chosen":"Reviewer side"}'
exit "${DP_ARB_RC:-4}"
EOF2
cat > "$DP/reg.sh" <<'EOF2'
#!/bin/sh
{ echo "--CALL"; for a in "$@"; do echo "$a"; done; } >> "$DP_REG_LOG"
printf 'helper-agent\t/plugin/agents/helper.md\texact\n'
EOF2
cat > "$DP/route.sh" <<'EOF2'
#!/bin/sh
{ echo "--CALL"; for a in "$@"; do echo "$a"; done; } >> "$DP_ROUTE_LOG"
echo '1 tier=deep role=tierflow:leader effort=high model=opus kind=impl place=local why=x src=rules reason="default"'
EOF2
cat > "$DP/coord.sh" <<'EOF2'
#!/bin/sh
{ echo "--CALL"; for a in "$@"; do printf '%s' "$a" | tr '\n' '~'; echo; done; } >> "$DP_COORD_LOG"
echo L7
EOF2
cat > "$DP/voice.sh" <<'EOF2'
#!/bin/sh
echo "--CALL" >> "$DP_VOICE_LOG"
echo "Nothing needed from you."
EOF2
cat > "$DP/coach.sh" <<'EOF2'
#!/bin/sh
[ -n "$DP_SLEEP" ] && sleep "$DP_SLEEP"
echo "coach help"
EOF2
# a fake claude on PATH: it must run only when the seam is off
cat > "$DP/bin/claude" <<'EOF2'
#!/bin/sh
{ echo "--CALL"; for a in "$@"; do echo "$a"; done; } >> "$DP_FAKE_LOG"
cat >/dev/null
echo REALCLAUDE
EOF2
chmod +x "$DP"/*.sh "$DP/bin/claude"
export DP DP_CLAUDE_LOG="$DP/claude.log" DP_ARB_LOG="$DP/arb.log" DP_REG_LOG="$DP/reg.log" DP_ROUTE_LOG="$DP/route.log" \
  DP_COORD_LOG="$DP/coord.log" DP_VOICE_LOG="$DP/voice.log" DP_FAKE_LOG="$DP/fake.log"
export TF_DEEP_CLAUDE="$DP/claude.sh" TF_DEEP_ARBITER="$DP/arb.sh" TF_DEEP_REGISTRY="$DP/reg.sh" TF_DEEP_ROUTE="$DP/route.sh" \
  TF_COORD_BIN="$DP/coord.sh" TF_ARBITER_CMD="$DP/coach.sh" TF_VOICE_CLAUDE="$DP/voice.sh"
export PATH="$DP/bin:$PATH"
# a small git repo: round 4 reads its diff
mkdir -p "$DP/repo"
( cd "$DP/repo" && git init -q . && echo one > f.txt && git add f.txt && git -c user.name=t -c user.email=t@t commit -q -m init && echo two >> f.txt ) >/dev/null 2>&1
cat > "$DP/t.py" <<'EOF2'
import glob, importlib.machinery, importlib.util, json, os, re, signal, subprocess, sys, time
n = 0
def check(cond, msg):
    global n
    if not cond:
        print("FAIL: " + msg); sys.exit(1)
    n += 1
def load(name, path):
    loader = importlib.machinery.SourceFileLoader(name, path)
    spec = importlib.util.spec_from_loader(name, loader)
    m = importlib.util.module_from_spec(spec); loader.exec_module(m)
    return m
M = load("tf_ladder_deep", os.environ["LDP"])
D = os.environ["DP"]
LOGS = {k: os.environ[v] for k, v in (("cl", "DP_CLAUDE_LOG"), ("ar", "DP_ARB_LOG"), ("rg", "DP_REG_LOG"), ("rt", "DP_ROUTE_LOG"),
                                       ("co", "DP_COORD_LOG"), ("vo", "DP_VOICE_LOG"), ("fk", "DP_FAKE_LOG"))}
for k in ("DP_SLEEP", "DP_OPUS_RC", "DP_SON_RC", "DP_ARB_RC", "DP_ARB_SLEEP"):
    os.environ.pop(k, None)
os.chdir(D + "/repo")
def fresh(name):
    os.environ["TF_STATE"] = os.path.join(D, name)
    os.makedirs(os.environ["TF_STATE"], exist_ok=True)
    open(os.path.join(os.environ["TF_STATE"], ".tf-test-marker"), "w").close()  # test seams are gated on this marker
    for p in LOGS.values():
        open(p, "w").close()
    return os.environ["TF_STATE"]
def calls(k):
    out, cur = [], None
    for l in open(LOGS[k]).read().split("\n"):
        if l == "--CALL":
            cur = []; out.append(cur)
        elif cur is not None and (l or True):
            cur.append(l)
    return [c[:-1] if c and c[-1] == "" else c for c in out]
def wait(fn, secs=8):
    end = time.time() + secs
    while time.time() < end:
        v = fn()
        if v: return v
        time.sleep(0.05)
    return None
def reap():
    for p in glob.glob(os.environ["TF_STATE"] + "/help/deep/*.json") + glob.glob(os.environ["TF_STATE"] + "/help/*.json"):
        try: os.killpg(json.load(open(p)).get("pid"), signal.SIGKILL)
        except Exception: pass
def seed_event(sid, err, ts):
    d = os.environ["TF_STATE"] + "/events"
    os.makedirs(d, exist_ok=True)
    day = time.strftime("%Y-%m-%d", time.localtime(ts))
    with open(d + "/" + day + ".jsonl", "a") as f:
        f.write(json.dumps({"ts": ts, "v": 1, "event": "tf.guard", "session_id": sid, "status": "error", "error": err}) + "\n")
def item(key):
    return json.load(open(os.environ["TF_STATE"] + "/help/deep/" + key + ".json"))
def stop_reason(sid):
    return json.load(open(os.environ["TF_STATE"] + "/stop/" + sid))["reason"]
T0 = 1000000.0
FLAGS = ["-p", "--model", "--output-format", "text", "--tools", "", "--no-session-persistence", "--setting-sources", "project",
         "--exclude-dynamic-system-prompt-sections"]

# 1. never waits; round 3 is help3; stop file says restart with note
st = fresh("s1")
os.environ["DP_SLEEP"] = "3"
t = time.time()
r = M.on_loop("S1", "k3", "loop in parser", False, T0)
dt = time.time() - t
check(r == "help3", "round 3 is help3: %r" % r)
check(dt < 0.2, "on_loop under 200 ms with a 3 s model: %.3f" % dt)
check(M.deliver("k3", T0 + 1) is None, "no text while the worker runs")
check("restart with note" in stop_reason("S1"), "stop file reason: %r" % stop_reason("S1"))
reap()
del os.environ["DP_SLEEP"]

# 2. round 3 hand-off: helper, fresh worker one tier up, opus approach; note small, masked, no model text
st = fresh("s2")
seed_event("S1", "ERRMARK boom at parser ghp_abcdefghijklmnop12", T0 - 5)
seed_event("OTHER", "WRONGSID other error", T0 - 4)
line = "loop in parser ghp_secrettoken123456 " + "x" * 800
check(M.on_loop("S1", "k3", line, False, T0) == "help3", "r3")
tx = wait(lambda: M.deliver("k3", T0 + 1))
check(tx is not None, "round 3 text delivered")
check("helper-agent" in tx and "/plugin/agents/helper.md" in tx, "registry helper in hand-off")
check("model=opus" in tx, "route result in hand-off")
check("OPUSMARK" in tx, "opus approach in hand-off")
check(len(tx) <= 1500, "hand-off length %d" % len(tx))
check(M.deliver("k3", T0 + 2) is None, "delivered once")
rt = calls("rt"); check(len(rt) == 1 and rt[0][:2] == ["--fails", "1"], "route with --fails 1: %r" % rt)
rg = calls("rg"); check(len(rg) == 1 and rg[0][0] == "find", "registry find once: %r" % rg)
cl = calls("cl"); check(len(cl) == 1, "one model call in round 3: %d" % len(cl))
for f in FLAGS:
    check(f in cl[0], "claude flag " + f)
check(cl[0][cl[0].index("--model") + 1] == "opus", "round 3 uses opus")
check(cl[0][cl[0].index("--tools") + 1] == "", "--tools is followed by an empty argument")
check(calls("ar") == [], "round 3 never calls the arbiter")
it = item("k3"); note = it["note"]
check(len(note) <= 400, "note <= 400: %d" % len(note))
check("ERRMARK" in note and "loop in parser" in note, "note has guard line and last error: %r" % note)
check("WRONGSID" not in note, "last error comes from this sid only")
check("OPUSMARK" not in note and "SONMARK" not in note, "no model text in the note")
check("ghp_secret" not in note and "ghp_abcdef" not in note and "ghp_secret" not in tx and "ghp_abcdef" not in tx, "secrets masked")
pr = open(glob.glob(D + "/prompts/opus.*")[0]).read()
check("DATA" in pr and "ghp_secret" not in pr, "opus prompt fenced and masked")
check(not os.path.exists(LOGS["fk"]) or open(LOGS["fk"]).read() == "", "real claude never ran")
for p in glob.glob(D + "/prompts/*"): os.unlink(p)

# 3. round 4: one sonnet call, one settle with two options, never coach, never a worker start
st = fresh("s3")
check(M.on_loop("S2", "a", "l", False, T0) == "help3", "r3")
check(wait(lambda: M.deliver("a", T0 + 1)), "r3 text")
check(M.on_loop("S2", "b", "loop two", False, T0 + 2) == "help4", "r4")
t4 = wait(lambda: M.deliver("b", T0 + 3))
check(t4 is not None and "SETTLEFIX" in t4, "settle result in the hand-off: %r" % t4)
models = [c[c.index("--model") + 1] for c in calls("cl")]
check(models == ["opus", "sonnet"], "one opus then one sonnet: %r" % models)
son = [c for c in calls("cl") if "sonnet" in c][0]
for f in FLAGS:
    check(f in son, "sonnet flag " + f)
ar = calls("ar")
check(len(ar) == 1 and ar[0][0] == "settle", "one settle call: %r" % ar)
check(ar[0].count("--option") == 2, "two sides as options")
check(not any(a in ("coach", "start", "launch", "spawn") for c in ar for a in c), "no coach, no worker start")
check(any("SONMARK" in a for a in ar[0]), "reviewer side is an option")
check(not any("OPUSMARK" in a for a in ar[0]), "round 3 model text not an option")
sp = open(glob.glob(D + "/prompts/sonnet.*")[0]).read()
check("+two" in sp and "OPUSMARK" not in sp, "sonnet prompt has the masked diff")
check(M.deliver("b", T0 + 4) is None, "r4 once")

# 3b. sonnet fails: settle is not called
st = fresh("s3b"); os.environ["DP_SON_RC"] = "3"
M.on_loop("S2", "a", "l", False, T0); wait(lambda: M.deliver("a", T0 + 1))
check(M.on_loop("S2", "b", "l", False, T0 + 2) == "help4", "r4 again")
t4 = wait(lambda: M.deliver("b", T0 + 3))
check(t4 is not None and "SETTLEFIX" not in t4, "no settle text when the review side failed: %r" % t4)
check(calls("ar") == [], "settle not called without a review side")
del os.environ["DP_SON_RC"]

# 4. still stuck: exactly one lead; owner item only with a pending switch item
st = fresh("s4")
os.makedirs(st + "/switches/pending")
json.dump({"id": "p0", "status": "approved"}, open(st + "/switches/pending/p0.json", "w"))
for k in ("a", "b"):
    M.on_loop("S3", k, "l " + k, False, T0)
    wait(lambda: M.deliver(k, T0 + 1))
check(M.on_loop("S3", "c", "loop three", False, T0 + 2) == "leader", "third new key goes to the leader")
co = calls("co")
check(len(co) == 1 and co[0][0] == "lead", "one lead: %r" % co)
c = co[0]
check(re.match(r"^[a-z][a-z0-9-]{0,23}$", c[c.index("--kind") + 1]), "kind valid")
check(len([x for x in c[c.index("--ctx") + 1].split("~") if x.strip()]) <= 2, "ctx at most two lines")
opts = [c[i + 1] for i, a in enumerate(c) if a == "--opt"]
check(1 <= len(opts) <= 4 and all(len(o) <= 60 for o in opts), "opts valid: %r" % opts)
check("--detail" in c and "help/deep" in c[c.index("--detail") + 1], "detail has history pointers")
check(M.on_loop("S3", "c", "loop three", False, T0 + 3) == "leader", "same key, same answer")
check(M.on_loop("S3", "d", "loop four", False, T0 + 4) == "stop", "later key stops")
check(len(calls("co")) == 1, "never a second lead")
check(not glob.glob(st + "/help/deep/needs/*"), "no owner item without a pending switch item")
st = fresh("s4b")
os.makedirs(st + "/switches/pending")
json.dump({"id": "p1", "status": "pending", "switch": "push"}, open(st + "/switches/pending/p1.json", "w"))
for k in ("a", "b"):
    M.on_loop("S4", k, "l " + k, False, T0)
    wait(lambda: M.deliver(k, T0 + 1))
check(M.on_loop("S4", "c", "loop three", False, T0 + 2) == "leader", "leader")
nf = glob.glob(st + "/help/deep/needs/*.json")
check(len(nf) == 1, "one owner item with a pending switch item: %r" % nf)
nd = json.load(open(nf[0]))
check(0 < len(nd["text"].split()) <= 60 and "p1" not in nd["text"], "owner text short and plain: %r" % nd["text"])
check(open(LOGS["vo"]).read() == "", "owner text passed the voice check without a rewrite")

# 5. budget overrun stops at once, also mid-round 4
st = fresh("s5")
check(M.on_loop("S5", "k", "tokens", True, T0) == "stop", "overrun stops")
check("Token budget" in stop_reason("S5"), "stop reason names the budget")
check(calls("cl") == [] and calls("ar") == [] and calls("rg") == [] and calls("co") == [], "no call on overrun")
st = fresh("s5b")
M.on_loop("S6", "a", "l", False, T0); wait(lambda: M.deliver("a", T0 + 1))
os.environ["DP_SLEEP"] = "2"
check(M.on_loop("S6", "b", "l2", False, T0 + 2) == "help4", "r4 running")
check(wait(lambda: len(calls("cl")) == 2), "sonnet started")
check(M.on_loop("S6", "x", "tokens", True, T0 + 3) == "stop", "overrun mid round 4")
time.sleep(2.6)
check(calls("ar") == [], "settle never fires after the overrun")
check(item("b")["status"] == "stopped" and M.deliver("b", T0 + 4) is None, "job stopped, nothing delivered")
del os.environ["DP_SLEEP"]

# 6. at most 2 detached calls; one per sid; the lock holds across processes
st = fresh("s6"); os.environ["DP_SLEEP"] = "3"
for s in ("p", "q", "r"):
    check(M.on_loop(s, "k" + s, "stuck " + s, False, T0) == "help3", "round for " + s)
time.sleep(0.9)
check(len(calls("cl")) == 2, "only 2 model calls started: %d" % len(calls("cl")))
tr = M.deliver("kr", T0 + 1)
check(tr and "restart with note" in tr and "OPUSMARK" not in tr, "third gets the note text at once: %r" % tr)
check(M.on_loop("p", "k2", "again", False, T0 + 2) == "help4", "same sid, next key")
tk = M.deliver("k2", T0 + 3)
check(tk and "SONMARK" not in tk, "second job for a busy sid not started")
time.sleep(0.4)
check(len(calls("cl")) == 2, "still 2 model calls")
reap()
st = fresh("s6b"); os.environ["DP_SLEEP"] = "2"
code = "import importlib.machinery as m,importlib.util as u,os;l=m.SourceFileLoader('x',os.environ['LDP']);s=u.spec_from_loader('x',l);M=u.module_from_spec(s);l.exec_module(M);print(M.on_loop('z','kk','l',False,5.0))"
ps = [subprocess.Popen([sys.executable, "-I", "-c", code], stdout=subprocess.PIPE, text=True) for _ in range(4)]
outs = [p.communicate()[0].strip() for p in ps]
check(outs == ["help3"] * 4, "parallel calls agree: %r" % outs)
time.sleep(0.6)
check(len(calls("rg")) == 1, "one worker for four callers: %d" % len(calls("rg")))
reap()
del os.environ["DP_SLEEP"]

# 7. runs beside the real tf-ladder: its items stay intact, the cap of 2 counts both
st = fresh("s7"); os.environ["DP_SLEEP"] = "3"
Lad = load("tf_ladder", os.environ["LADDER"])
check(Lad.on_loop("lx", "kl", "l", False, T0) == "help1", "ladder round 1 running")
check(M.on_loop("d1", "kd1", "stuck", False, T0) == "help3", "deep one")
check(M.on_loop("d2", "kd2", "stuck", False, T0) == "help3", "deep two")
time.sleep(0.8)
check(len(calls("rg")) == 1, "deep two did not start (ladder coach + deep one = 2): %d" % len(calls("rg")))
check("restart with note" in (M.deliver("kd2", T0 + 1) or ""), "deep two got the note text")
list(Lad._items(T0 + 2))
check(item("kd1")["status"] == "running", "ladder harvest left the deep item alone")
check(json.load(open(st + "/help/kl.json"))["round"] == 1, "ladder item intact")
reap()
del os.environ["DP_SLEEP"]

# 8. 15 min timeout: kill, note text
st = fresh("s8"); os.environ["DP_SLEEP"] = "5"
M.on_loop("t", "kt", "slow", False, T0)
check(M.deliver("kt", T0 + 899) is None, "waiting at 899 s")
tt = M.deliver("kt", T0 + 901)
check(tt and "restart with note" in tt, "timeout gives the note text")
pid = item("kt")["pid"]
def gone():
    try: return os.waitpid(pid, os.WNOHANG)[0] == pid
    except ChildProcessError: return True
def dead():
    try: os.killpg(pid, 0); return False
    except OSError: return True
check(wait(lambda: gone() or dead(), 3), "timed-out worker killed")
del os.environ["DP_SLEEP"]

# 9. the claude seam is for tests only; the real call has the same flags
st = fresh("s9")
os.environ["TF_TEST"] = "0"
out = M.ask("hello", "opus")
os.environ["TF_TEST"] = "1"
check(out and "REALCLAUDE" in out, "without TF_TEST the seam is ignored: %r" % out)
check(calls("cl") == [], "stub not called")
fk = calls("fk"); check(len(fk) == 1, "real claude ran once")
for f in FLAGS:
    check(f in fk[0], "real flag " + f)
check(fk[0][fk[0].index("--tools") + 1] == "", "real --tools empty")

# 10. CLI
st = fresh("s10")
env = dict(os.environ)
r = subprocess.run([sys.executable, "-I", os.environ["LDP"], "on-loop", "--sid", "c", "--key", "kc", "--line", "x", "--now", str(T0)], env=env, capture_output=True, text=True)
check(r.returncode == 0 and r.stdout.strip() == "help3", "cli on-loop: %r %r" % (r.stdout, r.stderr))
def cli_deliver():
    x = subprocess.run([sys.executable, "-I", os.environ["LDP"], "deliver", "kc"], env=env, capture_output=True, text=True)
    return x.stdout.strip() if x.returncode == 0 and x.stdout.strip() else None
check(wait(cli_deliver) is not None, "cli deliver prints the text")
r = subprocess.run([sys.executable, "-I", os.environ["LDP"], "on-loop", "--sid", "c2", "--key", "kc2", "--over"], env=env, capture_output=True, text=True)
check(r.stdout.strip() == "stop", "cli --over stops")
r = subprocess.run([sys.executable, "-I", os.environ["LDP"], "bogus"], env=env, capture_output=True, text=True)
check(r.returncode == 6, "cli usage rc 6")
print("CHECKS %d" % n)
EOF2
out="$(LDP="$D/plugins/tierflow/bin/tf-ladder-deep" LADDER="$D/plugins/tierflow/bin/tf-ladder" python3 -I "$DP/t.py" 2>&1)"; rc=$?
eq "$rc" "0" "ladder-deep ($out)"
case "$out" in *"CHECKS "*) n=$((n + ${out##*CHECKS }));; *) echo "FAIL: ladder-deep test printed no count: $out"; exit 1;; esac
pkill -f "$DP/claude.sh" 2>/dev/null; pkill -f "$DP/coach.sh" 2>/dev/null || true
rm -rf "$DP"
if [ -n "$DP_OLD_STATE" ]; then export TF_STATE="$DP_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$DP_OLD_TEST" ]; then export TF_TEST="$DP_OLD_TEST"; else unset TF_TEST; fi
export HOME="$DP_OLD_HOME" PATH="$DP_OLD_PATH"
unset TF_DEEP_CLAUDE TF_DEEP_ARBITER TF_DEEP_REGISTRY TF_DEEP_ROUTE TF_COORD_BIN TF_ARBITER_CMD TF_VOICE_CLAUDE
unset DP DP_CLAUDE_LOG DP_ARB_LOG DP_REG_LOG DP_ROUTE_LOG DP_COORD_LOG DP_VOICE_LOG DP_FAKE_LOG DP_SLEEP DP_OPUS_RC DP_SON_RC DP_ARB_RC DP_ARB_SLEEP
if [ -n "${DP_STANDALONE-}" ]; then echo "v112-ladder: $n checks passed"; fi
