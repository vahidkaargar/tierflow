#!/usr/bin/env bash
# TierFlow 1.14 self-improvement unit checks (bin/tf-improve). Temp repos and state only: no network, no claude CLI.
# git push, gh and claude are stubs on PATH. Never touches the real repo.
D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
W="$(mktemp -d)"
[ -n "${TFT-}" ] || trap 'rm -rf "$W"' EXIT
export TF_TEST=1 TF_STATE="$W/state" HOME="$W/home" PYTHONDONTWRITEBYTECODE=1
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 CI=1
unset GIT_AUTHOR_NAME GIT_AUTHOR_EMAIL GIT_COMMITTER_NAME GIT_COMMITTER_EMAIL  # a parent run.sh exports them; they would override tf-improve's -c identity
mkdir -p "$HOME" "$TF_STATE"
: > "$TF_STATE/.tf-test-marker"  # tf_gate: seams need the marker on throwaway state
[ -f "$D/plugins/tierflow/bin/tf-improve" ] || { echo "FAIL: tf-improve missing"; exit 1; }
python3 "$D/tests/fixtures/v114-improve/t.py" "$D" "$W"
