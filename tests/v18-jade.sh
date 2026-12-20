# TierFlow 1.8 J1 checks: tf-jade. Runs standalone (bash tests/v18-jade.sh) or sourced by tests/run.sh.
# No network, no real jev: the command is a stub set through TF_JADE_CMD.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  J18_STANDALONE=1
fi
J18="$(mktemp -d)"; J18_OLD_TEST="${TF_TEST-}"
export TF_TEST=1
JB="$D/plugins/tierflow/bin/tf-jade"
TJ(){ python3 -I "$JB" "$@" 2>&1; }
STUB="$J18/stub.sh"
cat > "$STUB" <<"STUBEOF"
#!/bin/bash
# records args and the size of the --state-file; exits with $STUB_RC; optional sleep
echo "$*" > "$J18_REC"
prev=""
for a in "$@"; do [ "$prev" = "--state-file" ] && wc -c < "$a" | tr -d " " > "$J18_REC.size"; [ "$prev" = "-o" ] && echo "$a" >> "$J18_REC.opts"; prev="$a"; done
[ -n "$STUB_SLEEP" ] && sleep "$STUB_SLEEP"
echo "{\"stub\": true}"
exit "${STUB_RC:-0}"
STUBEOF
chmod +x "$STUB"
export J18_REC="$J18/rec"
printf "raw output line\n" > "$J18/ev.txt"
export TF_JADE_CMD="$STUB"

# rc map
for pair in 0:accept:0 3:abstain:3 4:reject:4 5:unavailable:5 6:invalid:6 2:invalid:6 7:error:7 1:error:7 255:error:7; do
  src="${pair%%:*}"; rest="${pair#*:}"; word="${rest%%:*}"; want="${rest#*:}"
  rc=0; out="$(STUB_RC=$src TJ verify --claim "c" --evidence-file "$J18/ev.txt")" || rc=$?
  eq "$rc" "$want" "stub rc $src gives rc $want"
  has "$out" "JADE $word" "stub rc $src prints $word"
done
# missing binary
rc=0; out="$(TF_JADE_CMD=/nonexistent TJ verify --claim c --evidence-file "$J18/ev.txt")" || rc=$?
eq "$rc" "5" "missing binary is rc 5"; has "$out" "JADE unavailable" "missing binary word"
# timeout
rc=0; out="$(STUB_SLEEP=5 TF_JADE_TIMEOUT=1 TJ verify --claim c --evidence-file "$J18/ev.txt")" || rc=$?
eq "$rc" "5" "timeout is rc 5"
# background child holding stdout must not turn a reject into a timeout
BGSTUB="$J18/bg.sh"
cat > "$BGSTUB" <<"BGEOF"
#!/bin/bash
sleep 20 &
echo '{"stub": true}'
exit 4
BGEOF
chmod +x "$BGSTUB"
t0=$SECONDS; rc=0; out="$(TF_JADE_CMD="$BGSTUB" TF_JADE_TIMEOUT=10 TJ verify --claim c --evidence-file "$J18/ev.txt")" || rc=$?
eq "$rc" "4" "bg child: reject is rc 4"; has "$out" "JADE reject" "bg child: word reject"
[ $((SECONDS-t0)) -lt 8 ] && ok || { echo "FAIL: bg child call took $((SECONDS-t0))s"; exit 1; }
# a killed command (signal) is error, not unavailable
SIGSTUB="$J18/sig.sh"
cat > "$SIGSTUB" <<"SGEOF"
#!/bin/bash
kill -9 $$
SGEOF
chmod +x "$SIGSTUB"
rc=0; out="$(TF_JADE_CMD="$SIGSTUB" TJ verify --claim c --evidence-file "$J18/ev.txt")" || rc=$?
eq "$rc" "7" "signal is rc 7"; has "$out" "JADE error" "signal word error"
# timeout word
rc=0; out="$(STUB_SLEEP=5 TF_JADE_TIMEOUT=1 TJ verify --claim c --evidence-file "$J18/ev.txt")" || rc=$?
has "$out" "JADE unavailable" "timeout word"
# bad evidence
: > "$J18/empty.txt"; mkdir -p "$J18/adir"
for f in "$J18/nope.txt" "$J18/empty.txt" "$J18/adir"; do
  rc=0; TJ verify --claim c --evidence-file "$f" >/dev/null || rc=$?
  eq "$rc" "6" "bad evidence file $(basename "$f") is rc 6"
done
rc=0; TJ verify --claim c >/dev/null || rc=$?; eq "$rc" "6" "missing --evidence-file is rc 6"
rc=0; TJ verify --evidence-file "$J18/ev.txt" >/dev/null || rc=$?; eq "$rc" "6" "missing --claim is rc 6"
rc=0; TJ verify --claim c --evidence-file "$J18/ev.txt" --risk bogus >/dev/null || rc=$?; eq "$rc" "6" "bad risk is rc 6"
# big evidence cut to 64 KiB; stub gets --state-file and --risk
head -c 204800 /dev/zero | tr "\0" "x" > "$J18/big.txt"
rm -f "$J18_REC.size"
TJ verify --claim c --evidence-file "$J18/big.txt" --risk high >/dev/null
sz="$(cat "$J18_REC.size")"; [ "$sz" -le 65536 ] && [ "$sz" -gt 0 ] && ok || { echo "FAIL: evidence size $sz"; exit 1; }
rec="$(cat "$J18_REC")"
has "$rec" "verify" "stub got verify"; has "$rec" "--state-file" "stub got --state-file"
has "$rec" "--risk high" "stub got --risk"; has "$rec" "--json" "stub got --json"
# claim cut to 400
long="$(head -c 900 /dev/zero | tr "\0" "q")"
TJ verify --claim "$long" --evidence-file "$J18/ev.txt" >/dev/null
q="$(tr ' ' '\n' < "$J18_REC" | grep -E '^q+$' | awk '{ n += length($0) } END { print n + 0 }')"; eq "$q" "400" "claim cut to 400 chars"
# choice
TJ choice --claim c --evidence-file "$J18/ev.txt" --option "opt-one" --option "opt-two" >/dev/null
rec="$(cat "$J18_REC")"
has "$rec" "choice" "stub got choice"; has "$rec" "-o opt-one" "choice -o A"; has "$rec" "-o opt-two" "choice -o B"
rm -f "$J18_REC.opts"
TJ choice --claim c --evidence-file "$J18/ev.txt" --option "opt-one" --option "A=alpha desc" >/dev/null
bad=0; while IFS= read -r v; do printf "%s" "$v" | grep -Eq '^[^=[:space:]]+=.+$' || bad=$((bad+1)); done < "$J18_REC.opts"
eq "$bad" "0" "every -o value is name=description"
want="$(printf "%s\n" "opt-one=opt-one" "A=alpha desc")"
eq "$(cat "$J18_REC.opts")" "$want" "plain option gets opt=opt, name=desc kept"
rm -f "$J18_REC"
rc=0; TJ choice --claim c --evidence-file "$J18/ev.txt" --option "bad name" --option B >/dev/null || rc=$?
eq "$rc" "6" "option name with a space is rc 6"
rc=0; TJ choice --claim c --evidence-file "$J18/ev.txt" --option "A=" --option B >/dev/null || rc=$?
eq "$rc" "6" "option with empty description is rc 6"
[ ! -e "$J18_REC" ] && ok || { echo "FAIL: stub ran for a refused option"; exit 1; }
rc=0; TJ choice --claim c --evidence-file "$J18/ev.txt" --option only >/dev/null || rc=$?
eq "$rc" "6" "choice with one option is rc 6"
# no evidence text on stdout
printf "SECRETWORD-ev\n" > "$J18/sec.txt"
out="$(TJ verify --claim c --evidence-file "$J18/sec.txt")"
case "$out" in *SECRETWORD*) echo "FAIL: evidence leaked"; exit 1;; *) ok;; esac
# available
rc=0; out="$(TJ available)" || rc=$?; eq "$rc" "0" "available with stub is rc 0"; has "$out" "jade=yes" "available prints jade=yes"
rc=0; out="$(TF_JADE_CMD= PATH=/usr/bin:/bin TJ available)" || rc=$?
if command -v jev >/dev/null 2>&1 && PATH=/usr/bin:/bin command -v jev >/dev/null 2>&1; then ok; else
  eq "$rc" "5" "available without command is rc 5"; has "$out" "jade=no" "available prints jade=no"; fi
rc=0; out="$(TF_JADE_CMD=/nonexistent TJ available)" || rc=$?; eq "$rc" "5" "available with dead stub is rc 5"
rc=0; TJ bogus >/dev/null || rc=$?; eq "$rc" "6" "unknown subcommand is rc 6"
# item 9: TF_JADE_CMD and TF_JADE_TIMEOUT count only when TF_TEST=1
mkdir -p "$J18/bin"
cat > "$J18/bin/jev" <<"JEVEOF"
#!/bin/bash
echo ran >> "$J18_REC.jev"
[ -n "$JEV_SLEEP" ] && sleep "$JEV_SLEEP"
echo "{}"
exit 0
JEVEOF
chmod +x "$J18/bin/jev"
rm -f "$J18_REC.jev"
rc=0; out="$(TF_TEST= TF_JADE_CMD="$STUB" STUB_RC=4 PATH="$J18/bin:/usr/bin:/bin" TJ verify --claim c --evidence-file "$J18/ev.txt")" || rc=$?
eq "$rc" "0" "no TF_TEST: TF_JADE_CMD ignored, jev on PATH used"; [ -s "$J18_REC.jev" ] && ok || { echo "FAIL: jev on PATH did not run"; exit 1; }
rc=0; out="$(TF_TEST= TF_JADE_CMD="$STUB" PATH="/usr/bin:/bin" TJ available)" || rc=$?
if PATH=/usr/bin:/bin command -v jev >/dev/null 2>&1; then ok; else eq "$rc" "5" "no TF_TEST: available ignores TF_JADE_CMD"; fi
rc=0; out="$(TF_TEST=0 TF_JADE_CMD="$STUB" PATH="$J18/bin:/usr/bin:/bin" TJ available)" || rc=$?
has "$out" "cmd=jev" "TF_TEST=0 is not test mode"
t0=$SECONDS; rc=0; out="$(TF_TEST= TF_JADE_TIMEOUT=1 JEV_SLEEP=3 PATH="$J18/bin:/usr/bin:/bin" TJ verify --claim c --evidence-file "$J18/ev.txt")" || rc=$?
eq "$rc" "0" "no TF_TEST: TF_JADE_TIMEOUT ignored (default timeout)"; [ $((SECONDS - t0)) -ge 3 ] && ok || { echo "FAIL: ran under 3 s"; exit 1; }
rc=0; out="$(TF_JADE_TIMEOUT=1 JEV_SLEEP=3 TF_JADE_CMD="$J18/bin/jev" TJ verify --claim c --evidence-file "$J18/ev.txt")" || rc=$?
eq "$rc" "5" "TF_TEST=1: TF_JADE_TIMEOUT honoured"
unset TF_JADE_CMD J18_REC
[ -n "$J18_OLD_TEST" ] && export TF_TEST="$J18_OLD_TEST" || unset TF_TEST
rm -rf "$J18"
[ -n "${J18_STANDALONE:-}" ] && echo "v18-jade: all $n checks passed"
true
