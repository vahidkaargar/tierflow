# TierFlow 1.8 J2 checks: JADE gate in tf-mission. Runs standalone (bash tests/v18-gate.sh) or sourced by tests/run.sh.
# No network, no real jev: the command is a stub set through TF_JADE_CMD.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  J2_STANDALONE=1
fi
J2="$(mktemp -d)"
J2_OLD_STATE="${TF_STATE-}"; J2_OLD_CMD="${TF_JADE_CMD-}"; J2_OLD_TEST="${TF_TEST-}"
export TF_TEST=1
export TF_STATE="$J2/state"; mkdir -p "$TF_STATE"
JM="$D/plugins/tierflow/bin/tf-mission"
GM(){ python3 -I "$JM" "$@" 2>&1; }
STUB="$J2/stub.sh"
cat > "$STUB" <<"STUBEOF"
#!/bin/bash
# writes a marker file on every run, exits with $STUB_RC
echo ran >> "$J2_MARK"
echo "$*" >> "$J2_MARK.args"
echo "{\"stub\": true}"
exit "${STUB_RC:-0}"
STUBEOF
chmod +x "$STUB"
export J2_MARK="$J2/marker" TF_JADE_CMD="$STUB"
printf "UNIQEVIDWORD raw output line\n" > "$J2/ev.txt"
gpc=0
gnew(){ gpc=$((gpc+1)); GP="gp$gpc"; GMP="$(python3 -I "$JM" new "goal for gate" --project "$GP")"; }
gget(){ python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); print(eval(sys.argv[2]))' "$GMP" "$1"; }
gjade(){ printf '{"gate": "%s"}' "$1" > "$TF_STATE/jade.json"; }
LEDGER="$TF_STATE/metrics/ledger.jsonl"

# accept: step passes, log line, note
gjade auto; gnew; rm -f "$J2_MARK"
rc=0; out="$(STUB_RC=0 GM step S1 pass --evidence "$J2/ev.txt" --note work --project "$GP")" || rc=$?
eq "$rc" "0" "accept rc"
eq "$(gget 'm["steps"]["S1"]["state"]')" "pass" "accept: step passes"
has "$(gget 'm["steps"]["S1"]["note"]')" "jade=accept" "accept: note"
has "$(gget '"\n".join(m["log"])')" "jade verify S1 accept" "accept: log line"
[ -f "$J2_MARK" ] && ok || { echo "FAIL: stub did not run"; exit 1; }
# reject and abstain fail the step, rc 4
for pair in 4:reject 3:abstain; do
  src="${pair%%:*}"; word="${pair#*:}"; gnew
  rc=0; out="$(STUB_RC=$src GM step S1 pass --evidence "$J2/ev.txt" --project "$GP")" || rc=$?
  eq "$rc" "4" "$word rc 4"
  eq "$(gget 'm["steps"]["S1"]["state"]')" "fail" "$word: step recorded as fail"
  has "$(gget 'm["steps"]["S1"]["note"]')" "jade gate: $word" "$word: note"
  has "$out" "JADE gate: $word: S1 not passed" "$word: message"
  has "$(gget '"\n".join(m["log"])')" "jade verify S1 $word" "$word: log line"
done
# DONE: reject keeps IN_PROGRESS; accept sets DONE
gnew
rc=0; out="$(STUB_RC=4 GM status DONE --evidence "$J2/ev.txt" --project "$GP")" || rc=$?
eq "$rc" "4" "DONE reject rc 4"; eq "$(gget 'm["status"]')" "IN_PROGRESS" "DONE reject: still IN_PROGRESS"
has "$out" "JADE gate: reject" "DONE reject: message"
rc=0; out="$(STUB_RC=0 GM status DONE --evidence "$J2/ev.txt" --risk high --project "$GP")" || rc=$?
eq "$rc" "0" "DONE accept rc"; eq "$(gget 'm["status"]')" "DONE" "DONE accept: status DONE"
has "$(gget '"\n".join(m["log"])')" "jade verify DONE accept" "DONE accept: log line"
# unavailable: stub 5 and missing binary continue with note
gnew
rc=0; STUB_RC=5 GM step S1 pass --evidence "$J2/ev.txt" --project "$GP" >/dev/null || rc=$?
eq "$rc" "0" "stub 5 rc 0"; eq "$(gget 'm["steps"]["S1"]["state"]')" "pass" "stub 5: step passes"
has "$(gget 'm["steps"]["S1"]["note"]')" "jade=unavailable" "stub 5: note"
gnew
rc=0; TF_JADE_CMD=/nonexistent GM step S1 pass --evidence "$J2/ev.txt" --project "$GP" >/dev/null || rc=$?
eq "$rc" "0" "missing binary rc 0"; eq "$(gget 'm["steps"]["S1"]["state"]')" "pass" "missing binary: step passes"
has "$(gget 'm["steps"]["S1"]["note"]')" "jade=unavailable" "missing binary: note"
# invalid: rc 6, state unchanged
gnew; GM step S1 doing --project "$GP" >/dev/null
rc=0; STUB_RC=6 GM step S1 pass --evidence "$J2/ev.txt" --project "$GP" >/dev/null || rc=$?
eq "$rc" "6" "stub 6 rc 6"; eq "$(gget 'm["steps"]["S1"]["state"]')" "doing" "stub 6: step state unchanged"
rc=0; GM step S1 pass --evidence "$J2/nope.txt" --project "$GP" >/dev/null || rc=$?
eq "$rc" "6" "missing evidence file rc 6"; eq "$(gget 'm["steps"]["S1"]["state"]')" "doing" "missing evidence file: state unchanged"
# DONE invalid
rc=0; STUB_RC=6 GM status DONE --evidence "$J2/ev.txt" --project "$GP" >/dev/null || rc=$?
eq "$rc" "6" "DONE stub 6 rc 6"; eq "$(gget 'm["status"]')" "IN_PROGRESS" "DONE stub 6: unchanged"
# gate off: stub never runs, no log line
gjade off; gnew; rm -f "$J2_MARK"
rc=0; GM step S1 pass --evidence "$J2/ev.txt" --project "$GP" >/dev/null || rc=$?
eq "$rc" "0" "off rc 0"; eq "$(gget 'm["steps"]["S1"]["state"]')" "pass" "off: step passes"
[ ! -e "$J2_MARK" ] && ok || { echo "FAIL: stub ran with gate off"; exit 1; }
case "$(gget '"\n".join(m["log"])')" in *jade*) echo "FAIL: jade log line with gate off"; exit 1;; *) ok;; esac
# gate on without evidence: rc 6; with evidence works
gjade on; gnew; GM step S1 doing --project "$GP" >/dev/null
rc=0; GM step S1 pass --project "$GP" >/dev/null || rc=$?
eq "$rc" "6" "on without evidence rc 6"; eq "$(gget 'm["steps"]["S1"]["state"]')" "doing" "on without evidence: unchanged"
rc=0; GM status DONE --project "$GP" >/dev/null || rc=$?
eq "$rc" "6" "on DONE without evidence rc 6"
GM step S1 fail --project "$GP" >/dev/null; eq "$(gget 'm["steps"]["S1"]["state"]')" "fail" "on: non-pass states need no evidence"
# auto without evidence: passes, skipped logged (jade available)
gjade auto; gnew
rc=0; GM step S1 pass --project "$GP" >/dev/null || rc=$?
eq "$rc" "0" "auto no evidence rc 0"; eq "$(gget 'm["steps"]["S1"]["state"]')" "pass" "auto no evidence: passes"
has "$(gget '"\n".join(m["log"])')" "jade skipped" "auto no evidence: skipped logged"
# missing and broken jade.json behave as auto
rm -f "$TF_STATE/jade.json"; gnew
rc=0; GM step S1 pass --project "$GP" >/dev/null || rc=$?; eq "$rc" "0" "no jade.json: no evidence passes"
has "$(gget '"\n".join(m["log"])')" "jade skipped" "no jade.json: auto"
printf '{broken' > "$TF_STATE/jade.json"; gnew
rc=0; GM step S1 pass --project "$GP" >/dev/null || rc=$?; eq "$rc" "0" "broken jade.json: no evidence passes"
has "$(gget '"\n".join(m["log"])')" "jade skipped" "broken jade.json: auto"
printf '{"gate": "weird"}' > "$TF_STATE/jade.json"; gnew
rc=0; GM step S1 pass --project "$GP" >/dev/null || rc=$?; eq "$rc" "0" "unknown gate value: auto"
# step done is gated like pass
gjade auto; gnew
rc=0; out="$(STUB_RC=4 GM step S1 done --evidence "$J2/ev.txt" --project "$GP")" || rc=$?
eq "$rc" "4" "done reject rc 4"; eq "$(gget 'm["steps"]["S1"]["state"]')" "fail" "done reject: not done"
has "$out" "JADE gate: reject: S1 not passed" "done reject: message"
rc=0; STUB_RC=3 GM step S1 done --evidence "$J2/ev.txt" --project "$GP" >/dev/null || rc=$?; eq "$rc" "4" "done abstain rc 4"
rc=0; STUB_RC=0 GM step S1 done --evidence "$J2/ev.txt" --project "$GP" >/dev/null || rc=$?
eq "$rc" "0" "done accept rc 0"; eq "$(gget 'm["steps"]["S1"]["state"]')" "done" "done accept: state done"
has "$(gget 'm["steps"]["S1"]["note"]')" "jade=accept" "done accept: note"
gjade on; gnew; GM step S1 doing --project "$GP" >/dev/null
rc=0; GM step S1 done --project "$GP" >/dev/null || rc=$?
eq "$rc" "6" "on: done without evidence rc 6"; eq "$(gget 'm["steps"]["S1"]["state"]')" "doing" "on: done without evidence unchanged"
# error (any rc but 0,3,4,5,6,2, or a signal) refuses while the gate is active, raw rc kept
gjade auto
for src in 1 9 139; do
  gnew; rm -rf "$TF_STATE/metrics"
  rc=0; out="$(STUB_RC=$src GM step S1 pass --evidence "$J2/ev.txt" --project "$GP")" || rc=$?
  eq "$rc" "4" "error rc $src: step refused rc 4"; eq "$(gget 'm["steps"]["S1"]["state"]')" "fail" "error rc $src: step not passed"
  has "$out" "JADE gate: error: S1 not passed" "error rc $src: message"
  has "$(gget '"\n".join(m["log"])')" "jade verify S1 error rc=$src" "error rc $src: log has raw rc"
  has "$(grep '"src": "jade"' "$LEDGER")" '"result": "error"' "error rc $src: ledger result"
  rc=0; STUB_RC=$src GM step S1 done --evidence "$J2/ev.txt" --project "$GP" >/dev/null || rc=$?; eq "$rc" "4" "error rc $src: done refused"
  rc=0; STUB_RC=$src GM status DONE --evidence "$J2/ev.txt" --project "$GP" >/dev/null || rc=$?
  eq "$rc" "4" "error rc $src: DONE refused"; eq "$(gget 'm["status"]')" "IN_PROGRESS" "error rc $src: mission not DONE"
done
gjade on; gnew
rc=0; STUB_RC=1 GM step S1 pass --evidence "$J2/ev.txt" --project "$GP" >/dev/null || rc=$?; eq "$rc" "4" "on: error refuses"
gjade off; gnew
rc=0; STUB_RC=1 GM step S1 pass --evidence "$J2/ev.txt" --project "$GP" >/dev/null || rc=$?; eq "$rc" "0" "off: error does not gate"
gjade auto
# ledger: one src=jade row per call, no claim or evidence text
gjade auto; rm -rf "$TF_STATE/metrics"; gnew
STUB_RC=0 GM step S1 pass --evidence "$J2/ev.txt" --note "UNIQNOTEWORD" --project "$GP" >/dev/null || true
STUB_RC=4 GM step S2 pass --evidence "$J2/ev.txt" --project "$GP" >/dev/null || true
cnt="$(grep -c '"src": "jade"' "$LEDGER" || true)"; eq "$cnt" "2" "ledger: one src=jade row per call"
has "$(grep '"src": "jade"' "$LEDGER")" '"kind": "jade-verify"' "ledger: kind"
has "$(grep '"src": "jade"' "$LEDGER")" '"result": "reject"' "ledger: result word"
cnt="$(cat "$LEDGER" "${GMP%.json}.md" "$GMP" | grep -c UNIQEVIDWORD || true)"; eq "$cnt" "0" "no evidence text in ledger or mission"
cnt="$(grep -c UNIQEVIDWORD "$LEDGER" || true)"; eq "$cnt" "0" "no evidence text in ledger"
cnt="$(grep -c 'goal for gate' "$LEDGER" || true)"; eq "$cnt" "0" "no claim text in ledger"

# item 7: a gate refusal stores no --verify/--merged/--worker-verified; --verify pass needs a pass/done call
gjade auto; gnew; GM step S1 doing --project "$GP" >/dev/null
rc=0; GM step S1 doing --verify pass --project "$GP" >/dev/null || rc=$?
eq "$rc" "6" "--verify pass on a doing call refused"; eq "$(gget 'm["steps"]["S1"].get("verify","")')" "" "verify not stored on doing"
rc=0; GM step S1 fail --verify pass --project "$GP" >/dev/null || rc=$?; eq "$rc" "6" "--verify pass on a fail call refused"
rc=0; GM step S1 fail --verify fail --project "$GP" >/dev/null || rc=$?; eq "$rc" "0" "--verify fail on a fail call allowed"
for src in 4 3 1; do
  gnew
  rc=0; STUB_RC=$src GM step S1 pass --evidence "$J2/ev.txt" --verify pass --merged yes --worker-verified yes --project "$GP" >/dev/null || rc=$?
  eq "$rc" "4" "refusal rc $src: rc 4"
  eq "$(gget 'm["steps"]["S1"].get("verify","")')" "" "refusal rc $src: verify not stored"
  eq "$(gget 'm["steps"]["S1"].get("merged","")')" "" "refusal rc $src: merged not stored"
  eq "$(gget 'm["steps"]["S1"].get("wverified","")')" "" "refusal rc $src: worker-verified not stored"
done
gnew
rc=0; STUB_RC=0 GM step S1 pass --evidence "$J2/ev.txt" --verify pass --merged yes --worker-verified yes --project "$GP" >/dev/null || rc=$?
eq "$rc" "0" "accept with fields rc 0"; eq "$(gget 'm["steps"]["S1"]["verify"]')" "pass" "accept: verify stored"
eq "$(gget 'm["steps"]["S1"]["merged"]')" "yes" "accept: merged stored"; eq "$(gget 'm["steps"]["S1"]["wverified"]')" "yes" "accept: wverified stored"
gnew
rc=0; STUB_RC=5 GM step S1 done --evidence "$J2/ev.txt" --verify pass --project "$GP" >/dev/null || rc=$?
eq "$rc" "0" "unavailable with verify rc 0"; eq "$(gget 'm["steps"]["S1"]["verify"]')" "pass" "unavailable: verify stored"
gjade off; gnew
rc=0; GM step S1 done --verify pass --project "$GP" >/dev/null || rc=$?
eq "$rc" "0" "gate off: verify pass allowed"; eq "$(gget 'm["steps"]["S1"]["verify"]')" "pass" "gate off: verify stored"
gjade auto; gnew
rc=0; GM step S1 pass --verify pass --project "$GP" >/dev/null || rc=$?
eq "$rc" "0" "auto without evidence (skipped): verify pass allowed"
gjade on; gnew
rc=0; GM step S1 pass --verify pass --project "$GP" >/dev/null || rc=$?
eq "$rc" "6" "on without evidence: verify pass refused"; eq "$(gget 'm["steps"].get("S1",{}).get("verify","")')" "" "on without evidence: verify not stored"
gjade auto
# item 8: the claim comes only from the stored accept text; --accept on a pass/done call is refused
gnew; GM step S1 doing --accept "STOREDACCEPT ok" --project "$GP" >/dev/null; rm -f "$J2_MARK.args"
STUB_RC=0 GM step S1 pass --evidence "$J2/ev.txt" --note "NOTECLAIMWORD" --project "$GP" >/dev/null
has "$(cat "$J2_MARK.args")" "STOREDACCEPT" "claim uses the stored accept"
case "$(cat "$J2_MARK.args")" in *NOTECLAIMWORD*) echo "FAIL: claim has the note"; exit 1;; *) ok;; esac
gnew; rm -f "$J2_MARK.args"
STUB_RC=0 GM step S1 pass --evidence "$J2/ev.txt" --note "NOTECLAIMWORD" --project "$GP" >/dev/null
case "$(cat "$J2_MARK.args")" in *NOTECLAIMWORD*) echo "FAIL: claim has the note"; exit 1;; *) ok;; esac
has "$(cat "$J2_MARK.args")" "the step is done" "claim falls back to the step"
for st in pass done; do
  gnew; rm -f "$J2_MARK"
  rc=0; GM step S1 $st --evidence "$J2/ev.txt" --accept "FORGEDACCEPT" --project "$GP" >/dev/null || rc=$?
  eq "$rc" "6" "--accept on a $st call refused"; [ ! -e "$J2_MARK" ] && ok || { echo "FAIL: gate ran on refused --accept"; exit 1; }
  eq "$(gget 'm["steps"].get("S1",{}).get("accept","")')" "" "--accept on $st: not stored"
done
gjade off; gnew
rc=0; GM step S1 pass --accept "x" --project "$GP" >/dev/null || rc=$?; eq "$rc" "0" "gate off: --accept on pass kept (1.7)"
eq "$(gget 'm["steps"]["S1"]["accept"]')" "x" "gate off: accept stored"
gjade auto; gnew
rc=0; GM step S1 done --accept "y" --project "$GP" >/dev/null || rc=$?; eq "$rc" "0" "auto without evidence: --accept kept (1.7)"
gjade on; gnew
rc=0; GM step S1 pass --accept "z" --project "$GP" >/dev/null || rc=$?; eq "$rc" "6" "on: --accept on pass refused"
gjade auto
# item 5: secrets are redacted from every stored text
RP(){ gpc="r$RANDOM$RANDOM"; GP="gp$gpc"; GMP="$(python3 -I "$JM" new "goal for gate" --project "$GP")"; GM step S1 doing --note "$1" --project "$GP" >/dev/null; gget '"\n".join(str(v) for v in m["steps"]["S1"].values())'; }
for pair in '{"password": "FAKEPW1"}' 'AWS_SECRET_ACCESS_KEY=FAKEAWS1' 'Authorization: Basic ZmFrZXVzZXI6ZmFrZXB3' \
            'url postgres://fakeuser:FAKEPW2@db.example/x' 'DB_PASS=FAKEPW3' 'jwt eyJmYWtlaGRy.ZmFrZXBheWxvYWQ.ZmFrZXNpZw' \
            "{'token': 'FAKETOK4'}" 'api_key: FAKEKEY5' 'DB_PASSWORD="FAKE PW6"'; do
  v="$(RP "$pair")"
  for bad in FAKEPW1 FAKEAWS1 ZmFrZXVzZXI6ZmFrZXB3 FAKEPW2 FAKEPW3 ZmFrZXBheWxvYWQ FAKETOK4 FAKEKEY5 PW6; do
    case "$pair" in *"$bad"*) case "$v" in *"$bad"*) echo "FAIL: secret survives [$bad] in [$v]"; exit 1;; esac;; esac
  done; ok
done
case "$(RP 'tokens=1200 pass ok password reset done')" in *"tokens=1200"*"pass ok"*"password reset"*) ok;; *) echo "FAIL: red() over-redacts plain notes"; exit 1;; esac
v="$(RP "$(printf 'before\n-----BEGIN RSA PRIVATE KEY-----\nFAKEPEMBODY1\nFAKEPEMBODY2\n-----END RSA PRIVATE KEY-----\nafter')")"
case "$v" in *FAKEPEMBODY*|*BEGIN*) echo "FAIL: PEM survives [$v]"; exit 1;; *) ok;; esac
has "$v" "before" "PEM: text before kept"; has "$v" "after" "PEM: text after kept"
v="$(RP "$(printf 'x\n-----BEGIN PRIVATE KEY-----\nFAKEPEMTAIL1')")"
case "$v" in *FAKEPEMTAIL*) echo "FAIL: cut PEM survives"; exit 1;; *) ok;; esac

export TF_STATE="$J2_OLD_STATE"; [ -n "$J2_OLD_CMD" ] && export TF_JADE_CMD="$J2_OLD_CMD" || unset TF_JADE_CMD
unset J2_MARK; [ -n "$J2_OLD_TEST" ] && export TF_TEST="$J2_OLD_TEST" || unset TF_TEST
rm -rf "$J2"
[ -n "${J2_STANDALONE:-}" ] && echo "v18-gate: all $n checks passed"
true
