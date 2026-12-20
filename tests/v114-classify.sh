#!/usr/bin/env bash
# TierFlow 1.14 clash classifier checks (tf-classify, units/jobs.json). Fixture items only: no inventory, no network.
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"
[ -n "${TFT-}" ] || trap 'rm -rf "$W"' EXIT
export TF_TEST=1 TF_STATE="$W/state" HOME="$W/home"
mkdir -p "$HOME" "$TF_STATE"
: > "$TF_STATE/.tf-test-marker"  # tf_gate: seams need the marker on throwaway state
python3 "$D/tests/fixtures/v114-classify/t.py" "$D" "$W"
