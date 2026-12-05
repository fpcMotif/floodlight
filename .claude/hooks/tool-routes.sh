#!/bin/sh
# PreToolUse hook for Bash: route Python through uv and JavaScript through bun.
# In the 18-run ablation, 16 runs called python3 although CLAUDE.md said to use uv.
set -eu
cmd=$(jq -r '.tool_input.command // ""')
if printf '%s\n' "$cmd" | grep -Eq '(^|[;&|(`[:space:]])(python3?|pip3?|npm|npx|yarn|pnpm)([[:space:]]|$)'; then
    echo "Blocked: run Python with 'uv run' or 'uvx', JavaScript with 'bun' or 'bunx'. Edit files with the Edit tool, not a python heredoc." >&2
    exit 2
fi
