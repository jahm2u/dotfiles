#!/bin/bash
# close.sh [--force] <term_handle>...
#
# Close Orca tabs that hold nothing: an exited Claude or an idle shell at its prompt. Refuses a
# tab with a live claude in it, and (without --force) a tab whose last line is not a shell
# prompt, because something may still be running there. Scrollback is lost; transcripts are not.
set -uo pipefail
ORCA=$(command -v orca || echo /Applications/Orca.app/Contents/Resources/bin/orca)
FORCE=0; [ "${1:-}" = --force ] && { FORCE=1; shift; }
[ $# -gt 0 ] || { echo "usage: close.sh [--force] <term_handle>..." >&2; exit 2; }

LIVE=$(ps -axEww -o args= | grep -E '^(\S*/)?claude ' | grep -vE 'bg-spare|bg-pty-host|daemon run' |
       grep -oE 'ORCA_TERMINAL_HANDLE=term_[0-9a-f-]+' | sed 's/.*=//' | sort -u)
closed=0 refused=0
for h in "$@"; do
  if grep -qx "$h" <<<"$LIVE"; then echo "refused $h: a live claude runs in it (use restart.sh or exit it first)"; refused=$((refused+1)); continue; fi
  last=$("$ORCA" terminal read --terminal "$h" --json 2>/dev/null | python3 -c '
import json,sys
try: t=json.load(sys.stdin)["result"]["terminal"]
except Exception: print("?missing"); sys.exit()
if t.get("status")=="exited": print("%exited"); sys.exit()
l=[x.rstrip() for x in (t.get("tail") or []) if x.strip()]
print(l[-1] if l else "")')
  if [ "$last" = "?missing" ]; then echo "skip $h: no such terminal"; continue; fi
  if [ $FORCE = 0 ] && [ "$last" != "%exited" ] && ! grep -qE '^\S+@\S+ .*[%$#] ?$' <<<"$last"; then
    echo "refused $h: last line is not a shell prompt ('${last: -60}'); something may be running. --force to close anyway"
    refused=$((refused+1)); continue
  fi
  if "$ORCA" terminal close --terminal "$h" --json >/dev/null 2>&1; then closed=$((closed+1)); else echo "failed $h"; fi
done
echo "closed $closed, refused $refused"
