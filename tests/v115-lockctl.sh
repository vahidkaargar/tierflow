# TierFlow 1.15 tf-lockctl checks. Runs standalone (bash tests/v115-lockctl.sh) or sourced by a runner that defines ok/eq/has.
# Temp lock root (--root test mode), no sudo, no network, no claude CLI. Passes with an empty HOME and CI=1. Owner steps run on a real pty.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  LCK_STANDALONE=1
fi
LCK="$(mktemp -d)"
LCK_OLD_HOME="${HOME-}"
export HOME="$LCK/home"
mkdir -p "$HOME"
CTL="$D/lock/tf-lockctl"
[ -f "$CTL" ] && [ -f "$D/lock/tf_lock_ledger.py" ] && ok || { echo "FAIL: lock/tf-lockctl or lock/tf_lock_ledger.py missing"; exit 1; }
R="$LCK/root"
mkdir -p "$R"
chmod 755 "$R"
: > "$R/.tf-lock-test"
PY=python3
CORE="$D/plugins/tierflow/hooks/tf_switch_core.py"

# pty driver: runs a command with a pty as its controlling terminal, answers the prompts, prints what the terminal showed.
cat > "$LCK/ptyrun.py" <<'PYEOF'
import fcntl, os, re, select, subprocess, sys, termios, time
a = sys.argv[1:]
opt = {"word": "right", "pass": "", "newpass": "", "again": None}
while a and a[0].startswith("--") and a[0] != "--":
    opt[a[0][2:]] = a[1]
    a = a[2:]
if opt["again"] == "":
    opt["again"] = None
cmd = a[1:] if a[:1] == ["--"] else a
m, s = os.openpty()
def tty0():
    fcntl.ioctl(0, termios.TIOCSCTTY, 0)
p = subprocess.Popen(cmd, stdin=s, stdout=s, stderr=s, close_fds=True, start_new_session=True, preexec_fn=tty0)
buf, idx, end = "", 0, time.time() + 40
def reply(marker):
    if marker == "Type the word: ":
        mm = re.search(r"Word: (\S+)", buf)
        return (mm.group(1) if mm and opt["word"] == "right" else "wrongword")
    if marker == "Passphrase: ":
        return opt["pass"]
    if marker.startswith("New passphrase"):
        return opt["newpass"]
    return opt["again"] if opt["again"] is not None else opt["newpass"]
MARK = ["Type the word: ", "Passphrase: ", "New passphrase (at least 8 characters): ", "Again: "]
def pump(t):
    global buf, idx
    r, _, _ = select.select([m], [], [], t)
    if r:
        try:
            d = os.read(m, 4096)
        except OSError:
            return False
        buf += d.decode("utf-8", "replace")
    while True:
        hits = [(buf.find(k, idx), k) for k in MARK if buf.find(k, idx) >= 0]
        if not hits:
            break
        pos, k = min(hits)
        idx = pos + len(k)
        time.sleep(0.15)
        os.write(m, (reply(k) + "\n").encode())
    return True
while p.poll() is None and time.time() < end:
    pump(0.2)
if p.poll() is None:
    p.kill()
    p.wait()
    sys.stdout.write(buf + "\nDRIVER TIMEOUT\n")
    sys.exit(99)
for _ in range(5):
    pump(0.1)
sys.stdout.write(buf)
sys.exit(p.returncode)
PYEOF
# ledger query helper (imports the read side the hook uses)
cat > "$LCK/lq.py" <<'PYEOF'
import importlib.machinery, importlib.util, json, os, sys, time
sys.path.insert(0, sys.argv[1])
import tf_lock_ledger as L
what, root = sys.argv[2], sys.argv[3]
uid = os.geteuid()
def core():
    ld = importlib.machinery.SourceFileLoader("core", sys.argv[4]); sp = importlib.util.spec_from_loader("core", ld)
    m = importlib.util.module_from_spec(sp); ld.exec_module(m); return m
if what == "state":
    print(json.dumps(L.read_state(root, uid), sort_keys=True))
elif what == "chain":
    recs, prob = L.verify_chain(root, uid); print(len(recs), prob)
elif what == "handedit":
    p = os.path.join(root, "state.json"); d = json.load(open(p)); d["switches"]["deploy"] = "off"; json.dump(d, open(p, "w"))
elif what == "corrupt":
    p = os.path.join(root, "ledger.jsonl"); t = open(p).read(); assert '"by":"owner"' in t
    open(p, "w").write(t.replace('"by":"owner"', '"by":"mallory"', 1))
elif what == "mkpending":
    sw, repo, url, ref, sha = sys.argv[4:9]
    it = {"switch": sw, "repo": repo, "remote_url": url, "ref": ref, "sha": sha, "why": "test push"}
    k = L.item_key(it); os.makedirs(os.path.join(root, "pending"), exist_ok=True)
    json.dump(dict(it, id=k), open(os.path.join(root, "pending", k + ".json"), "w")); print(k)
elif what == "permit":
    it = json.load(open(os.path.join(root, "permits", sys.argv[4] + ".json")))
    off = float(sys.argv[5])
    print("1" if L.permit_ok(root, it, uid, now=time.time() + off) else "0")
elif what == "token":
    print("1" if L.token_ok(root, sys.argv[4], sys.argv[5], uid, now=time.time() + float(sys.argv[6])) else "0")
elif what == "worker":
    base = int(sys.argv[4])
    for i in range(5):
        v = base * 10 + i
        L.commit_change(root, uid, "spend-cap", "0", str(v), "owner", lambda s, v=v: s.__setitem__("spend_cap", v))
elif what == "vector":
    r1 = {"by": "owner", "from": "on", "prev": "", "seq": 1, "switch": "deploy", "to": "off", "ts": 1766102400.0}
    h1 = L.ledger_hash("", r1)
    r2 = {"by": "owner", "from": "0", "prev": h1, "seq": 2, "switch": "spend-cap", "to": "500", "ts": 1766102460.5}
    line1 = json.dumps(dict(r1, hash=h1), sort_keys=True, separators=(",", ":"))
    print(h1, L.ledger_hash(h1, r2), line1 == '{"by":"owner","from":"on","hash":"%s","prev":"","seq":1,"switch":"deploy","to":"off","ts":1766102400.0}' % h1)
elif what == "hashvec":
    c = core(); rec = {"ts": 1.5, "seq": 3, "switch": "deploy", "from": "on", "to": "off", "by": "owner", "prev": "ab"}
    print(L.ledger_hash("ab", rec) == c.ledger_hash("ab", rec), L.item_key({"switch": "deploy", "ref": "x"}) == c.item_key({"switch": "deploy", "ref": "x"}))
elif what == "corecheck":
    os.environ["TF_STATE"] = sys.argv[5]; c = core()
    recs, prob = c.read_ledger(); st = c.load_state()
    print(prob, st["problem"], json.dumps(st["switches"], sort_keys=True), st["spend_cap"], st["protected"])
PYEOF
LQ(){ "$PY" -I "$LCK/lq.py" "$D/lock" "$@"; }
CT(){ "$PY" -IS "$CTL" --root "$R" "$@"; }
PT(){ # PT word pass newpass again -- verb args...   -> OUT, RC
  local w="$1" p="$2" np="$3" ag="$4"; shift 5
  RC=0; OUT="$("$PY" "$LCK/ptyrun.py" --word "$w" --pass "$p" --newpass "$np" --again "$ag" -- "$PY" -IS "$CTL" --root "$R" "$@" 2>&1)" || RC=$?
}
jk(){ "$PY" -c 'import json,sys
d=json.loads(sys.stdin.read())
for k in sys.argv[1].split("."):
    d=d[k]
print(d if not isinstance(d,(list,dict)) else json.dumps(d,sort_keys=True))' "$1"; }

# ledger hash and item key equal the 1.11 core, and the core accepts a ledger this writer made (checked again below)
eq "$(LQ hashvec "$R" "$CORE")" "True True" "ledger_hash and item_key equal tf_switch_core"

# --- no tty, wrong euid, not installed
rc=0; out="$("$PY" -IS "$CTL" show 2>&1)" || rc=$?
eq "$rc" "6" "no --root and not installed: refused"
has "$out" "not installed" "not-installed text"
rc=0; out="$("$PY" -IS "$CTL" --root /nonexistent-lock set deploy off 2>&1 </dev/null)" || rc=$?
eq "$rc" "6" "bad root refused"
rc=0; out="$("$PY" -IS -c 'import os,subprocess,sys
r=subprocess.run(sys.argv[1:],stdin=subprocess.DEVNULL,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,start_new_session=True)
sys.stdout.write(r.stdout.decode()); sys.exit(r.returncode)' "$PY" -IS "$CTL" --root "$R" set deploy off 2>&1)" || rc=$?
eq "$rc" "3" "no controlling tty: set refused rc 3"
has "$out" "/dev/tty" "no tty text"
eq "$(ls "$R" | tr '\n' ' ')" "gate.jsonl " "refused set changed nothing (only the gate log)"

# --- init, show
rc=0; out="$(CT init 2>&1 </dev/null)" || rc=$?
eq "$rc" "0" "init needs no tty, rc 0"
eq "$(CT show --json | jk switches.deploy)" "on" "init: deploy on"
eq "$(CT show --json | jk seq)" "1" "init: seq 1"
eq "$(CT show --json | jk problem)" "None" "init: no problem"
rc=0; out="$(CT init 2>&1 </dev/null)" || rc=$?
eq "$rc" "0" "second init is idempotent rc 0"
has "$out" "Already initialised" "idempotent init text"
eq "$(CT show --json | jk seq)" "1" "second init added no line"
ls -l "$R/state.json" "$R/ledger.jsonl" > "$LCK/modes"
has "$(cat "$LCK/modes")" "-rw-r--r--" "state and ledger are 0644"

# --- word flow
PT right "" "" "" -- set merge-integration off
eq "$RC" "0" "set with right word rc"
has "$OUT" "Word: " "word shown on the tty"
has "$OUT" "merge-integration: on -> off" "exact change printed"
eq "$(CT show --json | jk switches.merge-integration)" "off" "switch off after right word"
PT wrong "" "" "" -- set deploy off
eq "$RC" "4" "wrong word rc 4"
has "$OUT" "did not match" "wrong word text"
eq "$(CT show --json | jk switches.deploy)" "on" "wrong word changed nothing"
PT right "" "" "" -- set spend off
eq "$RC" "6" "spend off refused"
PT right "" "" "" -- set money off
eq "$RC" "6" "floor word refused"
PT right "" "" "" -- set nonsense on
eq "$RC" "2" "unknown switch is usage rc 2"
PT right "" "" "" -- set merge-integration off
eq "$RC" "0" "same value is a no-op rc 0"
has "$OUT" "already off" "no-op text"
PT right "" "" "" -- preset autopilot
eq "$RC" "0" "preset rc"
eq "$(CT show --json | jk preset)" "autopilot" "preset recorded"
PT right "" "" "" -- cap spend 25
eq "$RC" "0" "cap rc"
eq "$(CT show --json | jk spend_cap)" "25" "cap value"
PT right "" "" "" -- cap spend abc
eq "$RC" "2" "bad cap is usage rc 2"
PT right "" "" "" -- protected release,staging
eq "$RC" "0" "protected rc"
eq "$(CT show --json | jk protected)" '["release", "staging"]' "protected list"
PT right "" "" "" -- protected 'bad name;'
eq "$RC" "2" "bad protected name is usage rc 2"

# --- cross-check: the 1.11 core reads this ledger and state without a problem and sees the same values
mkdir -p "$LCK/cs/switches"; cp "$R/ledger.jsonl" "$R/state.json" "$LCK/cs/switches/"
want="None None {\"delete\": \"on\", \"deploy\": \"on\", \"force-push\": \"on\", \"merge-integration\": \"off\", \"merge-main\": \"on\", \"spend\": \"on\", \"wipe-logs\": \"on\"} 25 ['release', 'staging']"
eq "$(LQ corecheck "$R" "$CORE" "$LCK/cs")" "$want" "tf_switch_core reads the writer's files"

# --- passphrase flow
PT right "" "longpass1" "" -- passphrase set
eq "$RC" "0" "passphrase set rc"
has "$OUT" "New passphrase" "new passphrase prompted"
case "$OUT" in *longpass1*) echo "FAIL: passphrase echoed"; exit 1;; *) ok;; esac
eq "$(CT passphrase status)" "owner passphrase: set" "passphrase status set"
eq "$(stat -c %a "$R/secret/pass" 2>/dev/null || stat -f %Lp "$R/secret/pass")" "600" "pass file 0600"
if [ "$("$PY" -I -c 'import hashlib;print(hasattr(hashlib,"scrypt"))')" = "True" ]; then
  has "$(cat "$R/secret/pass")" "scrypt\$32768\$8\$1\$" "scrypt hash format"
else   # Apple/CLT python (LibreSSL) has no hashlib.scrypt: the record names the pbkdf2 fallback
  has "$(cat "$R/secret/pass")" "pbkdf2-sha256\$600000\$" "pbkdf2 fallback hash format"
fi
case "$(cat "$R/secret/pass")" in *longpass1*) echo "FAIL: plain passphrase stored"; exit 1;; *) ok;; esac
# forced fallback: take hashlib.scrypt away inside one process and drive the real store/check code
FB="$LCK/fb"; mkdir -p "$FB/secret"; chmod 700 "$FB/secret"
eq "$("$PY" -I -c '
import hashlib, importlib.machinery, importlib.util, os, sys, types
sys.path.insert(0, sys.argv[1])
ld = importlib.machinery.SourceFileLoader("lc", sys.argv[2]); sp = importlib.util.spec_from_loader("lc", ld)
m = importlib.util.module_from_spec(sp); ld.exec_module(m)
ctx = types.SimpleNamespace(root=sys.argv[3], uid=os.getuid())
pp = os.path.join(ctx.root, "secret", "pass")
had = hasattr(hashlib, "scrypt")
if had:
    m.store_passphrase(ctx, "oldscrypt9"); old = open(pp).read()
    assert old.startswith("scrypt$32768$8$1$") and m.check_passphrase(ctx, "oldscrypt9") and not m.check_passphrase(ctx, "oldscrypt8")
    del hashlib.scrypt
    assert not m.check_passphrase(ctx, "oldscrypt9")   # no scrypt here: fail closed, never a pass
    assert open(pp).read() == old                      # the existing scrypt record is untouched
m.store_passphrase(ctx, "fallback9")
rec = open(pp).read()
assert rec.startswith("pbkdf2-sha256$600000$") and "fallback9" not in rec, rec
assert m.check_passphrase(ctx, "fallback9") and not m.check_passphrase(ctx, "fallback8")
open(pp, "w").write(rec.replace("$600000$", "$1000$", 1))   # an iteration count under the floor is refused
assert not m.check_passphrase(ctx, "fallback9")
print("fallback ok")
' "$D/lock" "$CTL" "$FB" 2>&1 | tail -1)" "fallback ok" "forced pbkdf2 fallback: store, check, floor, scrypt record kept"
PT right "wrongpass" "" "" -- set deploy off
eq "$RC" "4" "right word, wrong passphrase rc 4"
has "$OUT" "Passphrase: " "passphrase prompted"
eq "$(CT show --json | jk switches.deploy)" "on" "wrong passphrase changed nothing"
PT wrong "longpass1" "" "" -- set deploy off
eq "$RC" "4" "wrong word with right passphrase rc 4"
PT right "longpass1" "" "" -- set deploy off
eq "$RC" "0" "word and passphrase accepted"
eq "$(CT show --json | jk switches.deploy)" "off" "deploy off after word and passphrase"
PT right "longpass1" "short" "short" -- passphrase set
eq "$RC" "2" "short new passphrase refused rc 2"
PT right "longpass1" "otherpass2" "differs-x" -- passphrase set
eq "$RC" "4" "mismatching new passphrase refused rc 4"
PT right "longpass1" "" "" -- passphrase clear
eq "$RC" "0" "passphrase clear rc"
eq "$(CT passphrase status)" "owner passphrase: not set (the typed word alone is used)" "passphrase cleared"
PT right "" "" "" -- set deploy on
eq "$RC" "0" "word alone works again"

# --- hand edit and file trust read as ALL ON
LQ handedit "$R"
st="$(LQ state "$R")"
eq "$(printf '%s' "$st" | jk switches.merge-integration)" "on" "hand-edited state.json reads ALL ON"
has "$(printf '%s' "$st" | jk problem)" "differs" "hand edit problem named"
PT right "" "" "" -- set deploy off
eq "$RC" "5" "change refused while state has a problem rc 5"
has "$OUT" "Run repair" "refusal points at repair"
chmod 666 "$R/ledger.jsonl"
has "$(LQ state "$R" | jk problem)" "writable" "group/other-writable ledger reads ALL ON"
chmod 644 "$R/ledger.jsonl"
mv "$R/state.json" "$R/state.json.keep"; ln -s "$R/state.json.keep" "$R/state.json"
has "$(LQ state "$R" | jk problem)" "state.json not trusted" "symlinked state.json reads ALL ON"
rm "$R/state.json"; mv "$R/state.json.keep" "$R/state.json"
# --- repair, chain intact
LQ handedit "$R"
PT right "" "" "" -- repair
eq "$RC" "0" "repair (intact chain) rc"
has "$OUT" "rebuilt" "intact chain is rebuilt"
st="$(LQ state "$R")"
eq "$(printf '%s' "$st" | jk problem)" "None" "state healthy after repair"
eq "$(printf '%s' "$st" | jk switches.merge-integration)" "off" "repair keeps ledger truth (merge-integration off)"
eq "$(printf '%s' "$st" | jk spend_cap)" "25" "repair keeps the cap"
eq "$(printf '%s' "$st" | jk switches.deploy)" "on" "repair did not adopt the hand edit"
# --- repair, chain broken
LQ corrupt "$R"
has "$(LQ state "$R" | jk problem)" "chain broken" "corrupt ledger line reads ALL ON"
PT right "" "" "" -- repair
eq "$RC" "0" "repair (broken chain) rc"
has "$OUT" "reset" "broken chain is reset"
ls -d "$R"/broken-* >/dev/null 2>&1 && ok || { echo "FAIL: no broken-* archive"; exit 1; }
[ -s "$(ls -d "$R"/broken-* | head -1)/ledger.jsonl" ] && ok || { echo "FAIL: archived ledger empty"; exit 1; }
st="$(LQ state "$R")"
eq "$(printf '%s' "$st" | jk problem)" "None" "state healthy after reset"
eq "$(printf '%s' "$st" | jk seq)" "1" "reset restarts the ledger at seq 1"
eq "$(printf '%s' "$st" | jk spend_cap)" "0" "reset: cap 0"
eq "$(LQ chain "$R")" "1 None" "reset chain verifies (genesis links the old tail)"

# --- allow-once: bound to the pending item, 10 minutes
SHA="0123456789abcdef0123456789abcdef01234567"
pid="$(LQ mkpending "$R" deploy /srv/app git@example:org/app.git refs/heads/main "$SHA")"
eq "${#pid}" "12" "pending id is 12 hex"
PT right "" "" "" -- allow-once "$pid" "$R/pending/$pid.json"
eq "$RC" "0" "allow-once rc"
has "$OUT" "refs/heads/main" "permit change shows the item ref"
has "$OUT" "$SHA" "permit change shows the item sha"
eq "$(LQ permit "$R" "$pid" 0)" "1" "permit valid now"
eq "$(LQ permit "$R" "$pid" 599)" "1" "permit valid at 599 s"
eq "$(LQ permit "$R" "$pid" 601)" "0" "permit expired after 10 minutes"
"$PY" -c 'import json,sys
d=json.load(open(sys.argv[1]))
print(round(d["expires"]-d["issued"]),d["by"],d["sha"],sorted(d))' "$R/permits/$pid.json" > "$LCK/pm"
eq "$(cat "$LCK/pm")" "600 owner $SHA ['by', 'expires', 'issued', 'ref', 'remote_url', 'repo', 'sha', 'switch']" "permit file: 600 s, spec fields, bound sha"
"$PY" -c 'import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["sha"]="f"*40; json.dump(d,open(p,"w"))' "$R/permits/$pid.json"
eq "$(LQ permit "$R" "$pid" 0)" "0" "permit with a changed sha is not valid"
PT right "" "" "" -- allow-once "ffffffffffff" "$R/pending/ffffffffffff.json"
eq "$RC" "7" "unknown pending item rc 7"
pid2="$(LQ mkpending "$R" spend /srv/app u refs/heads/main "$SHA")"
PT right "" "" "" -- allow-once "$pid2" "$R/pending/$pid2.json"
eq "$RC" "6" "spend cannot be allowed once"
pid3="$(LQ mkpending "$R" deploy /srv/app u 'refs/heads/*' "$SHA")"
PT right "" "" "" -- allow-once "$pid3" "$R/pending/$pid3.json"
eq "$RC" "6" "wildcard ref cannot be allowed once"
"$PY" -c 'import json,sys
p=sys.argv[1]; d=json.load(open(p)); d["sha"]="e"*40; json.dump(d,open(p,"w"))' "$R/pending/$pid.json"
PT right "" "" "" -- allow-once "$pid" "$R/pending/$pid.json"
eq "$RC" "7" "pending item edited after its id was made: rc 7"
PT right "" "" "" -- allow-once "$pid3" "$R/pending/$pid.json"
eq "$RC" "7" "id that does not match the file fields: rc 7"
has "$OUT" "damaged" "damaged text"

# --- prove: 60 s token for one action
PT right "" "" "" -- prove stop-resume
eq "$RC" "0" "prove rc"
nonce="$(printf '%s' "$OUT" | grep -o '"nonce":"[0-9a-f]\{32\}"' | head -1 | cut -d'"' -f4)"
eq "${#nonce}" "32" "prove printed a 32 hex nonce"
[ -f "$R/tokens/$nonce.json" ] && ok || { echo "FAIL: token file missing"; exit 1; }
eq "$(LQ token "$R" "$nonce" "stop-resume" 0)" "1" "token valid now"
eq "$(LQ token "$R" "$nonce" "stop-resume" 59)" "1" "token valid at 59 s"
eq "$(LQ token "$R" "$nonce" "stop-resume" 61)" "0" "token expired after 60 s"
eq "$(LQ token "$R" "$nonce" "fable-leader" 0)" "0" "token for another action not valid"
eq "$(LQ token "$R" "../../etc/passwd" "stop-resume" 0)" "0" "token nonce with path chars not valid"
for _pa in fable-clear takeover-other improve-enable units-rollback; do
  PT right "" "" "" -- prove "$_pa"
  eq "$RC" "0" "prove $_pa rc"
  _pn="$(printf '%s' "$OUT" | grep -o '"nonce":"[0-9a-f]\{32\}"' | head -1 | cut -d'"' -f4)"
  eq "$(LQ token "$R" "$_pn" "$_pa" 0)" "1" "token for $_pa valid now"
  eq "$(LQ token "$R" "$_pn" "$_pa" 61)" "0" "token for $_pa expired after 60 s"
  eq "$(LQ token "$R" "$_pn" "fable-leader" 0)" "0" "token for $_pa does not open fable-leader"
done
PT right "" "" "" -- prove 'x;rm -rf /'
eq "$RC" "2" "prove with an unknown action is usage rc 2"
"$PY" -c 'import json,sys
d=json.load(open(sys.argv[1])); print(sorted(d), d["action"], round(d["exp"]) > 0)' "$R/tokens/$nonce.json" > "$LCK/tk"
eq "$(cat "$LCK/tk")" "['action', 'by', 'exp', 'nonce'] stop-resume True" "token file has the spec fields"

# --- concurrency: flock keeps one chain
before="$(LQ chain "$R" | cut -d' ' -f1)"
for w in 1 2 3 4 5 6; do LQ worker "$R" "$w" & done
wait
after="$(LQ chain "$R")"
eq "$after" "$((before+30)) None" "30 parallel commits keep one intact chain"
eq "$(LQ state "$R" | jk problem)" "None" "state consistent after parallel commits"

# --- gate log
gl="$(cat "$R/gate.jsonl")"
has "$gl" '"verb":"set"' "gate.jsonl has set attempts"
has "$gl" '"ok":false' "gate.jsonl records refusals"
has "$gl" 'did not match' "gate.jsonl records the reason"
has "$gl" '"tty":"/dev/' "gate.jsonl records the tty name"
case "$gl" in *longpass1*|*wrongpass*) echo "FAIL: passphrase in gate.jsonl"; exit 1;; *) ok;; esac

# --- INSTALLED stamped True with a non-root user: refused, no --root override, nothing written
if [ "$(id -u)" != "0" ]; then
  mkdir -p "$LCK/inst" "$LCK/instroot"
  cp "$D/lock/tf_lock_ledger.py" "$LCK/inst/"
  "$PY" -c 'import sys
s=open(sys.argv[1]).read()
s=s.replace("INSTALLED = False","INSTALLED = True",1).replace("LOCK_ROOT = None","LOCK_ROOT = \"%s\"" % sys.argv[3],1).replace("LIBDIR = \"/usr/local/libexec/tierflow\"","LIBDIR = \"%s\"" % sys.argv[4],1)
open(sys.argv[2],"w").write(s)' "$CTL" "$LCK/inst/tf-lockctl" "$LCK/instroot" "$LCK/inst"
  eq "$(grep -c '^INSTALLED = True$' "$LCK/inst/tf-lockctl")" "1" "stamp copy says INSTALLED = True"
  rc=0; out="$("$PY" -IS "$LCK/inst/tf-lockctl" set deploy off 2>&1)" || rc=$?
  eq "$rc" "3" "INSTALLED and euid != 0: set refused rc 3"
  has "$out" "must run as root" "root refusal text"
  rc=0; out="$("$PY" -IS "$LCK/inst/tf-lockctl" --root "$R" show 2>&1)" || rc=$?
  eq "$rc" "6" "INSTALLED: --root refused rc 6"
  has "$out" "--root is refused" "--root refusal text"
  rc=0; out="$("$PY" -IS "$LCK/inst/tf-lockctl" init 2>&1 </dev/null)" || rc=$?
  eq "$rc" "3" "INSTALLED and euid != 0: init refused rc 3"
  RC=0; OUT="$("$PY" "$LCK/ptyrun.py" --word right -- "$PY" -IS "$LCK/inst/tf-lockctl" set deploy off 2>&1)" || RC=$?
  eq "$RC" "3" "INSTALLED and euid != 0: set on a pty refused rc 3"
  eq "$(ls -A "$LCK/instroot" | wc -l | tr -d ' ')" "0" "INSTALLED refusal wrote nothing to the lock root"
  rc=0; out="$("$PY" -IS "$LCK/inst/tf-lockctl" show 2>&1)" || rc=$?
  eq "$rc" "0" "show needs no root"
  has "$out" "PROBLEM" "show on a root dir the user owns reads ALL ON with a problem"
fi

# --- stamp contract: exact column-0 lines once each, shebang
eq "$(head -1 "$CTL")" '#!@PY@ -IS' "shebang placeholder"
eq "$(grep -c '^INSTALLED = False$' "$CTL")" "1" "one INSTALLED = False line"
eq "$(grep -c '^LOCK_ROOT = None$' "$CTL")" "1" "one LOCK_ROOT = None line"
eq "$(grep -c '^PY = None$' "$CTL")" "1" "one PY = None line"
eq "$(LQ vector "$R")" "9e2d13800857affd57c9cf9e997a88aa4d657a1ff60a08c42984a0b87a191a89 89cfe51352cbde9a6b12af92f795166bb4eaeb2fd48f267c9949f7184fed16c1 True" "spec section 4 ledger_hash vector"

if [ -n "${LCK_STANDALONE-}" ]; then
  export HOME="$LCK_OLD_HOME"
  rm -rf "$LCK"
  echo "v115-lockctl: $n checks passed"
fi
