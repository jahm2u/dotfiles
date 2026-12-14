#!/usr/bin/env bash
# Gate for the global CLAUDE.md: it stays small and imports nothing (an @import loads in full at
# session start, so it is size the byte count would not see). Reads, never writes.
set -u
f="${1:-$(cd "$(dirname "$0")" && pwd)/CLAUDE.md}"
budget="${CLAUDE_MD_BUDGET:-5000}"
[ -f "$f" ] || { echo "FAIL claude-md: $f not found"; exit 1; }
bytes=$(wc -c < "$f" | tr -d ' ')
lines=$(wc -l < "$f" | tr -d ' ')
imports=$(grep -c '^@' "$f" || true)
[ "$bytes" -gt 0 ] || { echo "FAIL claude-md: $f is empty"; exit 1; }
fail=0
[ "$bytes" -le "$budget" ] || { echo "FAIL claude-md: $bytes bytes, budget $budget: move the rule into a hook, a check or a skill"; fail=1; }
[ "$imports" -eq 0 ] || { echo "FAIL claude-md: $imports @import line(s): imports load in full at start"; fail=1; }
[ "$fail" -eq 0 ] && echo "ok   claude-md: $bytes bytes of $budget, $lines lines, 0 imports"
exit "$fail"
