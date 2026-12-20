# TierFlow 1.11 checks. Sourced by tests/run.sh (uses its D, TF_STATE, ok, eq, has). Sources every tests/v111-*.sh in name order.
for _v111 in "$D"/tests/v111-*.sh; do [ -f "$_v111" ] || continue; tf_pre "$_v111"; . "$_v111" >"$_tf_o" 2>&1; tf_post "$_v111"; done
unset _v111
