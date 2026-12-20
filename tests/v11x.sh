#!/usr/bin/env bash
# TierFlow 1.11-1.14 cross-cutting checks. Sourced by tests/run.sh (uses its D, TF_STATE, ok, eq, has), after v114.sh.
# v11x-daemon.sh is written to be sourced: it saves and restores TF_STATE and TF_TEST. Sourced here, once.
# v11x-canary.sh sets its own HOME, TF_STATE and EXIT trap and calls exit, so it runs as its own process with a clean
# environment (empty HOME is set by the script itself, CI=1). Standalone use of either file still works.
tf_pre "$D/tests/v11x-daemon.sh"; . "$D/tests/v11x-daemon.sh" >"$_tf_o" 2>&1; tf_post "$D/tests/v11x-daemon.sh"
_x_out="$(env -i PATH="$PATH" CI=1 bash "$D/tests/v11x-canary.sh" 2>&1)"; _x_rc=$?
case "$_x_out" in *"bad substitution"*) echo "FAIL: v11x-canary: bad substitution"; exit 1;; esac
eq "$_x_rc" "0" "v11x-canary rc (output: $_x_out)"
has "$_x_out" "v11x-canary: " "v11x-canary ran to its summary line"
unset _x_out _x_rc
