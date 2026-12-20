# TierFlow 1.11 arbiter skill + threat model doc checks. Standalone: bash tests/v111-skills.sh (or sourced by a runner with D, ok, has).
# No network, no claude CLI.
if ! command -v ok >/dev/null 2>&1; then
  set -euo pipefail
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; n=0; standalone=1
  ok(){ n=$((n+1)); }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
fi
SKF="$D/plugins/tierflow/skills/arbiter/SKILL.md"
DOC="$D/docs/specs/2026-12-19-tierflow-1.11-switches.md"
for f in "$SKF" "$DOC"; do
  [ -f "$f" ] && ok || { echo "FAIL: $f missing"; exit 1; }
  if grep -qE "(~/|/home/|/Users/|[A-Za-z0-9._-]+@[A-Za-z0-9-]+\.[a-z]+)" "$f"; then echo "FAIL: path or e-mail in $f"; exit 1; fi; ok
done
[ "$(sed -n 1p "$SKF")" = "---" ] && ok || { echo "FAIL: arbiter: no frontmatter"; exit 1; }
nm="$(sed -n '2,/^---$/p' "$SKF" | sed -n 's/^name: //p')"
[ "$nm" = "arbiter" ] && ok || { echo "FAIL: arbiter: name is [$nm]"; exit 1; }
desc="$(sed -n '2,/^---$/p' "$SKF" | sed -n 's/^description: //p')"
w="$(printf '%s' "$desc" | wc -w | tr -d ' ')"
[ -n "$desc" ] && [ "$w" -le 25 ] && ok || { echo "FAIL: arbiter: description words=$w"; exit 1; }
[ "$(wc -l < "$SKF")" -le 60 ] && ok || { echo "FAIL: arbiter skill over 60 lines"; exit 1; }
sk="$(cat "$SKF")"
for k in "ask" "decide" "verify" "settle" "check plan|step|handoff" "WRONG" "WHY" "FIX" "MINDSET" "needs work" "waiting on a switch" "Never argue with a switch" "tf-land" "second opinion" "rc 11" "floor"; do has "$sk" "$k" "skill: $k"; done
dc="$(cat "$DOC")"
for sw in merge-main merge-integration deploy delete force-push wipe-logs spend; do has "$dc" "| $sw |" "doc: switch $sw"; done
for k in "careful" "normal" "autopilot" "Threat model" "Fail closed" "Owner-only" "ALL ON" "Backstop" "branch protection" \
         "base64" "curl" "double-forked" "systemd-run" "Makefile" "64 KB" "fake \`tf-land\`" "git\` found on PATH" "forged ledger" \
         "direct push while a switch is off" "spend cap tamper" "not checked against the ledger" "fix is planned" "terminal" \
         "no ancestor process named claude" "the floor" "damage limit"; do
  has "$(printf '%s' "$dc" | tr 'A-Z' 'a-z')" "$(printf '%s' "$k" | tr 'A-Z' 'a-z')" "doc: $k"
done
rows="$(grep -c '^| [0-9]* |' "$DOC" || true)"
[ "$rows" -ge 9 ] && ok || { echo "FAIL: blind-spot rows=$rows"; exit 1; }
# every blind-spot row has risk, mitigation and backstop (5 cells + borders)
bad="$(grep '^| [0-9]* |' "$DOC" | awk -F'|' 'NF!=7 || $4 ~ /^ *$/ || $5 ~ /^ *$/ || $6 ~ /^ *$/ {print}' | head -1)"
[ -z "$bad" ] && ok || { echo "FAIL: incomplete row: $bad"; exit 1; }
[ -z "${standalone:-}" ] || echo "v111-skills: $n checks passed"
