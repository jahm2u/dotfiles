#!/usr/bin/env bash
# watchdog.test.sh -- the watchdog's screen classifier against recorded screens and ledger ages,
# then one end-to-end run through a stubbed herdr pane. No real mux, no network.
#   WATCHDOG_FIXTURES=<dir>  read cases.tsv and *.screen from another dir (default: watchdog-fixtures/)
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
WATCHDOG_SH="${WATCHDOG_SH:-$HERE/watchdog.sh}"
FIX="${WATCHDOG_FIXTURES:-$HERE/watchdog-fixtures}"
[ -f "$WATCHDOG_SH" ] || { echo "FAIL watchdog.sh not found at $WATCHDOG_SH"; exit 1; }
# shellcheck disable=SC1090
. "$WATCHDOG_SH"
command -v classify >/dev/null || { echo "FAIL sourcing watchdog.sh did not define classify"; exit 1; }

pass=0 fail=0 count=0
check() { # name want got
  count=$((count + 1))
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); echo "ok   $1"; else fail=$((fail + 1)); printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"; fi
}

# --- the classifier, one case per line of cases.tsv ---------------------------------------
cases=0
if [ -f "$FIX/cases.tsv" ]; then
  while IFS=$'\t' read -r screen age stale want name; do
    case "$screen" in ''|'#'*) continue ;; esac
    cases=$((cases + 1))
    [ "$age" = "-" ] && age=""
    [ "$stale" = "-" ] && stale=""
    if [ ! -f "$FIX/$screen.screen" ]; then check "$name (fixture $screen.screen exists)" yes no; continue; fi
    check "$name" "$want" "$(classify "$(cat "$FIX/$screen.screen")" "$age" "$stale")"
  done < "$FIX/cases.tsv"
fi
# A fixture set that loads nothing proves nothing: zero cases is a failure, not a pass.
if [ "$cases" -eq 0 ]; then echo "FAIL no classifier cases loaded from $FIX/cases.tsv"; exit 1; fi

# --- end to end: the watchdog loop, a stubbed herdr pane, a ledger log of a chosen age ----
TMP=$(mktemp -d)
# shellcheck disable=SC2086  # \$kids is a list of pids
stop_wd() { local kids; kids=$(pgrep -P "$1" 2>/dev/null); kill "$1" $kids 2>/dev/null; }
stop_all_wd() { local p; [ -f "$TMP/pids" ] || return 0; while read -r p; do stop_wd "$p"; done < "$TMP/pids"; }
trap 'stop_all_wd; rm -rf "$TMP"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
TMP=$(cd "$TMP" && pwd -P)
WT="$TMP/repo/.claude/worktrees/wt-x"; CM="$TMP/repo/_bmad/handoff/cmux"
mkdir -p "$TMP/bin" "$WT" "$CM" "$TMP/home/.local/state/cmux-orchestrator"
git init -q "$TMP/repo"
printf 'BF_SLUG=x\nBF_MUX=herdr\nBF_MODEL=opus[1m]\nBF_MODE=yolo\nBF_BUILDER_WS=w9\nBF_BUILDER_SURFACE=w9:p1\nBF_WORKTREE=%s\n' "$WT" > "$CM/x.env"
cat > "$TMP/bin/herdr" <<'H'
#!/usr/bin/env bash
case "$*" in *"pane read"*) cat "$SCREEN_FILE";; esac
exit 0
H
# A claude on its ledger's launch runs in the worktree, so neither DRIFT nor NOCLAUDE fires.
printf '#!/usr/bin/env bash\necho 4242\n' > "$TMP/bin/pgrep"
printf '#!/usr/bin/env bash\necho p4242; echo "n%s"\n' "$WT" > "$TMP/bin/lsof"
printf '#!/usr/bin/env bash\necho "claude --model opus[1m] --dangerously-skip-permissions"\n' > "$TMP/bin/ps"
chmod +x "$TMP/bin/"*
age_log() { # minutes-ago
  local t; t=$(date -v-"$1"M +%Y%m%d%H%M.%S 2>/dev/null || date -d "$1 minutes ago" +%Y%m%d%H%M.%S)
  echo "$(date +%T)|x|implementing" > "$CM/x.log"; touch -t "$t" "$CM/x.log"
}
run() { # screen-fixture seconds -> the watchdog's whole output, at --interval 1
  rm -rf "$CM/.watchdog"; : > "$TMP/out"
  ( cd "$TMP/repo" && PATH="$TMP/bin:$PATH" HOME="$TMP/home" SCREEN_FILE="$FIX/$1.screen" \
      exec "$WATCHDOG_SH" --interval 1 > "$TMP/out" 2>/dev/null ) &
  local wd=$!; echo "$wd" >> "$TMP/pids"
  for _ in $(seq 1 20); do [ -f "$CM/.watchdog/x.state" ] && break; sleep 0.3; done
  sleep "$2"; stop_wd "$wd"; wait 2>/dev/null
  cat "$TMP/out"
}
polls() { cat "$CM/.watchdog/x.pcount" 2>/dev/null || echo 0; }
polls3() { local p; p=$(polls); if [ "$p" -ge 3 ]; then echo 3; else echo "$p"; fi; }

age_log 50
out=$(run bg-shell 3.5)
check "e2e: a background shell behind a 50-min-old log emits STALE once over several polls" "1 polls>=3" \
  "$(printf '%s\n' "$out" | grep -c ' STALE ') polls>=$(polls3)"
check "e2e: ...worded [watchdog] <slug> STALE <min>m -- ..." "yes" \
  "$(printf '%s\n' "$out" | grep -qE '^\[watchdog\] x STALE 50m -- no report in its ledger log for 50m' && echo yes)"

age_log 5
out=$(run permission-dialog 3.5)
check "e2e: a permission dialog emits PROMPT once over several polls" "1 polls>=3" \
  "$(printf '%s\n' "$out" | grep -c ' PROMPT -- ') polls>=$(polls3)"
check "e2e: ...worded [watchdog] <slug> PROMPT -- <question line>" "yes" \
  "$(printf '%s\n' "$out" | grep -qxF '[watchdog] x PROMPT -- Do you want to proceed?' && echo yes)"

out=$(run bg-shell 1.5)
check "e2e: a background shell with a fresh log stays silent" "" "$out"
# Silence proves nothing unless a poll ran and judged the screen BUSY.
check "e2e: ...and that silence is a poll that classified it BUSY" "BUSY" "$(cat "$CM/.watchdog/x.state" 2>/dev/null)"

echo "watchdog.test.sh: $pass passed, $fail failed, $count cases"
[ "$fail" -eq 0 ] && [ "$count" -gt 0 ]
