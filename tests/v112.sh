# TierFlow 1.12 checks. Sourced by tests/run.sh (uses its D, TF_STATE, ok, eq, has). Sources every tests/v112-*.sh in name order.
for _v112 in "$D"/tests/v112-*.sh; do [ -f "$_v112" ] || continue; tf_pre "$_v112"; . "$_v112" >"$_tf_o" 2>&1; tf_post "$_v112"; done
unset _v112
