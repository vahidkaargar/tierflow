# TierFlow 1.10 checks. Sourced by tests/run.sh (uses its D, TF_STATE, ok, eq, has). Sources every tests/v110-*.sh in name order.
for _v110 in "$D"/tests/v110-*.sh; do [ -f "$_v110" ] || continue; tf_pre "$_v110"; . "$_v110" >"$_tf_o" 2>&1; tf_post "$_v110"; done
unset _v110
