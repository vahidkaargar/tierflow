# TierFlow 1.12 study checks: tf-outcomes, tf-study-daily, tf-study-weekly. Runs standalone (bash tests/v112-study.sh)
# or sourced by tests/v112.sh. Temp state, temp repos, empty HOME, CI=1. No network, no claude CLI.
if ! command -v ok >/dev/null 2>&1; then
  n=0
  ok(){ n=$((n+1)); }
  eq(){ [ "$1" = "$2" ] || { echo "FAIL: $3: got [$1] want [$2]"; exit 1; }; ok; }
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
  SY_STANDALONE=1
fi
SY="$(mktemp -d)"
SY_OLD_STATE="${TF_STATE-}"; SY_OLD_HOME="${HOME-}"
export TF_TEST=1 TF_STATE="$SY/state" HOME="$SY/home" PYTHONDONTWRITEBYTECODE=1 CI=1
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
mkdir -p "$TF_STATE" "$HOME"
for f in tf-outcomes tf-study-daily tf-study-weekly; do
  [ -f "$D/plugins/tierflow/bin/$f" ] || { echo "FAIL: $f missing"; rm -rf "$SY"; exit 1; }
done
SY_OUT="$(python3 "$D/tests/fixtures/v112/study/t.py" "$D" "$SY" 2>&1)"; SY_RC=$?
[ "$SY_RC" = 0 ] || { echo "$SY_OUT"; echo "FAIL: study checks rc=$SY_RC"; rm -rf "$SY"; exit 1; }
SY_N="$(printf '%s\n' "$SY_OUT" | sed -n 's/^v112-study: \([0-9]*\) checks passed$/\1/p')"
[ -n "$SY_N" ] || { echo "$SY_OUT"; echo "FAIL: no pass line"; rm -rf "$SY"; exit 1; }
n=$((n+SY_N))
rm -rf "$SY"
if [ -n "$SY_OLD_STATE" ]; then export TF_STATE="$SY_OLD_STATE"; else unset TF_STATE; fi
if [ -n "$SY_OLD_HOME" ]; then export HOME="$SY_OLD_HOME"; fi
if [ -n "${SY_STANDALONE-}" ]; then echo "v112-study: $n checks passed"; fi
