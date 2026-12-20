# TierFlow 1.12 tf-voice + tf-walk checks. Runs standalone (bash tests/v112-voice.sh) or sourced by tests/v112.sh.
# Stub model, temp state, empty HOME. No network, no claude CLI.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  VS_STANDALONE=1
fi
VS="$(mktemp -d)"
VS_OLD_STATE="${TF_STATE-}"; VS_OLD_TEST="${TF_TEST-}"; VS_OLD_CMD="${TF_VOICE_CLAUDE-}"
export TF_TEST=1
for f in bin/tf-voice bin/tf-walk skills/human-voice/SKILL.md; do
  [ -f "$D/plugins/tierflow/$f" ] || { echo "FAIL: $f missing"; exit 1; }
done
FIX="$D/tests/fixtures/v112/voice"
# stub model: logs each prompt, answers from $VS_OUT (voice) or by editing the steps (walk); VS_MODE=fail -> exit 1
cat > "$VS/stub.py" <<'EOF2'
import json, os, sys
p = sys.stdin.read()
with open(os.environ["VS_LOG"], "a") as f:
    f.write("=====CALL\n" + p + "\n")
if os.environ.get("VS_MODE") == "fail":
    sys.exit(1)
if "TF-WALK-REWRITE" in p:
    line = [l for l in p.splitlines() if l.startswith("STEPS: ")][0][7:]
    steps = json.loads(line)
    for s in steps:
        s["action"] = "Adjusted: " + s["action"]
    print(json.dumps(steps))
else:
    print(open(os.environ["VS_OUT"]).read())
EOF2
cat > "$VS/t.py" <<'EOF2'
import glob, importlib.machinery, importlib.util, json, os, subprocess, sys, tempfile
n = 0
def check(cond, msg):
    global n
    if not cond:
        print("FAIL: " + msg); sys.exit(1)
    n += 1
D = os.environ["VS"]
BIN = os.path.join(os.environ["DR"], "plugins/tierflow/bin")
FIX = os.environ["FIX"]
def loadmod(name):
    l = importlib.machinery.SourceFileLoader(name.replace("-", "_"), os.path.join(BIN, name))
    s = importlib.util.spec_from_loader(l.name, l)
    m = importlib.util.module_from_spec(s); l.exec_module(m); return m
sys.dont_write_bytecode = True
HOME = os.path.join(D, "home"); os.makedirs(HOME)
state = [0]
def fresh():
    state[0] += 1
    st = os.path.join(D, "state%d" % state[0])
    os.makedirs(st)
    open(os.path.join(st, ".tf-test-marker"), "w").close()  # the TF_VOICE_CLAUDE seam is gated on this marker
    os.environ.update({"TF_STATE": st, "HOME": HOME, "CI": "1", "TF_TEST": "1",
                       "VS_LOG": os.path.join(D, "calls%d.log" % state[0]), "VS_OUT": os.path.join(D, "out.txt"),
                       "TF_VOICE_CLAUDE": "%s -I %s" % (sys.executable, os.path.join(D, "stub.py"))})
    os.environ.pop("VS_MODE", None)
    open(os.environ["VS_LOG"], "w").close()
    return st
def calls():
    return open(os.environ["VS_LOG"]).read().split("=====CALL\n")[1:]
def setout(t):
    open(os.environ["VS_OUT"], "w").write(t)
def run(tool, *args, stdin=None):
    r = subprocess.run([sys.executable, "-I", os.path.join(BIN, tool)] + list(args), env=dict(os.environ),
                       capture_output=True, text=True, input=stdin)
    return r.returncode, r.stdout.rstrip("\n"), r.stderr
def events(st):
    out = []
    for p in glob.glob(st + "/events/*.jsonl"):
        out += [json.loads(l) for l in open(p) if l.strip()]
    return [e for e in out if e.get("event") == "tf.voice"]

# ---- 20 good fixture messages pass unchanged, no model call ----
st = fresh()
V = loadmod("tf-voice")
good = [m.strip() for m in open(os.path.join(FIX, "good.txt")).read().split("\n---\n") if m.strip()]
check(len(good) == 20, "20 good fixtures, got %d" % len(good))
for i, m in enumerate(good):
    check(V.check(m) == [], "good %d has problems %s: %s" % (i, V.check(m), m))
    check(V.voice(m) == m, "good %d changed" % i)
rc, so, _ = run("tf-voice", "check", good[2])
check(rc == 0 and so == "", "cli check good rc 0")
check(calls() == [], "no model call for good messages")
check(len([e for e in events(st) if e.get("status") == "ok"]) == 20, "20 ok events")
check(not any(m.get("text") for m in events(st)), "events carry no text")

# ---- seeded bad messages ----
home_path = "/Us" + "ers/jo/notes/plan.txt"
bad = {
    "trace": ("Traceback (most recent call last):\n  File \"run.py\", line 3, in go\nValueError: boom\nThe job failed. I recommend you retry once.", "raw"),
    "hash": ("The merge finished at commit 9f2c4e7a1b3d5f60 and passed. Nothing needed from you.", "raw"),
    "home": ("The report is saved in %s now. Nothing needed from you." % home_path, "raw"),
    "two": ("The deploy is paused. I recommend you approve the retry. I also recommend you restart the worker.", "many_actions"),
    "noresult": ("Hello, I wanted to tell you about the build. Nothing needed from you.", "no_result"),
    "noaction": ("The build finished and all checks passed.", "no_action"),
    "long": ("The build finished. " + "More detail follows here. " * 16 + "Nothing needed from you.", "too_long"),
    "jargon": ("The daemon hit an exception. Nothing needed from you.", "jargon"),
}
for k, (t, code) in bad.items():
    check(code in V.check(t), "%s flagged %s: %s" % (k, code, V.check(t)))
    rc, so, _ = run("tf-voice", "check", t)
    check(rc == 4 and code in so.split(), "cli check %s rc 4" % k)
# one rewrite: stub gives a good text
for k in ("trace", "hash", "home", "two", "noresult"):
    st = fresh()
    good_text = "The job failed once and is stopped. I recommend you let me retry once."
    setout(good_text)
    V = loadmod("tf-voice")
    out = V.voice(bad[k][0])
    check(out == good_text, "%s rewritten" % k)
    cs = calls()
    check(len(cs) == 1, "%s exactly one rewrite call (%d)" % (k, len(cs)))
    check(os.path.join("Us" "ers", "jo") not in out, "no path in output")
    check(any(e.get("status") == "rewritten" for e in events(st)), "%s rewritten event" % k)
    check(not os.path.exists(st + "/voice/leader-notes.jsonl"), "%s no leader note when rewrite works" % k)
# still failing: raw removed, one rewrite, one leader note
for k in ("trace", "hash", "home"):
    st = fresh()
    setout(bad[k][0])
    V = loadmod("tf-voice")
    out = V.voice(bad[k][0])
    check(len(calls()) == 1, "%s one rewrite only" % k)
    check("Traceback" not in out and "File \"run.py\"" not in out and "9f2c4e7a1b3d5f60" not in out
          and home_path not in out and "Us" "ers/" not in out, "%s raw parts removed: %r" % (k, out))
    check(out.strip() != "", "%s output not empty" % k)
    notes = [json.loads(l) for l in open(st + "/voice/leader-notes.jsonl")]
    check(len(notes) == 1 and "raw" in notes[0]["problems"], "%s one leader note" % k)
    check(not any("run.py" in json.dumps(x) or "9f2c" in json.dumps(x) for x in notes), "leader note has no raw text")
    check(any(e.get("status") == "stripped" for e in events(st)), "%s stripped event" % k)
# model unavailable -> same strip path
st = fresh()
os.environ["VS_MODE"] = "fail"
out = V.voice(bad["trace"][0])
check("Traceback" not in out and len(calls()) == 1, "model failure strips raw")
os.environ.pop("VS_MODE")
# secrets masked
st = fresh()
out = V.voice("The deploy used token=abc123def456 and finished. Nothing needed from you.")
check("abc123def456" not in out, "secret masked")

# ---- unit gate ----
st = fresh()
os.makedirs(st + "/units/quiet")
json.dump({"name": "quiet", "human_facing": False}, open(st + "/units/quiet/manifest.json", "w"))
json.dump({"name": "talker", "human_facing": True}, open(st + "/units/talker.json", "w"))
os.makedirs(st + "/units/broken"); open(st + "/units/broken/manifest.json", "w").write("{not json")
rc, so, se = run("tf-voice", "send", "--from", "quiet", good[0])
check(rc == 4 and so == "" and "not human facing" in se, "human_facing false refused")
rc, so, _ = run("tf-voice", "send", "--from", "talker", good[0])
check(rc == 0 and so == good[0], "human_facing true prints cleaned text")
rc, so, _ = run("tf-voice", "send", "--from", "ghost", good[0])
check(rc == 0 and so == good[0], "missing manifest allowed")
rc, so, _ = run("tf-voice", "send", "--from", "broken", good[0])
check(rc == 4, "corrupt manifest refused")
rc, so, _ = run("tf-voice", "send", "--from", "../x", good[0])
check(rc == 4, "bad unit name refused")
st_events = [e.get("status") for e in events(st)]
check("refused" in st_events and "nomanifest" in st_events, "refused + nomanifest events: %s" % st_events)
check(calls() == [], "gate refusals make no model call")
rc, so, se = run("tf-voice", "send", good[0])
check(rc == 6, "send needs --from")
rc, so, se = run("tf-voice")
check(rc == 6, "no command rc 6")
rc, so, _ = run("tf-voice", "say", "-", stdin=good[1] + "\n")
check(rc == 0 and so == good[1], "say reads stdin")

# ---- walkthrough ----
steps = os.path.join(FIX, "steps.json")
st = fresh()
rc, s1, _ = run("tf-walk", "show")
check(rc == 6, "no walk -> rc 6")
rc, s1, _ = run("tf-walk", "start", steps)
check(rc == 0 and s1.startswith("[Step 1/4]") and "Open the settings page" in s1, "step 1: %r" % s1)
check(s1.count("[Step") == 1 and "Action:" in s1 and "Check:" in s1 and "Reply:" in s1, "one step per call")
check("MACHINE-ONLY" not in s1 and "Click Add account" not in s1, "later and machine steps not sent")
rc, s2, _ = run("tf-walk", "done")
check(rc == 0 and s2.startswith("[Step 2/4]") and "Click Add account" in s2 and s2.count("[Step") == 1, "step 2 after done: %r" % s2)
check("MACHINE-ONLY" not in s2, "machine step skipped")
# error on step 2 -> only steps 2-4 rewritten
setout("unused")
rc, e2, _ = run("tf-walk", "error", "the page says no account, ref 9f2c4e7a1b3d5f60")
cs = calls()
check(rc == 0 and len(cs) == 1, "one model call for error")
p = cs[0]
check("Click Add account" in p and "Press Save" in p and "Close the page" in p, "prompt has steps 2-4")
check("Open the settings page" not in p and "MACHINE-ONLY" not in p, "prompt lacks step 1 and machine step")
check("9f2c4e7a1b3d5f60" not in p and "no account" in p, "error text stripped of raw parts, kept in plain words")
check(e2.startswith("[Step 2/4]") and "Adjusted: Click Add account" in e2 and e2.count("[Step") == 1, "step 2 rewritten: %r" % e2)
cur = json.load(open(st + "/walk/current.json"))
check(cur["steps"][0]["action"] == "Open the settings page in your browser.", "step 1 untouched")
check(all(s["action"].startswith("Adjusted: ") for s in cur["steps"][1:]) and len(cur["steps"]) == 4, "steps 2-4 rewritten")
rc, s3, _ = run("tf-walk", "done")
check("[Step 3/4]" in s3 and "Adjusted: Press Save" in s3, "step 3 is adapted")
check(len(calls()) == 1, "walk steps passing the check need no extra rewrite")
rc, s3b, _ = run("tf-walk", "show")
check(s3b == s3, "show repeats current step")
run("tf-walk", "done")
rc, fin, _ = run("tf-walk", "done")
check(rc == 0 and "All steps are done" in fin and "[Step" not in fin, "finished")
check(all("MACHINE-ONLY" not in c for c in calls()), "machine step never reaches the model")
# rules fallback when the model is down
st = fresh()
os.environ["VS_MODE"] = "fail"
run("tf-walk", "start", steps); run("tf-walk", "done")
rc, fb, _ = run("tf-walk", "error", "it did not work")
check(rc == 0 and "That did not work" in fb and "Click Add account" in fb and fb.startswith("[Step 2/4]"), "rules fallback: %r" % fb)
cur = json.load(open(st + "/walk/current.json"))
check(cur["steps"][2]["action"] == "Press Save at the bottom." and cur["steps"][0]["action"].startswith("Open"), "fallback leaves other steps")
os.environ.pop("VS_MODE")
# bad steps file
rc, _, _ = run("tf-walk", "start", os.path.join(D, "nope.json"))
check(rc == 6, "missing steps file rc 6")
rc, _, _ = run("tf-walk", "bogus")
check(rc == 6, "walk usage rc 6")
# raw text inside a step is cleaned
st = fresh()
sp = os.path.join(D, "raw-steps.json")
json.dump([{"action": "Open " + home_path + " and read it.", "check": "You see text.", "reply": "Reply done."}], open(sp, "w"))
setout("[Step 1/1]\nAction: Open the notes file and read it.\nCheck: You see text.\nReply: Reply done.")
rc, r1, _ = run("tf-walk", "start", sp)
check(rc == 0 and home_path not in r1 and "notes file" in r1, "raw path in a step is rewritten: %r" % r1)
print("CHECKS %d" % n)
EOF2
export TF_STATE="$VS/unused-state"
out="$(VS="$VS" DR="$D" FIX="$FIX" python3 -I "$VS/t.py" 2>&1)"; rc=$?
eq "$rc" "0" "voice ($out)"
case "$out" in *"CHECKS "*) n=$((n + ${out##*CHECKS }));; *) echo "FAIL: voice test printed no count: $out"; exit 1;; esac
rm -rf "$VS"
if [ -n "$VS_OLD_STATE" ]; then export TF_STATE="$VS_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$VS_OLD_TEST" ]; then export TF_TEST="$VS_OLD_TEST"; else unset TF_TEST; fi
if [ -n "$VS_OLD_CMD" ]; then export TF_VOICE_CLAUDE="$VS_OLD_CMD"; else unset TF_VOICE_CLAUDE; fi
unset VS_LOG VS_OUT VS_MODE
if [ -n "${VS_STANDALONE-}" ]; then echo "v112-voice: $n checks passed"; fi
