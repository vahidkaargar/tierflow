# TierFlow 1.14 inventory collector checks (bin/tf-inventory). Runs standalone (bash tests/v114-inventory.sh) or sourced.
# Fake HOME fixtures only (tests/fixtures/v114-inventory, copied to a temp dir). No network, no real claude CLI.
# Fixture file names that a settings guard or a secret deny rule would block are stored with a .fx suffix and a _dot_
# prefix (_dot_claude -> .claude, _sx_ -> secrets); the setup step below restores the real names inside the temp copy.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  IV_STANDALONE=1
fi
IV="$(cd "$(mktemp -d)" && pwd -P)"   # real path: macOS /var is a symlink to /private/var and the inventory realpaths sources
IV_OLD_HOME="${HOME-}"; IV_OLD_STATE="${TF_STATE-}"; IV_OLD_TEST="${TF_TEST-}"
INV="$D/plugins/tierflow/bin/tf-inventory"
FXSRC="$D/tests/fixtures/v114-inventory"
[ -f "$INV" ] && ok || { echo "FAIL: tf-inventory missing"; exit 1; }
[ -d "$FXSRC" ] && ok || { echo "FAIL: fixtures missing"; exit 1; }

cat > "$IV/setup.py" <<'PYEOF'
import os, sys
src, dst = sys.argv[1], sys.argv[2]
TOP = {"home": "home", "proj": os.path.join("home", "proj"), "managed": "managed", "fakes": "fakes"}
def mapname(n):
    if n.endswith(".fx"):
        n = n[:-3]
    if n.startswith("_dot_"):
        n = "." + n[5:]
    if n == "_sx_":
        n = "secrets"
    return n
toks = {"@HOME@": os.path.join(dst, "home"), "@PROJ@": os.path.join(dst, "home", "proj"), "@FX@": dst}
for root, dirs, files in os.walk(src):
    rel = os.path.relpath(root, src)
    parts = [] if rel == "." else rel.split(os.sep)
    if not parts:
        continue
    parts = [mapname(p) for p in parts]
    base = TOP.get(os.path.relpath(root, src).split(os.sep)[0], parts[0])
    out = os.path.join(dst, base, *parts[1:])
    os.makedirs(out, exist_ok=True)
    for f in files:
        with open(os.path.join(root, f), "r", encoding="utf-8") as fh:
            t = fh.read()
        for k, v in toks.items():
            t = t.replace(k, v)
        with open(os.path.join(out, mapname(f)), "w", encoding="utf-8") as fh:
            fh.write(t)
PYEOF

# new_case NAME -> sets C to a fresh fake workspace
new_case(){
  C="$IV/$1"; mkdir -p "$C/state"
  python3 -I "$IV/setup.py" "$FXSRC" "$C" || { echo "FAIL: setup $1"; exit 1; }
}
# E cmd... : run a command inside the fake workspace C (project dir cwd, fake HOME, all seams on)
E(){
  ( mkdir -p "$C/state" && : > "$C/state/.tf-test-marker" && cd "$C/home/proj" && env HOME="$C/home" TF_STATE="$C/state" TF_TEST=1 TF_INV_MANAGED="$C/managed" TF_INV_HOST=testhost \
      TF_INV_CLAUDE="sh $C/fakes/claude.sh" TF_INV_CRONTAB="sh $C/fakes/crontab.sh" TF_INV_LAUNCHCTL="sh $C/fakes/launchctl.sh" \
      TF_INV_SYSTEMCTL="sh $C/fakes/systemctl.sh" "$@" )
}
inv(){ E python3 -I "$INV" "$@"; }

read -r -d '' PRE <<'PYEOF' || true
def it(kind, name=None, scope=None):
    return [i for i in items if i["kind"] == kind and (name is None or i["name"] == name) and (scope is None or i["scope"] == scope)]
def one(kind, name, scope=None):
    r = it(kind, name, scope)
    assert len(r) == 1, (kind, name, scope, len(r))
    return r[0]
PYEOF
# qa LABEL CODE : run CODE with items loaded from the case's items.json; must not raise
qa(){
  python3 -I -c 'import json,sys; d=json.load(open(sys.argv[1])); items=d["items"]; exec(sys.argv[2]); exec(sys.argv[3])' \
    "$C/state/inventory/items.json" "$PRE" "$2" >/dev/null 2>"$IV/qerr" && ok || { echo "FAIL: $1"; cat "$IV/qerr"; exit 1; }
}

# ---- case A: guard hook present, skills_cmd configured, full fixture
new_case a
for f in .claude/.env .claude/secrets/id_rsa .claude/secrets/server.pem .claude/settings.json; do
  [ -f "$C/home/$f" ] && ok || { echo "FAIL: fixture $f not restored"; exit 1; }
done
printf '{"skills_cmd":"sh %s/fakes/skills.sh"}' "$C" > "$C/state/inventory.json"
rc=0; inv check >/dev/null || rc=$?; eq "$rc" 10 "check before any scan is rc 10"
out="$(inv scan --quiet)"; rc=$?; eq "$rc" 0 "scan rc"; eq "$out" "" "scan --quiet prints nothing"
[ -f "$C/state/inventory/items.json" ] && ok || { echo "FAIL: items.json missing"; exit 1; }
[ -f "$C/state/inventory/cache.json" ] && ok || { echo "FAIL: cache.json missing"; exit 1; }
eq "$(python3 -I -c 'import os,sys; print(oct(os.stat(sys.argv[1]).st_mode & 0o777))' "$C/state/inventory/cache.json")" "0o600" "cache.json mode"
[ -f "$C/state/inventory/$(python3 -I -c 'import hashlib; print(hashlib.sha256(b"testhost").hexdigest()[:12])').json" ] && ok || { echo "FAIL: machine file missing"; exit 1; }

# all 11 kinds
qa "all 11 kinds found" 'k = {i["kind"] for i in items}; want = {"skill","plugin","hook","mcp","command","agent","monitor","rule","cron","launchd","systemd"}; assert want <= k, want - k'
# item shape and id
qa "item shape + id" 'import hashlib
for i in items:
    for f in ("id","kind","name","scope","source","does","touches","triggers","can_deny","seen_first","seen_last"):
        assert f in i, (i["name"], f)
    assert set(i["touches"]) == {"files","branches","ports","locks"}, i["name"]
    assert len(i["does"]) <= 120, i["name"]
    assert i["id"] == hashlib.sha256(("%s|%s|%s" % (i["kind"], i["scope"], i["name"])).encode()).hexdigest()[:12], i["name"]
assert len({i["id"] for i in items}) == len(items)'
# MCP: names, scopes, transport, basename, host+port, env key names only
qa "mcp memo" 'm = one("mcp","memo","user"); assert m["transport"]=="stdio" and m["command"]=="memo-server" and m["env_keys"]==["MEMO_API_TOKEN"], m'
qa "mcp remote" 'm = one("mcp","remote","user"); assert m["endpoint"]=="api.example.test:8443" and m["transport"]=="http" and m["env_keys"]==[], m'
qa "mcp scopes" 'one("mcp","localsrv","local"); one("mcp","projsrv","project"); one("mcp","plugsrv","plugin:demo"); assert one("mcp","projsrv")["touches"]["ports"]==["7777"]'
# hooks
qa "hook guard" 'h = one("hook","PreToolUse:Bash:skill-guard.sh","user"); assert h["can_deny"] is True and h["script"]=="skill-guard.sh" and len(h["cmd_hash"])==12 and h["event"]=="PreToolUse" and h["matcher"]=="Bash", h
assert {"type":"event","value":"PreToolUse"} in h["triggers"] and {"type":"matcher","value":"Bash"} in h["triggers"]'
qa "hook touches" 'h = one("hook","PostToolUse:Edit|Write:watch-tests.sh","user"); t = h["touches"]
assert "3333" in t["ports"] and "watch-branch" in t["branches"] and "~/.cache/watch.lock" in t["locks"] and "~/work/results.txt" in t["files"], t
assert not any((".env" in f) or ("id_rsa" in f) or (".pem" in f) for f in t["files"]), t'
qa "hook scopes" 'one("hook","SessionStart:*:tf-pulse.sh","tierflow"); one("hook","statusLine:status.sh","user"); one("hook","Stop:*:stop.sh","plugin:demo"); one("hook","PostToolUse:*:tf-pulse.py","tierflow"); one("hook","PreToolUse:Bash:policy.sh","managed"); one("hook","PostToolUse:Edit:fmt.sh","project")'
qa "hook unreadable script is unknown" 'h = one("hook","PostToolUse:*:tf-pulse.py","tierflow"); assert h["touches"]["files"]=="unknown", h["touches"]'
# plugins
qa "plugins" 'assert one("plugin","demo@mkt")["enabled"] is True and one("plugin","off@mkt")["enabled"] is False and one("plugin","tierflow@mkt")["enabled"] is True'
# commands, agents, monitors
qa "commands agents monitors" 'one("command","deploy","user"); one("command","ship","project"); one("command","lint","plugin:demo"); one("agent","reviewer","user"); one("agent","planner","project"); one("agent","helper","plugin:demo"); assert one("monitor","logwatch","plugin:demo")["triggers"]'
# rules + import hops + permissions
qa "rules" 'tx = [i["text"] for i in items if i["kind"]=="rule"]
assert any("Never push to main" in x for x in tx) and any("keep commits small" in x for x in tx) and any("Never share customer data" in x for x in tx)
assert not any("Plain note" in x for x in tx)
assert all(len(x) <= 200 for x in tx)'
qa "import hops capped at 4" 'tx = " ".join(i["text"] for i in items if i["kind"]=="rule")
for w in ("rule one","rule two","rule three","rule four"):
    assert w in tx, w
assert "rule five" not in tx'
qa "deny-listed import not read" 'assert not any("CNRY" in i["text"] for i in items if i["kind"]=="rule")'
qa "permissions as rules" 'r = [i for i in items if i["kind"]=="rule" and i.get("polarity")=="allow" and "git push --force" in i["text"]]; assert len(r)==1, r'
# cron / launchd / systemd
qa "cron" 'c = it("cron"); assert len(c)==2, c
w = [x for x in c if x["script"]=="watch-tests.sh"][0]
assert w["triggers"]==[{"type":"schedule","value":"*/5 * * * *"}] and "~/work/results.txt" in w["touches"]["files"] and "3333" in w["touches"]["ports"], w
assert any(x["script"]=="backup.sh" for x in c)'
qa "launchd" 'l = one("launchd","com.demo.watch"); assert l["env_keys"]==["DEMO_TOKEN"] and l["loaded"] is True, l
ty = {t["type"] for t in l["triggers"]}; assert {"watchpath","keepalive"} <= ty, ty
t = one("launchd","com.tierflow.watchd"); assert t["scope"]=="tierflow" and {"type":"schedule","value":"every 600s"} in t["triggers"], t'
qa "systemd" 's = one("systemd","backup.timer"); assert {"type":"schedule","value":"OnCalendar=daily"} in s["triggers"] and s["script"]=="backup.sh", s'
# skills via owner command
qa "skills via skills_cmd" 'assert d["skills_source"]=="cmd" and d["skills_note"]==""
one("skill","alpha","user"); one("skill","omega","user"); one("skill","beta","plugin:demo")
assert not it("skill","delta") and not it("skill","gamma")'
qa "home shown as ~" 'assert not any("'"$C"'/home" in i["source"] for i in items)'
qa "seen_first == seen_last on first scan" 'assert all(i["seen_first"]==i["seen_last"] for i in items)'

# no canary anywhere in state or stdout
out="$(inv show --json; inv show; inv diff; inv check)"
case "$out" in *CNRY_*) echo "FAIL: canary on stdout"; exit 1;; *) ok;; esac
inv scan >"$IV/scan.out"; case "$(cat "$IV/scan.out")" in *CNRY_*) echo "FAIL: canary in scan output"; exit 1;; *) ok;; esac
has "$(cat "$IV/scan.out")" "inventory:" "scan prints a summary"
if grep -rIl 'CNRY_' "$C/state" >/dev/null 2>&1; then echo "FAIL: canary in state"; grep -rIl 'CNRY_' "$C/state"; exit 1; fi; ok
has "$(inv show --kind mcp)" "memo" "show --kind"
case "$(inv show --kind mcp)" in *"hook "*) echo "FAIL: --kind leaks other kinds"; exit 1;; *) ok;; esac
# event
ls "$C/state/events/"*.jsonl >/dev/null 2>&1 && ok || { echo "FAIL: no tf.inventory event file"; exit 1; }
has "$(cat "$C/state/events/"*.jsonl)" '"event":"tf.inventory"' "tf.inventory event"

# ---- audit: opened paths, skill-folder listing
cat > "$IV/audit.py" <<'PYEOF'
import importlib.machinery, importlib.util, json, os, sys, time
inv, out, mode = sys.argv[1], sys.argv[2], sys.argv[3]
log = {"opens": [], "scans": []}
def hook(ev, args):
    try:
        if ev == "open" and isinstance(args[0], (str, bytes)):
            log["opens"].append(os.fsdecode(args[0]))
        elif ev in ("os.listdir", "os.scandir") and args and isinstance(args[0], (str, bytes)):
            log["scans"].append(os.fsdecode(args[0]))
    except Exception:
        pass
sys.addaudithook(hook)
ld = importlib.machinery.SourceFileLoader("tf_inv_t", inv)
sp = importlib.util.spec_from_loader("tf_inv_t", ld)
m = importlib.util.module_from_spec(sp)
ld.exec_module(m)
t0 = time.time()
if mode == "run":
    m.run_scan(now=int(time.time()), use_cli=False, quiet=True)
else:
    items = m.scan(now=1000, use_cli=True)
    log["n"] = len(items)
log["secs"] = round(time.time() - t0, 3)
json.dump(log, open(out, "w"))
PYEOF
cat > "$IV/chk.py" <<'PYEOF'
import json, re, sys
log = json.load(open(sys.argv[1])); root = sys.argv[2]; want = sys.argv[3]
deny = re.compile(r"(^\.env|\.env$|\.pem$|\.key$|^id_|credential|secret)", re.I)
bad = []
for p in log["opens"]:
    if p.startswith("/proc/") and "environ" in p:
        bad.append(p)
    if p.startswith(root):
        rel = p[len(root):].strip("/").split("/")
        if any(deny.search(x) for x in rel):
            bad.append(p)
assert not bad, "opened deny-list paths: %r" % bad
roots = [root + "/home/.claude/skills", root + "/home/proj/.claude/skills", root + "/home/.claude/plugins/cache/mkt/demo/1.0/skills"]
sk = [p for p in log["scans"] if any(p.rstrip("/").startswith(r) for r in roots)]
if want == "noscan":
    assert not sk, "scanned skill roots: %r" % sk
else:
    assert sk, "expected a skill root scan"
PYEOF
E python3 -I "$IV/audit.py" "$INV" "$IV/audit-a.json" lib && ok || { echo "FAIL: audit run a"; exit 1; }
python3 -I "$IV/chk.py" "$IV/audit-a.json" "$C" noscan && ok || { echo "FAIL: audit a (guard + skills_cmd)"; exit 1; }

# ---- case B: guard present, no skills_cmd -> manifests only, note
new_case b
rc=0; inv scan --quiet || rc=$?; eq "$rc" 0 "scan b rc"
qa "guard, no cmd: manifests only" 'assert d["skills_source"]=="manifests" and d["skills_note"]=="source unavailable, set skills_cmd", (d["skills_source"], d["skills_note"])
one("skill","beta","plugin:demo"); assert not it("skill","alpha") and not it("skill","delta") and not it("skill","gamma")'
E python3 -I "$IV/audit.py" "$INV" "$IV/audit-b.json" lib && python3 -I "$IV/chk.py" "$IV/audit-b.json" "$C" noscan && ok || { echo "FAIL: audit b (guard, no cmd)"; exit 1; }
has "$(inv scan)" "source unavailable, set skills_cmd" "scan prints the skills note"

# ---- case C: no guard hook -> one-level scan of skill roots
new_case c
python3 -I - "$C/home/.claude/settings.json" <<'PYEOF'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["hooks"].pop("PreToolUse"); json.dump(d, open(p, "w"))
PYEOF
rc=0; inv scan --quiet || rc=$?; eq "$rc" 0 "scan c rc"
qa "no guard: scandir finds skills" 'assert d["skills_source"]=="scan" and d["skills_note"]==""
one("skill","alpha","user"); one("skill","gamma","project"); one("skill","delta","plugin:demo"); one("skill","beta","plugin:demo")'
E python3 -I "$IV/audit.py" "$INV" "$IV/audit-c.json" lib && python3 -I "$IV/chk.py" "$IV/audit-c.json" "$C" scan && ok || { echo "FAIL: audit c (no guard)"; exit 1; }
printf '{"skills_scan":false}' > "$C/state/inventory.json"
rc=0; inv scan --quiet || rc=$?
qa "skills_scan false keeps the roots closed" 'assert d["skills_source"]=="manifests" and d["skills_note"]; assert not it("skill","alpha")'

# ---- case D: fast path, fingerprint, diff, seen_first, --cli
new_case d
inv scan --quiet; rc=0; inv check >/dev/null || rc=$?; eq "$rc" 0 "check after scan is rc 0"
python3 -I - "$C/home/.claude.json" <<'PYEOF'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["numStartups"] = 1234567; d["history"] = ["x" * 50] * 5; json.dump(d, open(p, "w"))
PYEOF
rc=0; inv check >/dev/null || rc=$?; eq "$rc" 0 "unrelated ~/.claude.json churn keeps rc 0"
python3 -I - "$C/home/.claude.json" <<'PYEOF'
import json, sys
p = sys.argv[1]; d = json.load(open(p)); d["mcpServers"]["extra"] = {"command": "/bin/extra"}; json.dump(d, open(p, "w"))
PYEOF
rc=0; inv check >/dev/null || rc=$?; eq "$rc" 10 "MCP change flips check to rc 10"
inv scan --quiet; rc=0; inv check >/dev/null || rc=$?; eq "$rc" 0 "rescan, check rc 0"
has "$(inv diff)" "+ mcp user extra" "diff shows the added server"
printf 'Never touch the vault folder.\n' >> "$C/home/proj/CLAUDE.md"
rc=0; inv check >/dev/null || rc=$?; eq "$rc" 10 "CLAUDE.md change flips check"
inv scan --quiet
printf '{"hooks":{}}' > "$C/home/proj/.claude/settings.local.json"
rc=0; inv check >/dev/null || rc=$?; eq "$rc" 10 "settings change flips check"
inv scan --quiet
t0=$(date +%s%N 2>/dev/null || echo 0)
for _ in 1 2 3 4 5 6 7 8 9 10; do inv check >/dev/null; done
t1=$(date +%s%N 2>/dev/null || echo 0)
if [ "$t0" != 0 ] && [ "${#t0}" -gt 12 ]; then [ $(( (t1 - t0) / 10000000 )) -lt 400 ] && ok || { echo "FAIL: check too slow: $(( (t1 - t0) / 10000000 )) ms avg x10"; exit 1; }; else ok; fi
# seen_first stays, seen_last moves
cat > "$IV/seen.py" <<'PYEOF'
import importlib.machinery, importlib.util, json, sys
ld = importlib.machinery.SourceFileLoader("tf_inv_s", sys.argv[1])
sp = importlib.util.spec_from_loader("tf_inv_s", ld)
m = importlib.util.module_from_spec(sp); ld.exec_module(m)
m.run_scan(now=5000, quiet=True)
m.run_scan(now=9000, quiet=True)
items = json.load(open(sys.argv[2]))["items"]
assert all(i["seen_first"] == 5000 and i["seen_last"] == 9000 for i in items), [(i["name"], i["seen_first"], i["seen_last"]) for i in items][:3]
assert isinstance(m.fingerprint()[0], str)
PYEOF
new_case g
E python3 -I "$IV/seen.py" "$INV" "$C/state/inventory/items.json" && ok || { echo "FAIL: seen_first/seen_last"; exit 1; }
# --cli adds plugins from the fake claude only with the flag
qa "no cli plugin without --cli" 'assert not it("plugin","cliplug@mkt")'
inv scan --quiet --cli
qa "cli plugin added with --cli" 'assert one("plugin","cliplug@mkt")["cli"] is True; assert len(it("plugin","demo@mkt"))==1 and len([i for i in items if i["kind"]=="plugin" and i["name"].startswith("demo")])==1'

# ---- case F: big CLAUDE.md + 500 cron lines, full scan under 5 s, fast path unchanged
new_case f
python3 -I - "$C/home/proj/CLAUDE.md" "$C/fakes/crontab.sh" <<'PYEOF'
import sys
with open(sys.argv[1], "a") as f:
    for i in range(80000):
        f.write("Always keep section %d short and tidy, never skip the checks.\n" % i)
with open(sys.argv[2], "w") as f:
    f.write("cat <<'EOF'\n")
    for i in range(500):
        f.write("%d * * * * sh /nonexistent/job%d.sh\n" % (i % 60, i))
    f.write("EOF\n")
PYEOF
[ "$(wc -c < "$C/home/proj/CLAUDE.md")" -gt 4500000 ] && ok || { echo "FAIL: big CLAUDE.md too small"; exit 1; }
E python3 -I "$IV/audit.py" "$INV" "$IV/audit-f.json" run && ok || { echo "FAIL: big scan run"; exit 1; }
python3 -I -c 'import json,sys; l=json.load(open(sys.argv[1])); assert l["secs"] < 5, l["secs"]' "$IV/audit-f.json" && ok || { echo "FAIL: big scan too slow"; cat "$IV/audit-f.json" | head -c 200; exit 1; }
qa "big scan: rule cap and cron count" 'assert len([i for i in items if i["kind"]=="rule" and i["name"].startswith("CLAUDE.md#")]) <= 600; assert len(it("cron"))==500, len(it("cron")); assert it("cron")[0]["touches"]["files"]=="unknown"'
rc=0; inv check >/dev/null || rc=$?; eq "$rc" 0 "fast path unchanged after big scan"

# ---- hygiene: no real home, no paths/hosts in the tool
for f in "$INV"; do
  if grep -En '/Users/|/home/[a-z]|\.ts\.net|trig_' "$f" >/dev/null 2>&1; then echo "FAIL: $f has a path or host"; exit 1; fi
  ok
done
if grep -rIl 'CNRY_' "$IV"/*/state >/dev/null 2>&1; then echo "FAIL: canary in a state dir"; exit 1; fi; ok

rm -rf "$IV"
if [ -n "$IV_OLD_STATE" ]; then export TF_STATE="$IV_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$IV_OLD_TEST" ]; then export TF_TEST="$IV_OLD_TEST"; else unset TF_TEST; fi
if [ -n "$IV_OLD_HOME" ]; then export HOME="$IV_OLD_HOME"; fi
unset IV PRE
if [ -n "${IV_STANDALONE-}" ]; then echo "v114-inventory: $n checks passed"; fi
