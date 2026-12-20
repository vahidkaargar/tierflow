#!/usr/bin/env bash
# TierFlow 1.14 interface layer checks (bin/tf-iface I1-I4) and unit manifests. Temp kits and state only:
# no network, no claude CLI. Never touches the real repo or HOME.
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"
[ -n "${TFT-}" ] || trap 'rm -rf "$W"' EXIT
export TF_TEST=1 TF_STATE="$W/state" HOME="$W/home" TF_REPO="$W/repo" PYTHONDONTWRITEBYTECODE=1 CI=1
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$TF_STATE" "$TF_REPO"
: > "$TF_STATE/.tf-test-marker"  # tf_gate: seams need the marker on throwaway state
[ -f "$D/plugins/tierflow/bin/tf-iface" ] || { echo "FAIL: tf-iface missing"; exit 1; }
python3 -I "$D/tests/fixtures/v114-iface/t.py" "$D" "$W"
