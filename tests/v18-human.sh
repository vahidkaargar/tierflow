# TierFlow 1.8 H1 checks: human steps template and run skill changes. Standalone: bash tests/v18-human.sh
if ! command -v ok >/dev/null 2>&1; then
  set -euo pipefail
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; n=0; standalone=1
  ok(){ n=$((n+1)); }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
fi
type no >/dev/null 2>&1 || no(){ case "$1" in *"$2"*) echo "FAIL: $3: [$1] has [$2]"; exit 1;; *) ok;; esac; }
HS="$D/plugins/tierflow/skills/run/human-steps.md"; RS="$D/plugins/tierflow/skills/run/SKILL.md"
BANNED_WORDS="ssh tailnet tailscale"
[ -f "$HS" ] && ok || { echo "FAIL: human-steps.md missing"; exit 1; }
t="$(cat "$HS")"
has "$t" "Expect:" "template Expect line"
has "$t" "Reply:" "template Reply line"
has "$t" "secret" "no-secrets rule"
has "$t" "request_secret" "vault prompt named"
has "$t" "terminal" "read-the-terminal rule"
no "$t" "Keeping copies" "sync section dropped"
[ "$(wc -l < "$HS")" -le 60 ] && ok || { echo "FAIL: human-steps.md over 60 lines"; exit 1; }
for w in $BANNED_WORDS; do
  if grep -qiw -- "$w" "$HS"; then echo "FAIL: banned word [$w] in human-steps.md"; exit 1; fi; ok
done
if grep -qE "(~/|/home/|/Users/|[A-Za-z0-9._-]+@[A-Za-z0-9-]+\.[a-z]+)" "$HS"; then echo "FAIL: path or e-mail in human-steps.md"; exit 1; fi; ok
s="$(cat "$RS")"
has "$s" "human-steps.md" "SKILL.md names human-steps.md"
has "$s" "S<n>/<m>" "SKILL.md status line format"
has "$s" "tf-tune rule list" "SKILL.md reads rules via the command"
no "$s" "learned-rules.md" "SKILL.md does not invite a direct read of the rules file"
has "$s" "step S<n> pass --evidence" "SKILL.md passes evidence on a step"
has "$s" "status DONE --evidence" "SKILL.md passes evidence on DONE"
has "$t" "pass --evidence" "human-steps mission link passes evidence"
has "$s" "env-probe.json" "SKILL.md reads probe"
if git -C "$D" rev-parse HEAD >/dev/null 2>&1; then
  old="$(git -C "$D" show HEAD:plugins/tierflow/skills/run/SKILL.md | wc -l)"; new="$(wc -l < "$RS")"
  [ $((new - old)) -le 12 ] && ok || { echo "FAIL: SKILL.md grew by $((new - old)) lines"; exit 1; }
fi
if find "$D/plugins" -name "*step-by-step*" | grep -q .; then echo "FAIL: step-by-step file under plugins/"; exit 1; fi; ok
[ -z "${standalone:-}" ] || echo "v18-human: $n checks passed"
