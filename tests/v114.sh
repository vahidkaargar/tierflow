# TierFlow 1.14 checks. Sourced by tests/run.sh (uses its D, TF_STATE, ok, eq, has). Sources every tests/v114-*.sh in name order.
for _v114 in "$D"/tests/v114-*.sh; do [ -f "$_v114" ] && . "$_v114"; done
unset _v114
