#!/usr/bin/env bash
# TierFlow 1.14 takeover and removal checks (bin/tf-takeover). Fake HOME worlds only: no network, no real claude, gh, crontab.
# The apply step needs a real terminal: the test runs it under a pseudo terminal (python pty).
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"
[ -n "${TFT-}" ] || trap 'rm -rf "$W"' EXIT
export TF_TEST=1 PYTHONDONTWRITEBYTECODE=1 TF_STATE="$W/state0" HOME="$W/home0"
mkdir -p "$HOME" "$TF_STATE"
: > "$TF_STATE/.tf-test-marker"
unset CLAUDECODE
python3 "$D/tests/fixtures/v114-takeover/t.py" "$D" "$W"
