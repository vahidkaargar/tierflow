# TierFlow 1.9 tf-watch-triage checks: LLM triage (mask, budget, key safety) and human alerts.
# Runs standalone (bash tests/v19-watch-triage.sh) or sourced by tests/v19.sh. No real network: a local stub server.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  WT_STANDALONE=1
fi
WT="$(mktemp -d)"
WT_OLD_STATE="${TF_STATE-}"; WT_OLD_TEST="${TF_TEST-}"
export TF_TEST=1 TF_STATE="$WT/state"; mkdir -p "$TF_STATE"
TT="$D/plugins/tierflow/bin/tf-watch-triage"
unset TF_WATCH_LLM_URL TF_WATCH_KEY TF_WATCH_KEY_CMD TF_WATCH_LLM_FAKE TF_WATCH_LLM_MODEL TF_WATCH_LLM_DAY TF_WATCH_NOW
unset TF_WATCH_ALERT_RUN TF_WATCH_ALERT_OS DBUS_SESSION_BUS_ADDRESS
wpy(){ python3 -I -c "$@"; }
TRI(){ python3 -I "$TT" triage; }
jget(){ wpy 'import json,sys; d=json.loads(sys.argv[1]); print(d.get(sys.argv[2],""))' "$1" "$2"; }
reset_state(){ rm -rf "$TF_STATE/watch"; }
lastreq(){ wpy 'import json,sys; r=json.loads(open(sys.argv[1]).read().splitlines()[-1]); b=json.loads(r["body"]); print({"auth":r["auth"],"model":b["model"],"user":b["messages"][1]["content"],"body":r["body"]}[sys.argv[2]])' "$WT/srv.req" "$1"; }

# stub chat/completions server: records each request (body, auth header)
cat > "$WT/srv.py" <<'SRVEOF'
import json, sys, http.server
out = sys.argv[1]
class H(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        b = self.rfile.read(int(self.headers.get("Content-Length", 0)))
        with open(out + ".req", "a") as f:
            f.write(json.dumps({"auth": self.headers.get("Authorization"), "body": b.decode()}) + "\n")
        r = json.dumps({"choices": [{"message": {"content": '{"verdict":"wait","confidence":0.7,"reason":"busy"}'}}]}).encode()
        self.send_response(200); self.send_header("Content-Length", str(len(r))); self.end_headers(); self.wfile.write(r)
    def log_message(self, *a): pass
s = http.server.HTTPServer(("127.0.0.1", 0), H)
open(out + ".port", "w").write(str(s.server_address[1]))
s.serve_forever()
SRVEOF
python3 -I "$WT/srv.py" "$WT/srv" & WT_SRV=$!
for _i in $(seq 1 50); do [ -s "$WT/srv.port" ] && break; sleep 0.1; done
URL="http://127.0.0.1:$(cat "$WT/srv.port")/v1/chat/completions"
reqs(){ if [ -f "$WT/srv.req" ]; then wc -l < "$WT/srv.req" | tr -d ' '; else echo 0; fi; }
printf '%s' '{"choices":[{"message":{"content":"{\"verdict\":\"stuck\",\"confidence\":0.9,\"reason\":\"no cpu, no output\"}"}}]}' > "$WT/fake.json"
IN1='{"id":"t1","cmd0":"make","ageS":900,"silentS":700,"cpuDelta":0,"lastOutput":"L1","log":["building","still building"]}'
UNK='{"verdict": "unknown"}'

# disabled: no URL => unknown, zero network, even with key and fake present
out="$(echo "$IN1" | TF_WATCH_KEY=k1 TF_WATCH_LLM_FAKE="$WT/fake.json" TRI)"
eq "$out" "$UNK" "no URL: unknown"
# URL but no key => unknown, zero connections
out="$(echo "$IN1" | TF_WATCH_LLM_URL="$URL" TRI)"
eq "$out" "$UNK" "no key: unknown"
eq "$(reqs)" "0" "disabled: zero network"
# bad input => unknown, rc 0
rc=0; out="$(echo 'not json' | TF_WATCH_LLM_URL="$URL" TF_WATCH_KEY=k1 TRI)" || rc=$?
eq "$rc" "0" "bad stdin rc 0"; eq "$out" "$UNK" "bad stdin: unknown"
eq "$(reqs)" "0" "bad stdin: zero network"

# fake reply parsed
reset_state
out="$(echo "$IN1" | TF_WATCH_LLM_URL="$URL" TF_WATCH_KEY=k1 TF_WATCH_LLM_FAKE="$WT/fake.json" TRI)"
eq "$(jget "$out" verdict)" "stuck" "fake: verdict"
eq "$(jget "$out" confidence)" "0.9" "fake: confidence"
has "$(jget "$out" reason)" "no cpu" "fake: reason"
eq "$(reqs)" "0" "fake: zero network"
# bad verdict word => unknown
echo '{"verdict":"explode"}' > "$WT/badfake.json"; reset_state
out="$(echo "$IN1" | TF_WATCH_LLM_URL="$URL" TF_WATCH_KEY=k1 TF_WATCH_LLM_FAKE="$WT/badfake.json" TRI)"
eq "$out" "$UNK" "fake: bad verdict word"
# fake seam is ignored without TF_TEST=1: real call goes to the stub
reset_state; b0="$(reqs)"
out="$(echo "$IN1" | TF_TEST=0 TF_WATCH_LLM_URL="$URL" TF_WATCH_KEY=k1 TF_WATCH_LLM_FAKE="$WT/fake.json" TRI)"
eq "$(jget "$out" verdict)" "wait" "seam off: real stub reply used"
eq "$(( $(reqs) - b0 ))" "1" "seam off: one real request"

# masking through the real HTTP path
reset_state
SECRETS=(
  "Bearer abcDEF123tokenvalue" "sk-proj1234567890abcdef" "ghp_ABCDEFGHIJKLMNOP1234" "xoxb-123456789-abcdefgh"
  "hunter2pass" "s3cr3tvalue99" "tok123456" "usr:pw0rdXYZ@" "0123456789abcdef0123456789abcdef0123"
  "QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVowMTIzNDU2Nzg5YWJj"
)
LOGJSON="$(wpy 'import json
log=["curl -H Authorization: Bearer abcDEF123tokenvalue http://x","key sk-proj1234567890abcdef used","gh ghp_ABCDEFGHIJKLMNOP1234 here","slack xoxb-123456789-abcdefgh here","password=hunter2pass","secret: s3cr3tvalue99","token=tok123456","clone https://usr:pw0rdXYZ@example.com/r.git","sha 0123456789abcdef0123456789abcdef0123","blob QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVowMTIzNDU2Nzg5YWJj","plain progress 42%"]
print(json.dumps({"id":"m1","cmd0":"curl","ageS":1,"silentS":2,"cpuDelta":0,"lastOutput":"m","log":log}))')"
out="$(echo "$LOGJSON" | TF_WATCH_LLM_URL="$URL" TF_WATCH_KEY=KEYVALUE-777 TRI)"
eq "$(jget "$out" verdict)" "wait" "mask: call went through"
eq "$(lastreq auth)" "Bearer KEYVALUE-777" "key only in Authorization header"
BODY="$(lastreq body)"
for s in "${SECRETS[@]}"; do
  case "$BODY" in *"$s"*) echo "FAIL: secret leaked to LLM: $s"; exit 1;; *) ok;; esac
done
case "$BODY" in *KEYVALUE-777*) echo "FAIL: key in body"; exit 1;; *) ok;; esac
has "$BODY" "plain progress" "mask: normal text kept"
# 2 KB cap with a huge log
reset_state
BIG="$(wpy 'import json
print(json.dumps({"id":"big","cmd0":"x","ageS":1,"silentS":2,"cpuDelta":0,"lastOutput":"b","log":["line %03d "%i+"w"*150 for i in range(100)]}))')"
echo "$BIG" | TF_WATCH_LLM_URL="$URL" TF_WATCH_KEY=k1 TRI >/dev/null
ulen="$(lastreq user | wc -c | tr -d ' ')"
[ "$ulen" -le 2049 ] && ok || { echo "FAIL: input $ulen bytes > 2048"; exit 1; }
has "$(lastreq user)" "line 099" "newest lines kept"
eq "$(lastreq model)" "auto" "model default auto"

# budget cap: 2 per day, then unknown; next day resets; cache hit costs nothing
reset_state; export TF_WATCH_LLM_URL="$URL" TF_WATCH_KEY=k1 TF_WATCH_LLM_FAKE="$WT/fake.json" TF_WATCH_LLM_DAY=2 TF_WATCH_NOW=1800000000
mk(){ printf '{"id":"%s","cmd0":"c","lastOutput":"%s","log":["a"]}' "$1" "$2"; }
for i in a b; do eq "$(jget "$(mk $i 1 | TRI)" verdict)" "stuck" "budget: call $i"; done
eq "$(mk c 1 | TRI)" "$UNK" "budget: third call refused"
eq "$(jget "$(cat "$TF_STATE/watch/llm-budget.json")" count)" "2" "budget: count stays 2"
eq "$(jget "$(mk a 1 | TRI)" verdict)" "stuck" "budget: cache hit still served when over cap"
eq "$(jget "$(cat "$TF_STATE/watch/llm-budget.json")" count)" "2" "budget: cache hit free"
export TF_WATCH_NOW=$((1800000000+90000))
eq "$(jget "$(mk c 1 | TRI)" verdict)" "stuck" "budget: next day resets"
eq "$(jget "$(cat "$TF_STATE/watch/llm-budget.json")" count)" "1" "budget: new day count 1"

# per id: 1 call per 30 min unless lastOutput cache hit
reset_state; export TF_WATCH_LLM_DAY=20 TF_WATCH_NOW=1800000000
eq "$(jget "$(mk p 1 | TRI)" verdict)" "stuck" "per-id: first call"
eq "$(mk p 2 | TRI)" "$UNK" "per-id: second within 30 min refused"
export TF_WATCH_NOW=$((1800000000+1700))
eq "$(mk p 2 | TRI)" "$UNK" "per-id: still refused at 28 min"
eq "$(jget "$(mk q 2 | TRI)" verdict)" "stuck" "per-id: other id allowed"
export TF_WATCH_NOW=$((1800000000+1801))
eq "$(jget "$(mk p 2 | TRI)" verdict)" "stuck" "per-id: allowed after 30 min"
eq "$(jget "$(cat "$TF_STATE/watch/llm-budget.json")" count)" "3" "per-id: budget count"
unset TF_WATCH_LLM_FAKE TF_WATCH_NOW TF_WATCH_LLM_DAY TF_WATCH_KEY

# key from KEY_CMD: works, never in stdout/stderr/state files; failing or slow cmd => unknown
reset_state
printf '#!/bin/sh\necho KEYFROMCMD-4242\n' > "$WT/kcmd.sh"; chmod +x "$WT/kcmd.sh"
b0="$(reqs)"
out="$(mk k1 1 | TF_WATCH_KEY_CMD="$WT/kcmd.sh" python3 -I "$TT" triage 2>"$WT/err")"
eq "$(jget "$out" verdict)" "wait" "key cmd: call works"
eq "$(lastreq auth)" "Bearer KEYFROMCMD-4242" "key cmd: key used in header"
eq "$(( $(reqs) - b0 ))" "1" "key cmd: one request"
leak="$(grep -rl KEYFROMCMD-4242 "$TF_STATE" "$WT/err" 2>/dev/null || true)"; eq "$leak" "" "key cmd: key in no state file or stderr"
case "$out" in *KEYFROMCMD*) echo "FAIL: key in stdout"; exit 1;; *) ok;; esac
printf '#!/bin/sh\nexit 3\n' > "$WT/kbad.sh"; chmod +x "$WT/kbad.sh"; reset_state; b0="$(reqs)"
eq "$(mk k2 1 | TF_WATCH_KEY_CMD="$WT/kbad.sh" TRI)" "$UNK" "key cmd: failing => unknown"
printf '#!/bin/sh\nsleep 20\necho late\n' > "$WT/kslow.sh"; chmod +x "$WT/kslow.sh"; reset_state
t0=$(date +%s); r="$(mk k3 1 | TF_WATCH_KEY_CMD="$WT/kslow.sh" TRI)"; t1=$(date +%s)
eq "$r" "$UNK" "key cmd: slow => unknown"
[ $((t1-t0)) -le 9 ] && ok || { echo "FAIL: key cmd not cut at 5 s ($((t1-t0)) s)"; exit 1; }
eq "$(( $(reqs) - b0 ))" "0" "key cmd failing/slow: zero network"
# key cmd is split, not run in a shell
touch "$WT/shellmark"; reset_state
mk k4 1 | TF_WATCH_KEY_CMD="$WT/kbad.sh ; rm $WT/shellmark" TRI >/dev/null
[ -f "$WT/shellmark" ] && ok || { echo "FAIL: key cmd ran through a shell"; exit 1; }
# server down => unknown, rc 0
reset_state
rc=0; out="$(mk d1 1 | TF_WATCH_LLM_URL="http://127.0.0.1:9/x" TF_WATCH_KEY=k1 TRI)" || rc=$?
eq "$rc" "0" "conn refused rc 0"; eq "$out" "$UNK" "conn refused: unknown"
unset TF_WATCH_LLM_URL TF_WATCH_KEY_CMD

# alerts
reset_state
REC="$WT/rec"; export TF_WATCH_ALERT_RUN="$REC"; XD="$WT/xdg"; mkdir -p "$XD"; export XDG_RUNTIME_DIR="$XD"
AL(){ python3 -I "$TT" alert "$@"; }
rcount(){ if [ -f "$REC" ]; then wc -l < "$REC" | tr -d ' '; else echo 0; fi; }
# linux, no bus: journal on stderr only
export TF_WATCH_ALERT_OS=linux; rm -f "$REC"
rc=0; AL --event stuck --id bld-3 --sid abcdef123456 --cmd0 make --reason "silent 12m" || rc=$?
eq "$rc" "0" "alert linux rc"
has "$(sed -n 1p "$REC")" '["stderr", "tf-watchd: event=stuck id=bld-3 sid=abcdef12 cmd=make reason=silent 12m"]' "linux journal line"
eq "$(rcount)" "1" "linux no bus: no notify-send"
# linux with bus (env var)
rm -f "$REC"; reset_state
DBUS_SESSION_BUS_ADDRESS=unix:path=/x AL --event killed --id bld-4 --cmd0 make --reason "deadline"
eq "$(rcount)" "2" "linux bus env: notify-send recorded"
has "$(sed -n 2p "$REC")" '["notify-send", "-a", "tf-watchd", "--", "tierflow: killed bld-4", "make: deadline"]' "notify-send argv"
# linux with bus socket under XDG_RUNTIME_DIR
rm -f "$REC"; reset_state; touch "$XD/bus"
AL --event lost --id bld-5 --reason gone
eq "$(rcount)" "2" "linux bus socket: notify-send recorded"
rm -f "$XD/bus"
# macos: logger + osascript argv, quotes escaped, no shell
export TF_WATCH_ALERT_OS=macos; rm -f "$REC"; reset_state
AL --event stuck --id 'we"ird\id' --sid s1 --cmd0 'my"cmd' --reason 'said "hi" \ done'
eq "$(rcount)" "2" "macos: logger + osascript"
M1="$(sed -n 1p "$REC")"; M2="$(sed -n 2p "$REC")"
has "$M1" '["logger", "-t", "tf-watchd", "tf-watchd: event=stuck id=we\"ird\\id sid=s1 cmd=my\"cmd reason=said \"hi\" \\ done"]' "macos logger argv"
eq "$(wpy 'import json,sys; a=json.loads(sys.argv[1]); print(a[0],a[1],len(a))' "$M2")" "osascript -e 3" "osascript argv shape"
SCRIPT="$(wpy 'import json,sys; print(json.loads(sys.argv[1])[2])' "$M2")"
eq "$SCRIPT" 'display notification "my\"cmd: said \"hi\" \\ done" with title "tierflow: stuck we\"ird\\id"' "osascript script escaped"
# rate limit: 1 per id per 10 min (journal still written)
export TF_WATCH_NOW=1800000000; rm -f "$REC"; reset_state
AL --event stuck --id r1 --reason x; AL --event stuck --id r1 --reason x
eq "$(rcount)" "3" "rate: second same-id notice dropped, journal kept"
export TF_WATCH_NOW=$((1800000000+601)); AL --event stuck --id r1 --reason x
eq "$(rcount)" "5" "rate: allowed after 10 min"
# 20/hour total
export TF_WATCH_NOW=1800100000; rm -f "$REC"; reset_state
for i in $(seq 1 25); do AL --event stuck --id "h$i" --reason x; done
eq "$(grep -c '"osascript"' "$REC")" "20" "rate: 20 notices per hour"
eq "$(grep -c '"logger"' "$REC")" "25" "rate: journal never limited"
export TF_WATCH_NOW=$((1800100000+3601)); AL --event stuck --id h99 --reason x
eq "$(grep -c '"osascript"' "$REC")" "21" "rate: window slides after 1 h"
# failures never raise: usage error is 6, unwritable state is still rc 0
rc=0; AL --event 2>/dev/null || rc=$?; eq "$rc" "6" "alert usage rc 6"
rm -f "$REC"; reset_state; chmod 500 "$TF_STATE"
rc=0; AL --event stuck --id u1 --reason x 2>/dev/null || rc=$?
chmod 700 "$TF_STATE"; eq "$rc" "0" "alert with unwritable state: rc 0"
unset TF_WATCH_ALERT_RUN TF_WATCH_ALERT_OS XDG_RUNTIME_DIR TF_WATCH_NOW

# ---- review fixes: F4 one shared mask, F5 alert masks cmd0 and reason, F12 alert never blocks the loop
HK="$D/plugins/tierflow/hooks/tf-hook.py"; TA="$D/plugins/tierflow/bin/tf-watch-advise"
cat > "$WT/mask.py" <<'PYEOF'
import importlib.machinery, importlib.util, re, sys
paths = sys.argv[1:4]
bad = []
def chk(name, ok):
    if not ok:
        bad.append(name)
blocks = []
for p in paths:
    t = open(p, encoding="utf-8").read()
    a, b = t.find("# tf-mask:begin"), t.find("# tf-mask:end")
    blocks.append(t[a:b] if a >= 0 and b > a else "")
chk("mask block present in all three", all(blocks))
chk("mask block identical in all three", len(set(blocks)) == 1)
ns = {"re": re}
try:
    exec(blocks[0], ns)
    shared = ns["mask_secrets"]
except Exception as e:  # noqa: BLE001
    shared = None
    chk("mask block runs: %s" % e, False)
def load(name, p):
    l = importlib.machinery.SourceFileLoader(name, p); s = importlib.util.spec_from_loader(name, l)
    m = importlib.util.module_from_spec(s); l.exec_module(m); return m
mods = [load("m%d" % i, p).mask for i, p in enumerate(paths)]
B64 = "Zm9vYmFyYmF6cXV4" * 3
HEX = "0123456789abcdef" * 2
SECRET = [
    ("DB_PASSWORD=hunter2xyz run", "hunter2xyz"), ("PGPASSWORD=abc12345 psql", "abc12345"),
    ("MY_API_KEY: kkk999vvv", "kkk999vvv"), ("AUTH_TOKEN='s3cr3t val'", "s3cr3t"),
    ("SECRET_X=abc;y", "abc"), ("pass=hunter2xy", "hunter2xy"), ("passwd=hunter2xy", "hunter2xy"),
    ("credential=hunter2xy", "hunter2xy"), ("Key=hunter2xy", "hunter2xy"),
    ('{"password": "p4ss w0rd!"}', "p4ss"), ('{"api_key":"abcdefgh"}', "abcdefgh"), ('{"db_pass": 12345678}', "12345678"),
    ("--password hunter2zz go", "hunter2zz"), ("--token tok123abc", "tok123abc"), ("--api-key=tok123abc", "tok123abc"),
    ("Authorization: Bearer abcdef123456", "abcdef123456"), ("Bearer abcdef123456", "abcdef123456"),
    ("Basic dXNlcjpwYXNzd29yZA==", "dXNlcjpwYXNzd29yZA"), ("https://bob:pw123abc@host/x", "pw123abc"),
    ("sk-abcdefghij1234", "abcdefghij"), ("ghp_abcdefghijkl123", "abcdefghijkl"), ("gho_abcdefghijkl123", "abcdefghijkl"),
    ("xoxb-1234-abcdef", "abcdef"), ("AKIAABCDEFGHIJKLMNOP", "ABCDEFGHIJKLMNOP"), ("x " + HEX + " y", HEX), ("x " + B64 + " y", B64),
]
KEEP = ["building project 12 of 40", "state=running", "3 passed, 1 failed", "tests passed: 12",
        "src/app/components/Button.tsx:12:5 error", "basic usage of the tool", "duration=12s retries=3"]
for fn, name in [(shared, "shared")] + list(zip(mods, ("triage-mod", "advise-mod", "hook-mod"))):
    if fn is None:
        continue
    for text, secret in SECRET:
        out = fn(text)
        chk("%s masks %r -> %r" % (name, text, out), secret not in out)
    for text in KEEP:
        chk("%s keeps %r -> %r" % (name, text, fn(text)), fn(text) == text)
for text, _ in SECRET + [(k, 0) for k in KEEP]:
    outs = {f(text) for f in mods}
    chk("three masks agree on %r: %r" % (text, outs), len(outs) == 1)
print("PASS" if not bad else "FAIL: " + "; ".join(bad[:6]))
PYEOF
out="$(python3 -I "$WT/mask.py" "$TT" "$TA" "$HK" 2>&1 | tail -3)"
eq "$out" "PASS" "F4 one shared mask in triage, advise and hook"

# F5: the alert masks cmd0 and reason before journal and desktop
reset_state
REC5="$WT/rec5"; rm -f "$REC5"; export TF_WATCH_ALERT_RUN="$REC5" TF_WATCH_ALERT_OS=macos
python3 -I "$TT" alert --event stuck --id m1 --cmd0 'DB_PASSWORD=hunter2secret' --reason 'failed: token=abcd1234efgh now' >/dev/null 2>&1 || true
case "$(cat "$REC5" 2>/dev/null)" in *hunter2secret*|*abcd1234efgh*) echo "FAIL: F5 alert leaked a secret: $(cat "$REC5")"; exit 1;; *) ok;; esac
eq "$(wc -l < "$REC5" | tr -d ' ')" "2" "F5 alert still journals and notifies"
unset TF_WATCH_ALERT_RUN TF_WATCH_ALERT_OS

# F12: desktop notifiers are detached; the journal call has a 2 s timeout; the rate lock waits 0.5 s
mkdir -p "$WT/fakebin"
for f in notify-send osascript logger; do printf '#!/bin/sh\nsleep 5\n' > "$WT/fakebin/$f"; chmod +x "$WT/fakebin/$f"; done
cat > "$WT/slow.py" <<'PYEOF'
import fcntl, importlib.machinery, importlib.util, os, sys, time
bad = []
def chk(name, ok):
    if not ok:
        bad.append(name)
l = importlib.machinery.SourceFileLoader("tri", sys.argv[1]); s = importlib.util.spec_from_loader("tri", l)
t = importlib.util.module_from_spec(s); l.exec_module(t)
os.environ["PATH"] = sys.argv[2] + ":" + os.environ["PATH"]
os.environ["DBUS_SESSION_BUS_ADDRESS"] = "unix:path=/x"
os.environ["TF_WATCH_ALERT_OS"] = "linux"
t0 = time.time(); t.alert({"event": "stuck", "id": "s1", "cmd0": "make", "reason": "x"}); d1 = time.time() - t0
chk("linux alert returns at once (%.1fs)" % d1, d1 < 1.5)
os.environ["TF_WATCH_ALERT_OS"] = "macos"
t0 = time.time(); t.alert({"event": "stuck", "id": "s2", "cmd0": "make", "reason": "x"}); d2 = time.time() - t0
chk("macos alert bounded by the 2 s logger timeout (%.1fs)" % d2, d2 < 3.5)
fd = open(os.path.join(t.watch_dir(), "alert-rate.lock"), "a"); fcntl.flock(fd, fcntl.LOCK_EX)
t0 = time.time(); r = t.rate_ok("s3", time.time()); d3 = time.time() - t0
chk("busy rate lock: skip after 0.5 s (%.1fs, %r)" % (d3, r), d3 < 1.5 and r is False)
print("PASS" if not bad else "FAIL: " + "; ".join(bad))
PYEOF
reset_state
out="$(python3 -I "$WT/slow.py" "$TT" "$WT/fakebin" 2>/dev/null | tail -3)"
eq "$out" "PASS" "F12 alert never blocks"

kill "$WT_SRV" 2>/dev/null; wait "$WT_SRV" 2>/dev/null || true
export TF_STATE="$WT_OLD_STATE"; if [ -n "$WT_OLD_TEST" ]; then export TF_TEST="$WT_OLD_TEST"; else unset TF_TEST; fi
rm -rf "$WT"
[ -z "${WT_STANDALONE:-}" ] || echo "v19-watch-triage: all $n checks passed"
true
