#!/usr/bin/env bash
# rotate.test.sh: `mbb rotate-due` (automatic context rotation) against a fake herdr and ctx.sh,
# under a throwaway HOME. Runs on any Mac; touches no real herdr session. Last line counts cases.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
export HOME="$TMP/home" T="$TMP"
B="$HOME/builders"; WT="$B/wt/x"; mkdir -p "$B/bin" "$WT/_bmad/handoff" "$TMP/bin"
cp "$HERE/remote/mbb" "$B/bin/mbb"

cat >"$TMP/bin/herdr" <<'H'
#!/usr/bin/env bash
shift 2   # --session builders
case "$1 $2" in
  "agent list") printf '{"result":{"agents":[{"name":"b-x","agent_status":"%s","pane_id":"w1:p1","cwd":"%s"}]}}\n' "$(cat "$T/status")" "$T/home/builders/wt/x" ;;
  "agent prompt") printf '%s\n' "$4" >>"$T/said"; [ "$4" = /clear ] && echo new.jsonl >"$T/tr"; echo '{}' ;;
  "agent read") cat "$T/screen" 2>/dev/null ;;
  "agent rename") echo "$3 $4" >>"$T/renamed"; [ ! -f "$T/norename" ] ;;
esac
H
cat >"$B/bin/ctx.sh" <<'C'
#!/usr/bin/env bash
echo "x $(( $(cat "$T/tok") * 100 / 800000 )) $(cat "$T/tok") 800000 $(cat "$T/tr")"
C
chmod +x "$TMP/bin/herdr" "$B/bin/ctx.sh"
export PATH="$TMP/bin:$PATH"

pass=0 fail=0
check() { if eval "$2"; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1"; fail=$((fail + 1)); fi; }
MARK="$B/ledger/.rotate/x.asked"; HO="$WT/_bmad/handoff/HANDOFF-latest.md"
reset() { rm -rf "$T/said" "$T/screen" "$T/renamed" "$T/norename" "$B/ledger/.rotate" "$HO" "$B/rotate.log"; echo old.jsonl >"$T/tr"; echo idle >"$T/status"; }
run() { bash "$B/bin/mbb" rotate-due 2>&1; }
handoff() { sleep 1; head -c "$1" /dev/zero | tr '\0' x >"$HO"; echo CHECKPOINTED >"$T/screen"; }

reset; echo 399999 >"$T/tok"; out=$(run)
check "below the limit: nothing sent" '[ -z "$out" ] && [ ! -f "$T/said" ]'

reset; echo 450000 >"$T/tok"; echo blocked >"$T/status"; out=$(run)
check "over the limit but blocked on a dialog: no ask" '[ ! -f "$T/said" ]'

reset; echo 450000 >"$T/tok"; out=$(run)
check "over the limit and idle: ASKED, logged" '[[ "$out" == "ASKED x at 450k" ]] && [ -f "$MARK" ] && grep -q "Context rotation" "$T/said" && grep -q ASKED "$B/rotate.log"'

out=$(run)
check "asked, no handoff yet: no /clear" '! grep -qx /clear "$T/said"'

handoff 600; echo working >"$T/status"; out=$(run)
check "handoff written, builder still working: no /clear" '! grep -qx /clear "$T/said"'

echo idle >"$T/status"; out=$(run)
check "fresh handoff, CHECKPOINTED, idle: ROTATED, renamed, reseeded" '[[ "$out" == "ROTATED x"* ]] && grep -qx /clear "$T/said" && grep -qx "w1:p1 b-x" "$T/renamed" && grep -q "You were rotated" "$T/said" && [ ! -f "$MARK" ] && ls "$B/briefs/x/"handoff-*.md >/dev/null'

reset; echo 450000 >"$T/tok"; run >/dev/null; handoff 100; out=$(run)
check "handoff under 400 bytes: refuses to /clear" '! grep -qx /clear "$T/said"'

reset; echo 450000 >"$T/tok"; mkdir -p "$B/ledger/.rotate"; echo $(( $(date +%s) - 3000 )) >"$MARK"; out=$(run); out2=$(run)
check "asked 50 min ago, never answered: STUCK once" '[[ "$out" == "STUCK x: asked 50 min ago"* ]] && [ -z "$out2" ]'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ] && [ "$pass" -eq 8 ]
