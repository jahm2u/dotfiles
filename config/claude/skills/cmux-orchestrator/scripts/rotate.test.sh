#!/usr/bin/env bash
# rotate.test.sh: the `rotate.sh <slug> auto` state machine against a stubbed lib.sh and ctx.sh
# (no cmux, herdr or claude). Each case prints PASS/FAIL; the last line counts them.
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
S="$TMP/scripts"; mkdir -p "$S" "$TMP/ledger" "$TMP/wt/_bmad/handoff"
cp "$HERE/rotate.sh" "$S/rotate.sh"
export T="$TMP"

cat >"$S/lib.sh" <<'LIB'
bf_die() { echo "ERROR: $*" >&2; exit 1; }
bf_load() { BF_WORKTREE="$T/wt"; BF_SPEC=spec.md; BF_MODEL=opus; }
bf_ledger_dir() { echo "$T/ledger"; }
bf_builder_alive() { true; }
bf_builder_state() { cat "$T/state"; }
bf_say_to_builder() { printf '%s\n' "$1" >>"$T/said"; [ "$1" = /clear ] && echo new.jsonl >"$T/tr"; true; }
bf_target() { echo x; }
bf_read() { cat "$T/screen" 2>/dev/null; }
bf_logline() { :; }
bf_is_herdr() { false; }
bf_builder_where() { echo x; }
LIB
cat >"$S/ctx.sh" <<'CTX'
#!/usr/bin/env bash
echo "wt $(( $(cat "$T/tok") * 100 / 800000 )) $(cat "$T/tok") 800000 $(cat "$T/tr")"
CTX
chmod +x "$S/rotate.sh" "$S/ctx.sh"

pass=0 fail=0
check() { if eval "$2"; then echo "PASS $1"; pass=$((pass + 1)); else echo "FAIL $1"; fail=$((fail + 1)); fi; }
reset() { rm -f "$T/said" "$T/screen" "$T/ledger/.watchdog/"* "$T/wt/_bmad/handoff/HANDOFF-latest.md"; echo old.jsonl >"$T/tr"; echo idle >"$T/state"; }
run() { (cd "$TMP" && "$S/rotate.sh" b auto 2>/dev/null); }
MARK="$T/ledger/.watchdog/b.rotate-asked"

reset; echo 399999 >"$T/tok"; out=$(run)
check "below the limit: silent, nothing sent" '[ -z "$out" ] && [ ! -f "$T/said" ] && [ ! -f "$MARK" ]'

reset; echo 400000 >"$T/tok"; echo prompt >"$T/state"; out=$(run)
check "over the limit on a permission dialog: no ask" '[ -z "$out" ] && [ ! -f "$T/said" ]'

reset; echo 450000 >"$T/tok"; out=$(run)
check "over the limit and idle: ASKED, mark written" '[[ "$out" == "ASKED b at 450k"* ]] && [ -f "$MARK" ] && grep -q "Context rotation" "$T/said"'

reset; echo 450000 >"$T/tok"; run >/dev/null; out=$(run)
check "asked, no handoff yet: silent, no /clear" '[ -z "$out" ] && ! grep -qx /clear "$T/said"'

reset; echo 450000 >"$T/tok"; run >/dev/null; sleep 1
head -c 600 /dev/zero | tr '\0' x >"$T/wt/_bmad/handoff/HANDOFF-latest.md"; echo working >"$T/state"; echo CHECKPOINTED >"$T/screen"; out=$(run)
check "handoff written but builder still working: no /clear" '[ -z "$out" ] && ! grep -qx /clear "$T/said"'

echo idle >"$T/state"; out=$(run)
check "handoff fresh, CHECKPOINTED, idle: ROTATED, mark cleared" '[[ "$out" == ROTATED* ]] && grep -qx /clear "$T/said" && [ ! -f "$MARK" ] && grep -q "You were rotated" "$T/said"'

reset; echo 450000 >"$T/tok"; mkdir -p "$T/ledger/.watchdog"; echo $(( $(date +%s) - 3000 )) >"$MARK"; out=$(run); out2=$(run)
check "asked 50 min ago, never answered: STUCK once" '[[ "$out" == "STUCK b: asked 50 min ago"* ]] && [ -z "$out2" ]'

reset; echo 450000 >"$T/tok"; run >/dev/null; sleep 1
head -c 100 /dev/zero | tr '\0' x >"$T/wt/_bmad/handoff/HANDOFF-latest.md"; echo CHECKPOINTED >"$T/screen"; out=$(run)
check "handoff under 400 bytes: refuses to /clear" '[ -z "$out" ] && ! grep -qx /clear "$T/said"'

echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ] && [ "$pass" -eq 8 ]
