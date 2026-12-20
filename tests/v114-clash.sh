#!/usr/bin/env bash
# TierFlow 1.14 live clash catch checks (hooks/tf-clash.py). Temp state only: no network, no claude CLI.
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"
[ -n "${TFT-}" ] || trap 'rm -rf "$W"' EXIT
export TF_TEST=1 TF_STATE="$W/state" HOME="$W/home" PYTHONDONTWRITEBYTECODE=1
mkdir -p "$HOME" "$TF_STATE"
: > "$TF_STATE/.tf-test-marker"  # tf_gate: seams need the marker on throwaway state
[ -f "$D/plugins/tierflow/hooks/tf-clash.py" ] || { echo "FAIL: tf-clash.py missing"; exit 1; }
python3 "$D/tests/fixtures/v114-clash/t.py" "$D" "$W"
