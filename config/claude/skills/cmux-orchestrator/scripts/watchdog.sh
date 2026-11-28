#!/usr/bin/env bash
# watchdog.sh [--interval N] [--idle-polls N] [--stale-minutes N] [slug ...]
#
# WHY THIS EXISTS
# ---------------
# The orchestrator only ever learns about a builder when the builder REPORTS. A builder
# that goes idle reports nothing, so silence is indistinguishable from work -- and the
# failure is not rare. Measured across this repo: on 2026-09-11 all three live builders
# had been idle ~3h holding a typed-but-unsubmitted line; on 2026-09-12 builder
# 3561-routing-enable sat idle from 06:25 holding `node scripts/pr-watch.js 3567 --wait`
# in its prompt, while its PR was CONFLICTING with 4 blocking findings and CI had never
# run. In every case the human noticed, not the orchestrator.
#
# So: poll every builder's SCREEN and emit a line only when one needs the orchestrator.
# One stdout line per event, which is what Monitor turns into a wake-up.
#
# ARM IT AS A PERSISTENT MONITOR, right after the first spawn:
#   Monitor(command: "~/.claude/skills/cmux-orchestrator/scripts/watchdog.sh --interval 120 <slug>...",
#           description: "cmux builders -- stalls and idle waits",
#           persistent: true, timeout_ms: 3600000)
#
# STATES (the whole point -- these are NOT the same thing)
#   PROMPT   a dialog waits for a key: a numbered -> emitted on the first poll that sees it,
#            choice (permission, exit dialog,        then every 15th poll it is still there.
#            AskUserQuestion menu) at the bottom     Beats every state below.
#   BUSY     live turn on screen                  -> silent, never emitted
#   STALE    ledger .log untouched > --stale-     -> emitted on entering, then every 15th poll.
#            minutes (45) and NO live turn (only a   A missing log is never STALE; STALLED
#            background shell/agent, or bare)        still wins over it.
#   STALLED  prompt holds UNSUBMITTED text        -> emitted at once. The builder is not
#            and no live turn                        working and never will be, unaided.
#   IDLE     bare prompt, no live turn            -> emitted after --idle-polls consecutive
#                                                    polls. Often legitimate (awaiting you),
#                                                    which is why it is not instant.
#   GONE     surface missing / builder exited     -> emitted once.
#   CONTEXT  transcript usage >= BF_CTX_ROTATE    -> emitted on crossing, every 5th poll
#            (60%) or >= BF_CTX_HARD (80%)           after, every poll past the hard limit.
#                                                    Independent of the states above.
#   DRIFT    running claude != ledger model/mode, -> emitted when it changes, every 10th
#            or on a Kimi route                      poll while it lasts. Independent too.
#   NOCLAUDE pane readable, no claude in the      -> emitted on the 2nd poll, every 10th after.
#            worktree (failed restore, exited)        Replaces IDLE for that builder.
#   exiting  the dir it was started in is gone    -> emitted once, then the watchdog exits 0.
#
#   ROTATION rotate.sh auto did something:           -> emitted when it happens.
#            ASKED / ROTATED / STUCK / FAILED
#
# Reads only, with ONE exception: context rotation through rotate.sh auto (BF_CTX_AUTO=0
# turns it off). Otherwise deciding what to say is the orchestrator's job, and a watchdog
# that "helpfully" pressed Enter would resubmit stale text blind.
#
# NOTE ON cmux FLAGS: reads via `$(bf_target)` expansion are fine and are what peek.sh
# already does. The Rule 22 variable-expansion trap applies to `send`/`send-key`, which
# this script deliberately does not call.
set -uo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
. "$HERE/lib.sh"

# No slugs given: watch every ledger that still has a builder workspace.
discover_slugs() {
  local f base
  for f in "$LEDGER_DIR"/*.env; do
    [ -e "$f" ] || continue
    base="$(basename "$f" .env)"
    echo "$base"
  done
}

emit() { printf '[watchdog] %s\n' "$*"; }

# A dialog waiting for a key: the LAST "❯" line in the bottom 15 non-empty lines is a numbered
# choice ("❯ 1. Yes") with the next or previous number beside it. Claude Code's permission
# dialogs ("Do you want to proceed?"), the "Background work is running" exit dialog and
# AskUserQuestion menus all render that way, boxed in │ or not. Only the bottom counts, so a
# dialog's text printed higher up in tool output does not trip it. Text typed into the input box
# ("❯ 2. also rerun codex" under a printed "1." list) has the box's ─ rule below it, which no
# dialog does, so it stays STALLED. Prints the question line (or the dialog's heading); exit 0 = a dialog.
dialog_on_screen() { # screen-text
  printf '%s\n' "$1" | sed -e 's/│/ /g' -e 's/[[:space:]]*$//' | grep -v '^[[:space:]]*$' | tail -15 | awk '
    { t = $0; sub(/^[[:space:]]+/, "", t); txt[NR] = t }
    END {
      c = 0
      for (i = NR; i >= 1; i--) if (index(txt[i], "❯") == 1) { c = i; break }
      if (!c) exit 1
      s = txt[c]; sub(/^❯[[:space:]]*/, "", s)
      if (s !~ /^[0-9]+\.[[:space:]]/) exit 1
      for (i = c + 1; i <= NR; i++) if (index(txt[i], "─") == 1) exit 1
      n = s + 0; ok = 0
      for (i = c + 1; i <= NR && i <= c + 8; i++) if (txt[i] ~ ("^" (n + 1) "\\.[[:space:]]")) ok = 1
      for (i = c - 1; i >= 1 && i >= c - 8; i--) if (n > 1 && txt[i] ~ ("^" (n - 1) "\\.[[:space:]]")) ok = 1
      if (!ok) exit 1
      q = ""
      for (i = c - 1; i >= 1; i--) if (txt[i] ~ /\?$/ && txt[i] !~ /^[0-9]+\./) { q = txt[i]; break }
      if (q == "") {
        from = 1
        for (i = c - 1; i >= 1; i--) if (index(txt[i], "❯") == 1) { from = i + 1; break }
        for (i = from; i < c; i++) if (txt[i] !~ /^(⏺|─)/) { q = txt[i]; break }
      }
      if (q == "") q = "(dialog)"
      print substr(q, 1, 120)
    }'
}

# Minutes since the ledger .log (report.sh's file) last changed; prints nothing when it is missing.
log_age_min() { # log-file
  local m
  [ -f "$1" ] || return 0
  # BSD stat first; GNU `stat -f` is filesystem status and can print junk, so validate and fall back.
  m="$(stat -f %m "$1" 2>/dev/null)"
  case "$m" in ''|*[!0-9]*) m="$(stat -c %Y "$1" 2>/dev/null)" ;; esac
  case "$m" in ''|*[!0-9]*) return 0 ;; esac
  echo $(( ( $(date +%s) - m ) / 60 ))
}

# screen-text [log-age-min] [stale-min] -> prints STATE, with |held-text for STALLED,
# |minutes for STALE and |question for PROMPT.
# Precedence: PROMPT > live BUSY > STALLED > STALE > background BUSY > IDLE.
classify() {
  local screen="$1" age="${2:-}" stale="${3:-${STALE_MIN:-45}}" live prompt q
  if q="$(dialog_on_screen "$screen")"; then echo "PROMPT|$q"; return; fi
  # A live turn renders a spinner line ending in an ellipsis with an elapsed timer.
  # A FINISHED turn renders the same shape but says "done", so exclude it explicitly --
  # that distinction is the whole discriminator and getting it backwards makes every
  # idle builder look busy.
  # `grep -c` EXITS 1 on no match, so a `|| echo 0` fallback fires ON TOP of grep's own
  # "0" and the variable becomes "0\n0" -- which then blows up `[ -gt ]`. wc -l always
  # prints one number and always exits 0.
  live="$(printf '%s\n' "$screen" | grep -E '….*\([0-9]+' | grep -v 'done' | wc -l | tr -d '[:space:]')"
  # Last prompt line, with the marker stripped. Non-empty remainder = unsubmitted text.
  prompt="$(printf '%s\n' "$screen" | sed -n 's/^[[:space:]]*❯[[:space:]]*//p' | tail -1)"
  # Claude's own queued-messages hint is NOT unsubmitted text -- treating it as such is
  # how tell.sh reports a false failure on a delivery that actually landed.
  case "$prompt" in "Press up to edit queued messages"*) prompt="" ;; esac

  # A live turn is genuine work however long it runs: builders often go 45+ minutes between
  # reports, so it is never STALE.
  if [ "${live:-0}" -gt 0 ]; then echo "BUSY"; return; fi
  # No live turn and no report for too long: a leftover background shell or a bare prompt is
  # not progress (issue 401: a builder idle 2.5 h read as BUSY behind "· 1 shell").
  case "$age" in
    ''|*[!0-9]*) ;;
    *) if [ "$age" -gt "$stale" ]; then
         if [ -n "$prompt" ]; then echo "STALLED|$prompt"; else echo "STALE|$age"; fi
         return
       fi ;;
  esac
  # A builder whose main turn ended while its own background subagent runs shows a bare
  # prompt, but the agent panel still lists the subagent with a live token counter
  # ("◯ general-purpose  Running ...  5m 18s · ↓ 128.5k tokens"), and a background shell
  # (a CI or review poll) shows "· 1 shell" in the status bar. That is work, not idling.
  if printf '%s\n' "$screen" | grep -qE '[0-9]+ shells? still running|·[[:space:]]*[0-9]+ shells?([[:space:]]|$)|Waiting for [0-9]+ background agent|^[[:space:]]*◯ .*·[[:space:]]*↓[[:space:]]*[0-9]'; then echo "BUSY"; return; fi
  if [ -n "$prompt" ]; then echo "STALLED|$prompt"; return; fi
  echo "IDLE"
}

# Sourced (by watchdog.test.sh): the functions above are all it wants. No args, no state dir, no loop.
# shellcheck disable=SC2317
if [ "${BASH_SOURCE[0]}" != "$0" ]; then return 0 2>/dev/null || exit 0; fi

INTERVAL=120
IDLE_POLLS=3
STALE_MIN=45
START_DIR="$(pwd -P)"
SLUG_LIST=""          # newline-separated; bash 3.2 on macOS has no mapfile and trips
                      # over an empty array under `set -u`, so no arrays here.
while [ $# -gt 0 ]; do
  case "$1" in
    --interval)   INTERVAL="$2"; shift 2 ;;
    --idle-polls) IDLE_POLLS="$2"; shift 2 ;;
    --stale-minutes) STALE_MIN="$2"; shift 2 ;;
    -h|--help)    sed -n '2,44p' "$0"; exit 0 ;;
    *)            SLUG_LIST="$SLUG_LIST$1
"; shift ;;
  esac
done

LEDGER_DIR="$(bf_ledger_dir 2>/dev/null || echo "")"
[ -n "$LEDGER_DIR" ] || LEDGER_DIR="$(pwd)/_bmad/handoff/cmux"
STATE_DIR="$LEDGER_DIR/.watchdog"
mkdir -p "$STATE_DIR" 2>/dev/null || true

while :; do
  # Its directory removed (the repo deleted, a test's mktemp dir cleaned up): nothing is left to
  # watch, and without this it loops forever with PPID 1 (ten such on the Mini on 2026-11-27).
  if [ ! -d "$START_DIR" ]; then emit "exiting -- $START_DIR is gone"; exit 0; fi
  if [ -n "$SLUG_LIST" ]; then WATCH="$SLUG_LIST"; else WATCH="$(discover_slugs)"; fi

  printf '%s\n' "$WATCH" | while IFS= read -r slug; do
    [ -n "$slug" ] || continue
    if [ -n "$SLUG_LIST" ]; then dir="$(bf_find_ledger "$slug" 2>/dev/null)" || continue
    else dir="$LEDGER_DIR"; fi
    [ -f "$dir/$slug.env" ] || continue
    # This loop body runs in ONE subshell for every slug, so a field absent from this
    # ledger would keep the previous slug's value -- a pre-herdr ledger would inherit
    # BF_MUX=herdr. Clear the per-builder fields first.
    unset BF_MUX BF_HERDR_SOCKET BF_BUILDER_WS BF_BUILDER_SURFACE BF_BUILDER_TAB BF_BUILDER_AGENT BF_WORKTREE BF_MODEL BF_MODE
    # shellcheck disable=SC1090
    . "$dir/$slug.env" 2>/dev/null || continue
    bf_herdr_env
    [ -n "${BF_BUILDER_WS:-}" ] || continue

    sf="$STATE_DIR/$slug"
    prev="$(cat "$sf.state" 2>/dev/null || echo "")"
    n="$(cat "$sf.count" 2>/dev/null || echo 0)"

    if bf_is_herdr || bf_is_orca; then screen="$(bf_read "$BF_BUILDER_SURFACE" 40)"
    else screen="$(cmux read-screen --workspace "$BF_BUILDER_WS" --surface "$BF_BUILDER_SURFACE" --lines 40 2>/dev/null)"; fi
    if [ -z "$screen" ]; then
      [ "$prev" = "GONE" ] || emit "$slug GONE -- surface $BF_BUILDER_SURFACE unreadable; builder exited or was collected"
      echo GONE >"$sf.state"; echo 0 >"$sf.count"; continue
    fi

    # CONTEXT: checked every poll, whatever the screen state. A builder never notices its own
    # meter (2026-11-11: one reached 97% still taking work), so the orchestrator rotates it.
    # Emitted when it first crosses BF_CTX_ROTATE (default 60), then every 5th poll while it
    # stays over, and every poll at BF_CTX_HARD (default 80).
    # AUTO ROTATION (BF_CTX_AUTO, default on; Jeff 2026-11-28): every poll, rotate.sh auto asks
    # a builder past BF_CTX_ROTATE_TOKENS (400k) for its handoff and, once it has answered
    # CHECKPOINTED and gone idle, /clears it and reseeds it. This is the one place the watchdog
    # types into a builder, and only through rotate.sh's own guards (fresh handoff, idle, word on
    # screen). BF_CTX_AUTO=0 restores report-only.
    if [ -n "${BF_WORKTREE:-}" ] && [ "${BF_CTX_AUTO:-1}" != 0 ]; then
      rot="$(cd "$dir/../../.." 2>/dev/null && "$HERE/rotate.sh" "$slug" auto 2>/dev/null)"
      [ -n "$rot" ] && emit "$slug ROTATION $rot"
    fi
    if [ -n "${BF_WORKTREE:-}" ]; then
      ctx="$("$HERE/ctx.sh" --path "$BF_WORKTREE" --model "${BF_MODEL:-opus[1m]}" 2>/dev/null | awk '{print $2}')"
      cprev="$(cat "$sf.ctx" 2>/dev/null || echo 0)"
      case "$ctx" in
        ''|*[!0-9]*) ;;
        *)
          cn="$(cat "$sf.ctxn" 2>/dev/null || echo 0)"
          if [ "$ctx" -ge "${BF_CTX_HARD:-80}" ]; then
            emit "$slug CONTEXT ${ctx}% -- OVER THE HARD LIMIT. Rotate it NOW (SKILL.md 'Context rotation'), even mid-task."
          elif [ "$ctx" -ge "${BF_CTX_ROTATE:-60}" ]; then
            if [ "$cprev" -lt "${BF_CTX_ROTATE:-60}" ] || [ $(( cn % 5 )) -eq 0 ]; then
              emit "$slug CONTEXT ${ctx}% -- rotate it: handoff, /clear, resume from the handoff (SKILL.md 'Context rotation')."
            fi
            echo $(( cn + 1 )) >"$sf.ctxn"
          else
            echo 0 >"$sf.ctxn"
          fi
          echo "$ctx" >"$sf.ctx" ;;
      esac
    fi

    # DRIFT: the running claude must be the one the ledger asked for (lib.sh "launch drift").
    # Emitted when the set of drifts changes, then every 10th poll while it lasts.
    if [ -n "${BF_WORKTREE:-}" ] && bpid="$(bf_builder_pid "$BF_WORKTREE")"; then
      drift="$(bf_proc_tokens "$bpid" | bf_launch_drift "${BF_MODEL:-opus[1m]}" "${BF_MODE:-yolo}" | paste -sd ';' -)"
      dprev="$(cat "$sf.drift" 2>/dev/null || echo "")"
      dn="$(cat "$sf.driftn" 2>/dev/null || echo 0)"
      if [ -n "$drift" ]; then
        if [ "$drift" != "$dprev" ] || [ $(( dn % 10 )) -eq 0 ]; then
          emit "$slug DRIFT -- pid $bpid is not the builder its ledger launched: $drift. Relaunch it: resume.sh $slug"
        fi
        echo $(( dn + 1 )) >"$sf.driftn"
      else
        echo 0 >"$sf.driftn"
      fi
      printf '%s' "$drift" >"$sf.drift"
      echo 0 >"$sf.noclaude"
    elif [ -n "${BF_WORKTREE:-}" ] && [ -d "$BF_WORKTREE" ]; then
      # NOCLAUDE: the pane is there but no claude runs in the worktree -- a restore that left a
      # plain shell, or a builder that exited. Not on the first poll, which can fall inside
      # resume.sh's own exit-and-relaunch window; then every 10th poll while it lasts.
      nc=$(( $(cat "$sf.noclaude" 2>/dev/null || echo 0) + 1 ))
      echo "$nc" >"$sf.noclaude"
      if [ "$nc" -eq 2 ] || { [ "$nc" -gt 2 ] && [ $(( nc % 10 )) -eq 0 ]; }; then
        emit "$slug NOCLAUDE -- no claude is running in $BF_WORKTREE (pane $BF_BUILDER_SURFACE is a bare shell or gone quiet). Resume it: resume.sh $slug"
      fi
      echo NOCLAUDE >"$sf.state"; continue
    fi

    res="$(classify "$screen" "$(log_age_min "$dir/$slug.log")" "$STALE_MIN")"
    state="${res%%|*}"
    held="${res#*|}"; [ "$held" = "$state" ] && held=""

    case "$state" in
      PROMPT)
        # A dialog does nothing until someone presses a key, and the builder cannot report it.
        # Announced on sight, then every 15th poll it is still up (IDLE's backoff). Never answered here.
        pn="$(cat "$sf.pcount" 2>/dev/null || echo 0)"
        [ "$prev" = "PROMPT" ] || pn=0
        if [ "$pn" -eq 0 ] || [ $(( pn % 15 )) -eq 0 ]; then
          emit "$slug PROMPT -- ${held:0:120}"
          emit "$slug        a dialog is waiting for a key; nothing happens until it is answered. peek.sh $slug first: approve.sh only answers a Yes/No permission prompt (Enter on an exit dialog stops its tasks); anything else, ask the human."
        fi
        echo PROMPT >"$sf.state"; echo $(( pn + 1 )) >"$sf.pcount"; echo 0 >"$sf.count" ;;
      STALE)
        # No live turn and no report for longer than --stale-minutes. Once per stretch, then
        # every 15th poll while it lasts.
        pn="$(cat "$sf.pcount" 2>/dev/null || echo 0)"
        [ "$prev" = "STALE" ] || pn=0
        if [ "$pn" -eq 0 ] || [ $(( pn % 15 )) -eq 0 ]; then
          emit "$slug STALE ${held}m -- no report in its ledger log for ${held}m and no live turn on screen (a leftover background shell or a bare prompt). peek.sh $slug and find out what it is waiting on. PR=${BF_PR:-none} status=${BF_STATUS:-?}"
        fi
        echo STALE >"$sf.state"; echo $(( pn + 1 )) >"$sf.pcount"; echo 0 >"$sf.count" ;;
      BUSY)
        [ "$prev" = "BUSY" ] || echo 0 >"$sf.count"
        echo BUSY >"$sf.state" ;;
      STALLED)
        # Always actionable, and re-announced every 10th poll so a stall that is not
        # dealt with does not fall silent again.
        if [ "$prev" != "STALLED" ] || [ $(( n % 10 )) -eq 0 ]; then
          emit "$slug STALLED -- idle holding UNSUBMITTED text: ${held:0:120}"
          emit "$slug         it is NOT working. Resubmit or replace via tell.sh, then read the screen back."
        fi
        echo STALLED >"$sf.state"; echo $(( n + 1 )) >"$sf.count" ;;
      IDLE)
        n=$(( n + 1 ))
        # Emit ONCE when it first crosses the threshold, then BACK OFF hard (every 15th
        # poll). A builder waiting on a reviewer round is legitimately idle for long
        # stretches; nagging every IDLE_POLLS turns the watchdog into noise, and a
        # watchdog that cries wolf gets ignored -- which costs more than it saves.
        if [ "$prev" = "IDLE" ] && { [ "$n" -eq "$IDLE_POLLS" ] || { [ "$n" -gt "$IDLE_POLLS" ] && [ $(( n % 15 )) -eq 0 ]; }; }; then
          emit "$slug IDLE for $n polls (~$(( n * INTERVAL / 60 ))m) -- prompt clear, no live turn. Awaiting you, or it stopped without reporting. PR=${BF_PR:-none} status=${BF_STATUS:-?}"
        fi
        echo IDLE >"$sf.state"; echo "$n" >"$sf.count" ;;
    esac
  done
  sleep "$INTERVAL"
done
