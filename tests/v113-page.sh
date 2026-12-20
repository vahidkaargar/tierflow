# TierFlow 1.13 tf-page checks (the full status page). Runs standalone (bash tests/v113-page.sh) or sourced by tests/v113.sh.
# Sandbox copy of the plugin bin with stub tf-collect and tf-units, temp state, fake clock, empty HOME. No network, no claude CLI.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  PG_STANDALONE=1
fi
PG="$(mktemp -d)"
PG_OLD_STATE="${TF_STATE-}"; PG_OLD_HOME="${HOME-}"; PG_OLD_NOW="${TF_NOW-}"; PG_OLD_COORD="${TF_COORD_DIR-}"; PG_OLD_TEST="${TF_TEST-}"; PG_OLD_DEC="${TF_DECISIONS_LOG-}"
NOW=1800000000
export HOME="$PG/home" TF_STATE="$PG/state" TF_TEST=1 TF_NOW=$NOW TZ=UTC TF_COORD_DIR="$PG/coord" TF_DECISIONS_LOG="$PG/dec.jsonl" PYTHONDONTWRITEBYTECODE=1
mkdir -p "$HOME" "$TF_STATE" "$PG/coord"; : > "$TF_STATE/.tf-test-marker"
cp -R "$D/plugins/tierflow/bin" "$PG/bin"
rm -f "$PG/bin/tf-collect" "$PG/bin/tf-units"
[ -f "$D/plugins/tierflow/bin/tf-page" ] && ok || { echo "FAIL: tf-page missing"; exit 1; }
P(){ python3 -I "$PG/bin/tf-page" "$@"; }
X='<script>alert(1)</script>'

# --- empty state: renders, optional parts say "not set up", no scripts
out="$(P render)"; eq "$?" "0" "render rc"
has "$out" "TierFlow" "text has the status line"
has "$out" "Needs you: nothing." "no needs"
has "$out" "Machines: not set up" "machines not set up"
has "$out" "Units: not set up" "units not set up"
has "$out" "Decided for you" "decided section"
has "$out" "Help rounds" "help section"
has "$out" "Paused jobs" "paused section"
has "$out" "Changed this week" "changed section"
html="$(P render --html)"; eq "$?" "0" "html rc"
has "$html" "default-src 'none'" "CSP"
has "$html" "<h2>Machines</h2>" "html machines heading"
has "$html" "not set up" "html says not set up"
js="$(P render --json)"; eq "$?" "0" "json rc"
printf '%s' "$js" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert d["machines"]["note"]=="not set up" and d["units"]["note"]=="not set up"' && ok || { echo "FAIL: json shape"; exit 1; }
P >/dev/null 2>&1; eq "$?" "6" "no args rc 6"
P render --bogus >/dev/null 2>&1; eq "$?" "6" "bad flag rc 6"
P nope >/dev/null 2>&1; eq "$?" "6" "unknown command rc 6"

# --- seed every section with hostile text
mkdir -p "$TF_STATE/missions/proj" "$TF_STATE/stop" "$TF_STATE/help/deep" "$TF_STATE/leases" "$TF_STATE/registry"
printf '{"id": "m1", "goal": "ship %s", "status": "DONE", "steps": {"s1": {"pr": "https://x.test/pr/1?a=1&b=<b>"}}}' "$X" > "$TF_STATE/missions/proj/m1.json"
touch -t 202701150800 "$TF_STATE/missions/proj/m1.json"
printf '{"reason": "stop <img src=x onerror=alert(2)>"}' > "$TF_STATE/stop/ALL"
printf '{"sid": "s-1", "key": "k1", "round": 2, "status": "ready", "line": "loop %s"}' "$X" > "$TF_STATE/help/k1.json"
printf '{"sid": "s-2", "key": "k2", "round": 3, "status": "running", "line": "deep"}' > "$TF_STATE/help/deep/k2.json"
mkdir -p "$TF_STATE/help/sid"; printf '{"round": 1}' > "$TF_STATE/help/sid/s-1.json"
printf '{"pauses": {"job-%s": {"waiting": "lead:L7", "resumed": false}, "done-job": {"waiting": "lead:L8", "resumed": 1}}}' "$X" > "$TF_STATE/leases/pauses.json"
printf '{"ts": %s, "id": "reg-9", "name": "alpha", "op": "promote %s"}\n' "$NOW" "$X" > "$TF_STATE/registry/CHANGELOG.jsonl"
printf '{"ts": 1000, "id": "reg-old", "name": "beta", "op": "old change"}\n' >> "$TF_STATE/registry/CHANGELOG.jsonl"
printf '{"id": "d1", "mode": "decide", "ts": %s, "question": "q", "chosen": "use %s", "confidence": 0.9, "verdict": "ok"}\n' "$NOW" "$X" > "$PG/dec.jsonl"
mkdir -p "$PG/work"
html="$(cd "$PG/work" && P render --html)"; eq "$?" "0" "seeded html rc"
case "$html" in *"<script"*) echo "FAIL: raw <script in page"; exit 1;; *) ok;; esac
case "$html" in *"<img"*) echo "FAIL: raw <img in page"; exit 1;; *) ok;; esac
case "$html" in *"<b>"*) echo "FAIL: raw <b> in page"; exit 1;; *) ok;; esac
if printf '%s' "$html" | grep -Eq '<[a-zA-Z][^>]*( on[a-z]+=| href=| src=)'; then echo "FAIL: script hook or link in a tag"; exit 1; fi; ok
has "$html" "&lt;script&gt;" "hostile text is escaped"
has "$html" "&lt;img" "stop reason escaped"
has "$html" "reg-9" "undo id shown"
case "$html" in *reg-old*) echo "FAIL: change older than a week shown"; exit 1;; *) ok;; esac
has "$html" "d1" "decision id shown"
has "$html" "lead:L7" "paused job waiting shown"
case "$html" in *done-job*) echo "FAIL: resumed pause shown"; exit 1;; *) ok;; esac
has "$html" "s-1" "help session shown"
has "$html" "s-2" "deep help session shown"
case "$html" in *"<h2>Machines</h2>"*"<h2>Units</h2>"*"<h2>Decided for you</h2>"*"<h2>Help rounds</h2>"*"<h2>Paused jobs</h2>"*"<h2>Changed this week</h2>"*) ok;; *) echo "FAIL: section order"; exit 1;; esac
text="$(cd "$PG/work" && P render)"
has "$text" "reg-9" "text shows undo id"
has "$text" "Paused jobs" "text paused heading"
echo "$html" | python3 -c '
import re,sys
h=sys.stdin.read()
assert "<script" not in h.lower()
bad=[t for t in re.findall(r"<([a-zA-Z0-9]+)", h) if t.lower() not in ("html","head","meta","title","style","body","h1","h2","p","ol","ul","li","br","span")]
assert not bad, bad
' && ok || { echo "FAIL: page uses a tag outside the allowed list"; exit 1; }

# --- write
path="$(cd "$PG/work" && P write)"; eq "$?" "0" "write rc"
eq "$path" "$TF_STATE/now.html" "write prints the path"
has "$(cat "$path")" "<!doctype html>" "written file is the page"
case "$(cat "$path")" in *"<script"*) echo "FAIL: written page has script"; exit 1;; *) ok;; esac

# --- stubs: machines and units
cat > "$PG/bin/tf-collect" <<'PYEOF'
def fleet_summary(now):
    return [{"alias": "mac1", "role": "worker", "state": "down"},
            {"alias": "laptop1", "role": "laptop", "state": "asleep"},
            {"alias": "hub", "role": "hub", "state": "up", "detail": "3 jobs"},
            {"alias": "<script>alert(3)</script>", "role": "worker", "state": "up"}]
PYEOF
cat > "$PG/bin/tf-units" <<'PYEOF'
#!/usr/bin/env python3
import json, sys
if sys.argv[1:] == ["list", "--json"]:
    print(json.dumps({"units": [{"name": "tf-watchd", "version": "1.13.0", "status": "ok"},
                                {"name": "<script>u</script>", "version": "1", "status": "unhealthy"}],
                      "invalid": ["tf-corrupt"]}))
PYEOF
chmod +x "$PG/bin/tf-units"
line_before="$(python3 -I "$PG/bin/tf" status --line)"
js="$(cd "$PG/work" && P render --json)"
html="$(cd "$PG/work" && P render --html)"
text="$(cd "$PG/work" && P render)"
has "$text" "mac1" "machine alias shown"
has "$text" "asleep" "asleep laptop shown as asleep"
has "$text" "laptop1" "laptop shown"
has "$text" "tf-watchd" "unit shown"
has "$text" "tf-corrupt" "invalid unit shown"
has "$html" "invalid" "invalid status shown in html"
case "$html" in *"<script"*) echo "FAIL: machine or unit text unescaped"; exit 1;; *) ok;; esac
has "$html" "&lt;script&gt;alert(3)" "machine alias escaped"
has "$html" "&lt;script&gt;u" "unit name escaped"
sl="$(printf '%s' "$js" | python3 -c 'import json,sys; print(json.load(sys.stdin)["status_line"])')"
eq "$sl" "$line_before" "the status line stays local: a down machine does not change it"
eq "$sl" "$(python3 -I "$PG/bin/tf" status --line)" "status line equals tf status --line"
has "$(printf '%s' "$html" | head -c 2000)" "$(printf '%s' "$sl" | python3 -c 'import html,sys; print(html.escape(sys.stdin.read().strip(), quote=True))')" "html h1 is the local line"

# --- broken collector or units do not break the page
cat > "$PG/bin/tf-collect" <<'PYEOF'
def fleet_summary(now):
    raise RuntimeError("boom")
PYEOF
printf '#!/usr/bin/env python3\nimport sys\nsys.exit(4)\n' > "$PG/bin/tf-units"
out="$(P render)"; eq "$?" "0" "broken parts: page still renders"
has "$out" "Machines: unavailable" "broken collector says unavailable"
has "$out" "Units: unavailable" "broken units say unavailable"
printf 'this is not python (' > "$PG/bin/tf-collect"
out="$(P render)"; eq "$?" "0" "unloadable collector: page still renders"
has "$out" "Machines: not set up" "unloadable collector says not set up"

# --- both-down incident from tf-health shows as a problem and a need
mkdir -p "$TF_STATE/watch"
echo installed > "$TF_STATE/watch/installed"
printf '{"ts": %s, "interval": 60}' "$((NOW-4000))" > "$TF_STATE/watch/heartbeat"
printf '{"ts": %s, "kind": "supervisor-gave-up"}\n' "$((NOW-100))" > "$TF_STATE/watch/incidents.jsonl"
out="$(P render)"; has "$out" "Problem: " "both-down shows as a problem"
printf '%s' "$(P render --json)" | python3 -c 'import json,sys; d=json.load(sys.stdin); assert any("background watcher" in n["text"] for n in d["needs"])' && ok || { echo "FAIL: both-down not in needs"; exit 1; }

# --- hygiene
if grep -E '\b(bind|listen|socketserver|http\.server)\b' "$D/plugins/tierflow/bin/tf-page" >/dev/null; then echo "FAIL: tf-page opens a socket"; exit 1; fi; ok
if grep -E 'urllib|http\.client|requests|socket|<script' "$D/plugins/tierflow/bin/tf-page" >/dev/null; then echo "FAIL: tf-page uses the network or emits scripts"; exit 1; fi; ok

rm -rf "$PG"
[ -n "$PG_OLD_STATE" ] && export TF_STATE="$PG_OLD_STATE" || unset TF_STATE
[ -n "$PG_OLD_HOME" ] && export HOME="$PG_OLD_HOME" || unset HOME
[ -n "$PG_OLD_NOW" ] && export TF_NOW="$PG_OLD_NOW" || unset TF_NOW
[ -n "$PG_OLD_COORD" ] && export TF_COORD_DIR="$PG_OLD_COORD" || unset TF_COORD_DIR
[ -n "$PG_OLD_TEST" ] && export TF_TEST="$PG_OLD_TEST" || unset TF_TEST
[ -n "$PG_OLD_DEC" ] && export TF_DECISIONS_LOG="$PG_OLD_DEC" || unset TF_DECISIONS_LOG
unset PYTHONDONTWRITEBYTECODE
[ -z "${PG_STANDALONE-}" ] || echo "v113-page: $n checks ok"
