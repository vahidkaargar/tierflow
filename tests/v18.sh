# TierFlow 1.8 checks. Sourced by tests/run.sh (uses its D, TF_STATE, ok, eq, has). Sources every tests/v18-*.sh in name order.
for _v18 in "$D"/tests/v18-*.sh; do [ -f "$_v18" ] || continue; tf_pre "$_v18"; . "$_v18" >"$_tf_o" 2>&1; tf_post "$_v18"; done
unset _v18
