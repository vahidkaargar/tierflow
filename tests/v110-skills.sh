# TierFlow 1.10 mindset skills checks. Standalone: bash tests/v110-skills.sh (or sourced by a runner with D, ok, has).
if ! command -v ok >/dev/null 2>&1; then
  set -euo pipefail
  D="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"; n=0; standalone=1
  ok(){ n=$((n+1)); }
  has(){ [ "$#" = 3 ] && [ -n "$2" ] || { echo "FAIL: has() called wrong: $*"; exit 1; }; case "$1" in *"$2"*) ok;; *) echo "FAIL: $3: [$1] lacks [$2]"; exit 1;; esac; }
fi
SK="$D/plugins/tierflow/skills"; AG="$D/plugins/tierflow/agents"
seen=""
for s in builder-mindset bug-hunter system-design decisions self-improvement init; do
  f="$SK/$s/SKILL.md"
  [ -f "$f" ] && ok || { echo "FAIL: $f missing"; exit 1; }
  t="$(cat "$f")"
  [ "$(sed -n 1p "$f")" = "---" ] && ok || { echo "FAIL: $s: no frontmatter"; exit 1; }
  nm="$(sed -n '2,/^---$/p' "$f" | sed -n 's/^name: //p')"
  [ "$nm" = "$s" ] && ok || { echo "FAIL: $s: name is [$nm]"; exit 1; }
  case " $seen " in *" $nm "*) echo "FAIL: duplicate name $nm"; exit 1;; esac; ok; seen="$seen $nm"
  desc="$(sed -n '2,/^---$/p' "$f" | sed -n 's/^description: //p')"
  w="$(printf '%s' "$desc" | wc -w | tr -d ' ')"
  [ -n "$desc" ] && [ "$w" -le 25 ] && ok || { echo "FAIL: $s: description words=$w"; exit 1; }
  [ "$(wc -l < "$f")" -le 60 ] && ok || { echo "FAIL: $s over 60 lines"; exit 1; }
  if grep -qE "(~/|/home/|/Users/|[A-Za-z0-9._-]+@[A-Za-z0-9-]+\.[a-z]+)" "$f"; then echo "FAIL: path or e-mail in $s"; exit 1; fi; ok
done
has "$(cat "$SK/builder-mindset/SKILL.md")" "Registration is not connection" "builder-mindset: probe live path"
has "$(cat "$SK/builder-mindset/SKILL.md")" "Green here is not green CI" "builder-mindset: CI"
has "$(cat "$SK/bug-hunter/SKILL.md")" "Reproduce before fixing" "bug-hunter: reproduce"
has "$(cat "$SK/bug-hunter/SKILL.md")" "Fails twice" "bug-hunter: fails twice"
has "$(cat "$SK/bug-hunter/SKILL.md")" "add a safeguard" "bug-hunter: safeguard"
has "$(cat "$SK/system-design/SKILL.md")" "2-3 options" "system-design: options"
has "$(cat "$SK/system-design/SKILL.md")" "rollback" "system-design: rollback"
dc="$(cat "$SK/decisions/SKILL.md")"
for k in options chosen why reversible revisit-trigger "A yes covers only what it answers"; do has "$dc" "$k" "decisions: $k"; done
si="$(cat "$SK/self-improvement/SKILL.md")"
for k in "One change at a time" "Tighten only" "Never touch switches"; do has "$si" "$k" "self-improvement: $k"; done
in="$(cat "$SK/init/SKILL.md")"
has "$in" "disable-model-invocation: true" "init: owner only"
has "$in" "tf init" "init runs tf init"
has "$in" "One step per message" "init: one step"
mind(){ grep -m1 '^Mindsets:' "$AG/$1.md" || true; }
for a in builder leader scout sprinter verifier; do has "$(mind $a)" "builder-mindset" "$a lists builder-mindset"; has "$(mind $a)" "decisions" "$a lists decisions"; done
for a in builder sprinter verifier; do has "$(mind $a)" "bug-hunter" "$a lists bug-hunter"; done
has "$(mind leader)" "system-design" "leader lists system-design"
has "$(cat "$SK/run/SKILL.md")" "tf-stop --status" "run checks stop"
has "$(cat "$SK/run/SKILL.md")" "builder-mindset" "run loads builder-mindset"
[ -z "${standalone:-}" ] || echo "v110-skills: $n checks passed"
