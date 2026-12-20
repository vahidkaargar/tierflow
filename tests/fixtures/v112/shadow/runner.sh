#!/bin/bash
# Test stub for TF_SHADOW_RUN. Args: variant task-file worktree prompt-file. Runs inside the worktree.
# Prompt directives: FIX=1,2 (which out<N>.txt it fixes), TOK=<n> (tokens used), EDITTESTS (rewrites tests/check.sh).
variant="$1"; task="$2"; wt="$3"; prompt="$4"
if [ -n "${TF_SHADOW_STUB_CAPTURE:-}" ]; then
  {
    echo "ARGV: $*"
    env | sort
    echo "--TASK"; cat "$task"
    echo "--PROMPT"; if [ -n "$prompt" ] && [ -f "$prompt" ]; then cat "$prompt"; fi
    echo "--END"
  } >> "$TF_SHADOW_STUB_CAPTURE"
fi
n="$(grep -o 'out[0-9]*' "$task" | head -1 | tr -dc 0-9)"
fix=""; tok=100
if [ -n "$prompt" ] && [ -f "$prompt" ]; then
  fix="$(grep -o 'FIX=[0-9,]*' "$prompt" | head -1 | cut -d= -f2)"
  t="$(grep -o 'TOK=[0-9]*' "$prompt" | head -1 | cut -d= -f2)"
  [ -n "$t" ] && tok="$t"
  if grep -q EDITTESTS "$prompt"; then printf 'exit 0\n' > "$wt/tests/check.sh"; fi
fi
if [ -z "${TF_SHADOW_STUB_BREAK:-}" ]; then
  case ",$fix," in *",$n,"*) echo fixed > "$wt/out$n.txt";; esac
fi
echo "{\"tokens\": $tok}"
