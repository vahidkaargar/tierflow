# TierFlow 1.13 checks. Sourced by tests/run.sh (uses its D, TF_STATE, ok, eq, has). Sources every tests/v113-*.sh in name order.
for _v113 in "$D"/tests/v113-*.sh; do [ -f "$_v113" ] || continue; tf_pre "$_v113"; . "$_v113" >"$_tf_o" 2>&1; tf_post "$_v113"; done
unset _v113
