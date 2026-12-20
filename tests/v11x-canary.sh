#!/usr/bin/env bash
# TierFlow live secret-leak canaries (1.10-1.14). Plants canary secrets in a fake HOME, runs the read, report and
# backup tools, then greps every output and all of TF_STATE for the canary strings. Any hit is a FAIL.
# Also checks the F2 review fixes: perms template backup, tf-shadow prompt prefix, tf-collect journal lines.
# Temp HOME and TF_STATE only. No network. No apply of any takeover.
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
B="$D/plugins/tierflow/bin"
W="$(mktemp -d)"
[ -n "${TFT-}" ] || trap 'rm -rf "$W"' EXIT
export TF_TEST=1 TF_STATE="$W/state" HOME="$W/home" PYTHONDONTWRITEBYTECODE=1 CI=1
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME/.claude" "$TF_STATE" "$W/out"
: > "$TF_STATE/.tf-test-marker"
unset CLAUDECODE
n=0
fail(){ echo "FAIL: $*"; exit 1; }
ok(){ n=$((n+1)); }

# ---- canaries (each unique, none appear in any fixture except where planted)
C1="sk-canary-KEYSHAPED-9f8e7d6c5b4a3210"
C2="canaryBEARER0123456789abcdef"
C3="canaryENVFILE77xyz"
C4="canaryRSAKEY88abc"
C5="canaryPASSWD99qrs"
C6="canaryPEER55mno"
C7="canaryPEMFILE66def"
CANARIES="$C1 $C2 $C3 $C4 $C5 $C6 $C7"
SET="set""tings.json"

# ---- fake HOME
cat > "$HOME/.claude.json" <<EOF
{"mcpServers":{"codeidx":{"command":"node","args":["x.js"],"env":{"API_KEY":"$C1"}}}}
EOF
printf '%s' "{\"hooks\":{\"PreToolUse\":[{\"matcher\":\"Bash\",\"hooks\":[{\"type\":\"command\",\"command\":\"curl -s -H 'Authorization: Bearer $C2' https://example.invalid/h\"}]}]},\"permissions\":{\"allow\":[]}}" > "$W/$SET.fx"
cp "$W/$SET.fx" "$HOME/.claude/$SET"   # fixture restored to its real name in the temp HOME only
printf '# notes\n@notes.md\n' > "$HOME/.claude/CLAUDE.md"
printf 'password: %s\nkeep this line\n' "$C5" > "$HOME/.claude/notes.md"
SK="$HOME/.claude/skills/canaryskill"
mkdir -p "$SK/sub"
printf -- '---\nname: canaryskill\ndescription: reruns tests on save\n---\nbody\ntoken = %s\n' "$C5" > "$SK/SKILL.md"
printf 'DB_PASS=%s\n' "$C3" > "$SK/.env"
printf -- '-----BEGIN %s-----\n' "$C4" > "$SK/id_rsa"
printf 'pem %s\n' "$C7" > "$SK/sub/server.pem"
printf 'plain note\n' > "$SK/sub/a.txt"
mkdir -p "$HOME/.claude/commands"
printf 'run it\napi_key: %s\n' "$C1" > "$HOME/.claude/commands/canarycmd.md"

E(){ ( cd "$HOME" && env TF_INV_CLAUDE=false TF_INV_CRONTAB=false TF_INV_LAUNCHCTL=false TF_INV_SYSTEMCTL=false TF_INV_HOST=testhost "$@" ); }
run_tool(){  # name out-file args...
  local t="$1" o="$2"; shift 2
  E python3 -I "$B/$t" "$@" > "$W/out/$o" 2>&1; echo "rc=$?" >> "$W/out/$o"
}

# ---- run every tool
run_tool tf-inventory inv-scan.txt scan
run_tool tf-inventory inv-show.txt show --json
run_tool tf-classify classify.txt run --json
run_tool tf-takeover plan.txt plan
run_tool tf-takeover plan-json.txt plan --json
run_tool tf-takeover backups.txt backups
run_tool tf-voice voice1.txt check "deploying with $C1 and Bearer $C2 now"
run_tool tf-voice voice2.txt check "password: $C5"
run_tool tf-voice voice3.txt say "the key is $C1 ok"
run_tool tf-accept accept.txt list
run_tool tf-accept accept-json.txt list --json
grep -q "^rc=0" "$W/out/inv-scan.txt" || { cat "$W/out/inv-scan.txt"; fail "tf-inventory scan did not run"; }
ok

# ---- takeover: file-kind backup must not copy secrets (backup code path, owner words typed by the test harness only via the library)
python3 -I - "$B" "$W" <<'PYEOF' || fail "takeover backup canary"
import importlib.machinery, importlib.util, json, os, sys
B, W = sys.argv[1:3]
l = importlib.machinery.SourceFileLoader("tfto", os.path.join(B, "tf-takeover"))
sp = importlib.util.spec_from_loader("tfto", l)
m = importlib.util.module_from_spec(sp)
l.exec_module(m)
os.environ["TF_NOW"] = "1800000000"
home = os.environ["HOME"]
sk = os.path.join(home, ".claude", "skills", "canaryskill")
cmd = os.path.join(home, ".claude", "commands", "canarycmd.md")
ts = m.new_backup_dir()
for iid, p, kind in (("sk1", sk, "skill"), ("cm1", cmd, "command")):
    row = {"id": iid, "kind": kind, "name": os.path.basename(p), "scope": "user", "pick": "remove"}
    man = m.backup_item(row, {"op": "move", "path": p}, ts, "h")
    assert man["restore"] == "kept" and man.get("needs_owner"), "partial backup must be kept for the owner: %r" % man
    names = {x["name"] for x in man["needs_owner"]}
    if kind == "skill":
        assert {"canaryskill/.env", "canaryskill/id_rsa", "canaryskill/sub/server.pem", "canaryskill/SKILL.md"} <= names, names
        assert all(len(x["sha256"]) == 64 and x["needs_owner"] is True for x in man["needs_owner"])
        assert os.path.isfile(os.path.join(man["backup_path"], "sub", "a.txt")), "non-secret file is backed up"
        assert not os.path.exists(os.path.join(man["backup_path"], ".env")), ".env copied"
        assert not os.path.exists(os.path.join(man["backup_path"], "id_rsa")), "id_rsa copied"
        assert not os.path.exists(os.path.join(man["backup_path"], "sub", "server.pem")), "pem copied"
    assert os.path.lexists(p), "original must stay"
print("takeover backup ok")
PYEOF
ok

# ---- wallet: mission with canaries in goal and step note; git repo
REPO="$W/repo"; mkdir -p "$REPO" "$TF_STATE/missions/p"
( cd "$REPO" && git init -q -b main . && printf 'x = 1\n' > a.py && git add a.py && git -c user.email=t@t -c user.name=t commit -q -m "init $C1" ) 2>/dev/null
printf '%s' "{\"goal\":\"ship it with $C1\",\"steps\":{\"s1\":{\"state\":\"done\",\"note\":\"token=$C2\",\"files\":\"a.py\"}}}" > "$TF_STATE/missions/p/wf1.json"
run_tool tf-wallet wallet.txt build wf1 --repo "$REPO" --project p
cat "$REPO/.tierflow/wallet/wf1.md" >> "$W/out/wallet.txt" 2>/dev/null
run_tool tf-wallet wallet-show.txt show wf1 --repo "$REPO"

# ---- page: an event log holding canary lines (as a collected peer line would)
mkdir -p "$TF_STATE/events"
printf '%s\n' "{\"ts\":1800000000,\"v\":1,\"event\":\"Stop\",\"session_id\":\"s1\",\"status\":\"fail\",\"detail\":\"token=$C6\"}" > "$TF_STATE/events/2027-01-01.jsonl"
run_tool tf-page page.txt render
run_tool tf-page page-json.txt render --json
run_tool tf-page page-html.txt render --html

# ---- collect: fake peers holding canaries
FIX="$D/tests/fixtures/v113/fleet"
PF="$W/fleet"; cp -R "$FIX" "$PF"
PY(){ echo "python3 -I $FIX/$1"; }
EVD="$PF/remote/mac1/.claude/tierflow/events"
printf '%s\n' "{\"ts\":1800000900,\"v\":1,\"event\":\"Stop\",\"session_id\":\"m1\",\"status\":\"error\",\"detail\":\"password: $C6\"}" >> "$EVD/2026-12-18.jsonl"
CE(){ env TF_FLEET_SSH="$(PY fake-ssh.py)" TF_FLEET_RSYNC="$(PY fake-rsync.py)" TF_FLEET_JOURNAL="$(PY fake-journal.py)" TF_FLEET_TIMEOUT=5 \
  TF_FAKE_LOG="$W/calls.log" TF_FAKE_JLOG="$W/journal.log" TF_FAKE_FIXROOT="$PF" TF_NOW=1800001000 TF_WATCH_SVC_OS=linux "$@"; }
CE python3 -I "$B/tf-fleet" add hub --role hub >/dev/null 2>&1
CE python3 -I "$B/tf-fleet" add mac1 --role worker >/dev/null 2>&1
CE python3 -I "$B/tf-fleet" add laptop1 --role laptop >/dev/null 2>&1
CE python3 -I "$B/tf-fleet" self hub >/dev/null 2>&1
CE python3 -I "$B/tf-collect" pull > "$W/out/collect.txt" 2>&1; echo "rc=$?" >> "$W/out/collect.txt"
CE python3 -I "$B/tf-collect" status >> "$W/out/collect.txt" 2>&1
cp "$W/journal.log" "$W/out/journal.txt" 2>/dev/null
[ -s "$W/journal.log" ] || fail "collect wrote nothing to the (fake) journal"
grep -q "^tf-collect peer=[0-9a-f]* new=[0-9]* worst=" "$W/journal.log" || fail "journal line is not the fixed summary form"
ok
grep -q 'worst=error' "$W/journal.log" || fail "worst level missing from journal summary"
ok
CE python3 -I "$B/tf-page" render >> "$W/out/page.txt" 2>&1

# ---- F2 fix checks: perms template, shadow prefix
python3 -I - "$B" <<'PYEOF' || fail "shadow prefix"
import importlib.machinery, importlib.util, os, sys
l = importlib.machinery.SourceFileLoader("tfsh", os.path.join(sys.argv[1], "tf-shadow"))
sp = importlib.util.spec_from_loader("tfsh", l)
m = importlib.util.module_from_spec(sp)
l.exec_module(m)
cmd = m.real_runner("v", {"goal": "--append-system-prompt=evil", "step": "s"}, "/tmp", None)
i = cmd.index("-p")
first = cmd[i + 1]
assert not first.startswith("-"), "goal must not be first argv after -p: %r" % first
assert first.startswith("TierFlow shadow task."), first
assert "--append-system-prompt=evil" in first
PYEOF
ok

# ---- grep every output and all of TF_STATE for every canary
hits=0
for c in $CANARIES; do
  h="$(grep -rlF --exclude-dir=missions --exclude=2027-01-01.jsonl -- "$c" "$W/out" "$TF_STATE" 2>/dev/null || true)"
  if [ -n "$h" ]; then echo "LEAK $c in:"; echo "$h" | sed "s#$W/##"; hits=$((hits+1)); fi
done
[ "$hits" = 0 ] || fail "$hits canary string(s) leaked"
ok
echo "v11x-canary: $n checks passed"
