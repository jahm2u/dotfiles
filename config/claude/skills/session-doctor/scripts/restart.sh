#!/bin/bash
# restart.sh <term_handle|pid> [--model M] [--fresh] [--prompt TEXT] [--no-nudge]
#            [--title T] [--keep-old] [--force]
#
# Move one Orca Claude session into a new tab in the same Orca workspace and folder: stop the
# old process, start `claude --resume <its session id>` (or a fresh `claude` with --fresh) with
# the same flags, model and effort, then close the old pane. The new tab's shell decides the
# API route (claude-gateway on/off), so this is how sessions pick up a route change.
#
# A cmux builder (BF_SLUG in its env) goes through cmux-orchestrator's resume.sh instead, so its
# ledger is re-pointed; its orchestrator must be live (restart orchestrators first).
# Restarting an orchestrator re-points every ledger that named its old tab and peer name, and
# tells those builders the new name.
#
# Nudge: a resumed session sits idle until someone types. If its last turn died on an API error,
# or --prompt is given, it gets a message saying what happened and what to do; --no-nudge skips.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
ORCA=$(command -v orca || echo /Applications/Orca.app/Contents/Resources/bin/orca)
RESUME_SH="$HOME/.claude/skills/cmux-orchestrator/scripts/resume.sh"
die() { echo "restart: $*" >&2; exit 1; }

TARGET=${1:?usage: restart.sh <term_handle|pid> [--model M] [--fresh] [--prompt TEXT] [--no-nudge] [--title T] [--keep-old] [--force]}
shift
MODEL_OVERRIDE="" FRESH=0 PROMPT="" NUDGE=1 TITLE="" KEEP_OLD=0 FORCE=0
while [ $# -gt 0 ]; do
  case $1 in
    --model) MODEL_OVERRIDE=$2; shift 2;;
    --fresh) FRESH=1; shift;;
    --prompt) PROMPT=$2; shift 2;;
    --no-nudge) NUDGE=0; shift;;
    --title) TITLE=$2; shift 2;;
    --keep-old) KEEP_OLD=1; shift;;
    --force) FORCE=1; shift;;
    *) die "unknown option $1";;
  esac
done

py() { python3 -c "import sys,json; sys.path.insert(0,'$HERE'); import scan; $1"; }
envof() { ps -Eww -o command= -p "$1" 2>/dev/null | grep -oE "(^| )$2=[^ ]*" | head -1 | sed -E "s/^ ?$2=//" || true; }
is_claude() { ps -ww -o args= -p "$1" 2>/dev/null | grep -qE '^(\S*/)?claude( |$)' && ! ps -ww -o args= -p "$1" | grep -qE 'bg-spare|bg-pty-host|daemon run'; }
claude_in() { # handle -> pid of the interactive claude running in it
  local p
  for p in $(pgrep -f 'claude' 2>/dev/null); do
    is_claude "$p" || continue
    [ "$(envof "$p" ORCA_TERMINAL_HANDLE)" = "$1" ] && { echo "$p"; return 0; }
  done
  return 1
}
term_field() { # handle field -> value from the terminal list (title from the tab layout)
  "$ORCA" terminal list --include-visual-layouts --json | python3 -c '
import json,sys
r=json.load(sys.stdin)["result"]; h,f=sys.argv[1],sys.argv[2]
t=[x for x in r["terminals"] if x["handle"]==h]
if f=="title":
    def walk(n,title=None):
        if isinstance(n,dict):
            if n.get("type")=="terminal" and n.get("handle")==h: print(title or ""); sys.exit(0)
            for v in n.values(): walk(v, n.get("title") if "tabId" in n and "panes" in n else title)
        elif isinstance(n,list):
            for v in n: walk(v,title)
    walk(r.get("visualLayouts")); print(t[0].get("title") or "" if t else "")
else:
    print(t[0].get(f) or "" if t else "")' "$1" "$2"
}
sj() { python3 -c "import json;print(json.load(open('$HOME/.claude/sessions/$1.json')).get('$2') or '')" 2>/dev/null || true; }
wait_claude() { # handle -> pid once its session file exists
  local i p
  for i in $(seq 1 90); do
    p=$(claude_in "$1" || true)
    [ -n "$p" ] && [ -f "$HOME/.claude/sessions/$p.json" ] && { echo "$p"; return 0; }
    sleep 1
  done
  return 1
}
wait_idle() { local i; for i in $(seq 1 120); do [ "$(sj "$1" status)" = idle ] && return 0; sleep 1; done; return 1; }
stop() { kill -TERM "$1" 2>/dev/null || true; local i; for i in $(seq 1 30); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.5; done; kill -KILL "$1" 2>/dev/null || true; sleep 1; }
send() { "$ORCA" terminal send --terminal "$1" --text "$2" --enter --wait-submit 15 --json >/dev/null; }

# --- resolve the target -------------------------------------------------------------------
if [[ $TARGET == term_* ]]; then OLD=$TARGET; PID=$(claude_in "$OLD") || die "no live claude in $OLD"
else PID=$TARGET; is_claude "$PID" || die "pid $PID is not an interactive claude"; OLD=$(envof "$PID" ORCA_TERMINAL_HANDLE)
  [ -n "$OLD" ] || die "pid $PID is not in an Orca terminal (cmux/herdr/Terminal sessions: restart by hand)"; fi
p=$$; while [ "$p" -gt 1 ]; do [ "$p" = "$PID" ] && die "refusing to restart the session running this script"; p=$(ps -o ppid= -p "$p" | tr -d ' '); done

SID=$(sj "$PID" sessionId); CWD=$(sj "$PID" cwd); NAME=$(sj "$PID" name); STATUS=$(sj "$PID" status)
[ -n "$SID" ] || die "no ~/.claude/sessions/$PID.json; cannot tell which conversation it is"
LAST=$(py "t=scan.transcript('$SID'); r=scan.last_turn(t) if t else None; print(r[0] if r else 'none')")
if [ "$STATUS" = busy ] && [ "$LAST" != error ] && [ $FORCE = 0 ]; then
  die "$NAME is busy (mid-turn). Wait for it to go idle, or pass --force to cut it off"
fi
WTID=$(term_field "$OLD" worktreeId); WSPATH=$(term_field "$OLD" worktreePath)
OLD_TITLE=$(term_field "$OLD" title)
ROUTE=$(zsh -ic 'printf "ROUTE=%s\n" "${ANTHROPIC_BASE_URL:-}"' 2>/dev/null | sed -n 's/^ROUTE=//p' | tail -1)
ROUTE=${ROUTE:-direct}
SLUG=$(envof "$PID" BF_SLUG); LEDGER=$(envof "$PID" BF_LEDGER)

# --- builders: hand over to resume.sh ------------------------------------------------------
if [ -n "$SLUG" ] && [ -f "$LEDGER" ]; then
  [ $FRESH = 0 ] || die "--fresh is not supported for builders; use the orchestrator's rotate.sh"
  [ -f "$RESUME_SH" ] || die "missing $RESUME_SH"
  OSURF=$(sed -n "s/^BF_ORCH_SURFACE=//p" "$LEDGER" | tr -d "'")
  OPID=$(claude_in "$OSURF") || die "builder $SLUG: its orchestrator tab $OSURF has no live claude. Restart the orchestrator first (that re-points this ledger), then rerun"
  ONAME=$(sj "$OPID" name); OWT=$(term_field "$OSURF" worktreeId)
  ROOT=$(cd "$(dirname "$LEDGER")/../../.." && pwd -P)
  stop "$PID"
  OUT=$(cd "$ROOT" && env -u ANTHROPIC_BASE_URL -u ANTHROPIC_API_KEY -u ANTHROPIC_AUTH_TOKEN -u ANTHROPIC_MODEL \
        BF_MUX=orca TERM_PROGRAM=Orca ORCA_TERMINAL_HANDLE="$OSURF" ORCA_WORKTREE_ID="$OWT" ORCH_PEER="$ONAME" \
        bash "$RESUME_SH" "$SLUG" "$SID" 2>&1) || { echo "$OUT" >&2; die "resume.sh failed for $SLUG (old process already stopped; rerun resume.sh by hand)"; }
  NEW=$(printf '%s' "$OUT" | grep -oE 'term_[0-9a-f-]{36}' | tail -1)
  [ -n "$NEW" ] || { echo "$OUT" >&2; die "resume.sh did not report a terminal"; }
  "$ORCA" terminal rename --terminal "$NEW" --title "${TITLE:-🔨 $SLUG}" --json >/dev/null 2>&1 || true
else
# --- everything else --------------------------------------------------------------------------
  ARGS=$(ps -ww -o args= -p "$PID")
  FLAGS=""
  [[ $ARGS == *--dangerously-skip-permissions* ]] && FLAGS+=" --dangerously-skip-permissions"
  [[ $ARGS =~ --permission-mode\ ([a-zA-Z]+) ]] && FLAGS+=" --permission-mode ${BASH_REMATCH[1]}"
  [[ $ARGS == *--strict-mcp-config* ]] && FLAGS+=" --strict-mcp-config"
  [[ $ARGS =~ --settings\ ([^ ]+) ]] && FLAGS+=" --settings '${BASH_REMATCH[1]}'"
  if [[ $ARGS == *orca-agent-view* ]]; then
    PD=${ORCA_CLAUDE_AGENT_VIEW_PLUGIN_DIR:-$(ls -dt "$HOME/Library/Application Support/orca/claude-agent-view/"*/orca-agent-view 2>/dev/null | head -1)}
    [ -n "$PD" ] && FLAGS+=" --plugin-dir '$PD'"
  fi
  M_ARG=""; [[ $ARGS =~ --model\ ([^ ]+) ]] && M_ARG=${BASH_REMATCH[1]}
  M_ENV=$(envof "$PID" ANTHROPIC_MODEL); OLDROUTE=$(envof "$PID" ANTHROPIC_BASE_URL)
  if [ -n "$MODEL_OVERRIDE" ]; then MODEL=$MODEL_OVERRIDE
  elif [ -n "$M_ARG" ]; then MODEL=$M_ARG
  else case "$M_ENV" in
      opus*|claude-opus*) MODEL='opus[1m]';;
      fable*|claude-fable*) MODEL=fable;;
      sonnet*|claude-sonnet*) MODEL=sonnet;;
      haiku*|claude-haiku*) MODEL=haiku;;
      '') [[ ${OLDROUTE:-} == */kimi* ]] && die "$NAME runs Kimi through ${OLDROUTE}. Pass --model (e.g. --model 'opus[1m]') to move it to Claude"
          MODEL='opus[1m]';;
      *) die "$NAME runs model '$M_ENV' through ${OLDROUTE:-direct}. Pass --model to choose the Claude model it moves to";;
    esac; fi
  FLAGS="--model '$MODEL'$FLAGS"
  EXP=""
  for k in CLAUDE_CODE_EFFORT_LEVEL IPM_WORKER_SLUG IPM_TERMINAL CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION MAX_THINKING_TOKENS; do
    v=$(envof "$PID" $k); [ -n "$v" ] && EXP+="export $k='$v'; " || true
  done
  if [ -d "$CWD" ]; then GO="cd '$CWD'"; else echo "restart: $CWD is gone; starting in $WSPATH" >&2; GO="cd '$WSPATH'"; fi
  if [ $FRESH = 1 ]; then CLAUDE="claude $FLAGS"; else CLAUDE="claude --resume $SID $FLAGS"; fi
  CMD="$GO && ${EXP}$CLAUDE"

  # an orchestrator keeps (or gets) its 🎛 name
  ORCH_OF=$(grep -lE "^BF_ORCH_SURFACE='?$OLD'?$" "$(cd "$CWD" 2>/dev/null && git rev-parse --path-format=absolute --git-common-dir 2>/dev/null | sed 's#/\.git$##')/_bmad/handoff/cmux/"*.env 2>/dev/null || true)
  if [ -z "$TITLE" ]; then
    case "$OLD_TITLE" in ''|'Claude Code'|'✳ Claude Code'|Terminal\ *|Claude\ *) TITLE="";; *) TITLE=$OLD_TITLE;; esac
    if [ -n "$ORCH_OF" ] && [[ $TITLE != 🎛* ]]; then
      TITLE="🎛 orchestrator · $(basename "$(cd "$CWD" && git rev-parse --path-format=absolute --git-common-dir | sed 's#/\.git$##')")"
    fi
  fi
  stop "$PID"
  TARGS=(); [ -n "$TITLE" ] && TARGS=(--title "$TITLE")
  NEW=$("$ORCA" terminal create --worktree "id:$WTID" ${TARGS[@]+"${TARGS[@]}"} --command "$CMD" --json |
        python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["terminal"]["handle"])') ||
    die "could not open a new tab (old process already stopped). Start it by hand: $CMD"
fi

# --- verify --------------------------------------------------------------------------------
NPID=$(wait_claude "$NEW") || die "no claude came up in $NEW within 90 s (old pane $OLD left open)"
NROUTE=$(envof "$NPID" ANTHROPIC_BASE_URL); NROUTE=${NROUTE:-direct}
NNAME=$(sj "$NPID" name); NSID=$(sj "$NPID" sessionId)
[ "$NROUTE" = "$ROUTE" ] || echo "restart: WARNING new session route $NROUTE differs from a fresh shell's $ROUTE" >&2

# --- re-point builders that reported to the old tab -----------------------------------------
REPOINTED=""
for L in $(ps -axEww -o command= | grep -oE 'BF_LEDGER=[^ ]+' | sed 's/^BF_LEDGER=//' | sort -u) \
         $(ls "$(cd "$CWD" 2>/dev/null && git rev-parse --path-format=absolute --git-common-dir 2>/dev/null | sed 's#/\.git$##')/_bmad/handoff/cmux/"*.env 2>/dev/null || true); do
  [ -f "$L" ] && grep -qE "^BF_ORCH_SURFACE='?$OLD'?$" "$L" || continue
  sed -i '' -E "s#^BF_ORCH_SURFACE=.*#BF_ORCH_SURFACE=$NEW#; s#^BF_ORCH_PEER=$NAME\$#BF_ORCH_PEER=$NNAME#" "$L"
  S=$(sed -n 's/^BF_SLUG=//p' "$L"); B=$(sed -n 's/^BF_BUILDER_SURFACE=//p' "$L" | tr -d "'")
  REPOINTED+=" $S"
  if [ -n "$B" ] && claude_in "$B" >/dev/null; then
    send "$B" "Your orchestrator was restarted in a new tab. It is now $NNAME (was $NAME), tab $NEW, and your ledger points there. Use the new name for SendMessage." || true
  fi
done

# --- nudge -----------------------------------------------------------------------------------
MSG=""
if [ $NUDGE = 1 ] && [ $FRESH = 0 ] && [ "$LAST" = error ]; then
  MSG="Heads-up: this session was stopped and resumed in a new tab (route now: $ROUTE) because its last turn failed with an API error. Your peer name is now $NNAME (was $NAME). Background shells and Monitors from before the restart are gone, so re-arm any watch you still need. Check where things stand, then redo the failed step and continue."
fi
[ -n "$PROMPT" ] && MSG="${MSG:+$MSG }$PROMPT"
if [ -n "$MSG" ]; then
  wait_idle "$NPID" || echo "restart: $NNAME did not reach idle in 120 s; sending anyway" >&2
  send "$NEW" "$MSG" || echo "restart: could not send the nudge to $NEW" >&2
fi

[ $KEEP_OLD = 1 ] || "$ORCA" terminal close --terminal "$OLD" --json >/dev/null 2>&1 || echo "restart: could not close $OLD" >&2
echo "moved $NAME -> $NNAME  tab $OLD -> $NEW  session ${SID:0:8}$( [ "$NSID" != "$SID" ] && echo " -> ${NSID:0:8}")  route=$NROUTE${REPOINTED:+  re-pointed builders:$REPOINTED}${MSG:+  (nudged)}"
