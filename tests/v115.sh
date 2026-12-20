# TierFlow 1.15 checks (the real lock). Sourced by tests/run.sh (uses its D, ok, eq, has) after v114.sh and before v11x.sh.
# Each v115-*.sh sets its own HOME, git config, traps and exit codes, so each runs as its own process with a clean environment
# (empty HOME, CI=1, no TF_* variable); its own check count is added to the runner's count. Standalone use of each file still works.
for _v115 in v115-lock-hook v115-lockctl v115-install-dryrun v115-bypass; do
  _v115_home="$(mktemp -d)"
  _v115_out="$(env -i PATH="$PATH" HOME="$_v115_home" CI=1 bash "$D/tests/$_v115.sh" 2>&1)"; _v115_rc=$?
  rm -rf "$_v115_home"
  case "$_v115_out" in *"bad substitution"*) echo "FAIL: $_v115: bad substitution"; exit 1;; esac
  eq "$_v115_rc" "0" "$_v115 rc (output: $_v115_out)"
  has "$_v115_out" "$_v115" "$_v115 ran to its summary line"
  _v115_n="$(printf '%s\n' "$_v115_out" | sed -n 's/^'"$_v115"': .*(\{0,1\}\([0-9][0-9]*\) checks.*/\1/p' | tail -1)"
  case "$_v115_n" in ''|*[!0-9]*) echo "FAIL: $_v115: no check count in [$_v115_out]"; exit 1;; esac
  _v115_i=0; while [ "$_v115_i" -lt "$_v115_n" ]; do ok; _v115_i=$((_v115_i+1)); done
done
unset _v115 _v115_home _v115_out _v115_rc _v115_n _v115_i
