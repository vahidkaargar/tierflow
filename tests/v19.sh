# TierFlow 1.9 checks. Sourced by tests/run.sh (uses its D, TF_STATE, ok, eq, has). Sources every tests/v19-*.sh in name order.
for _v19 in "$D"/tests/v19-*.sh; do [ -f "$_v19" ] || continue; tf_pre "$_v19"; . "$_v19" >"$_tf_o" 2>&1; tf_post "$_v19"; done
unset _v19
