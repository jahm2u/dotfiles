#!/usr/bin/env bash
set -uo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
[ -f "$HERE/lib.sh" ] || { echo "FAIL lib.sh not found at $HERE/lib.sh"; exit 1; }
# shellcheck disable=SC1091
. "$HERE/lib.sh"

pass=0 fail=0
check() { # name want got
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else fail=$((fail + 1)); printf 'FAIL %s\n  want: %s\n  got:  %s\n' "$1" "$2" "$3"; fi
}
drift() { local want=$1 mode=$2; shift 2; printf '%s\n' "$@" | bf_launch_drift "$want" "$mode" | paste -sd ';' -; }

check "a builder launched as spawn.sh launches it does not drift" "" \
  "$(drift 'opus[1m]' yolo claude --model 'opus[1m]' --dangerously-skip-permissions --settings /x.json ANTHROPIC_BASE_URL=http://100.127.163.81:3456 ANTHROPIC_MODEL=)"
check "the 2026-11-20 herdr restore drifts on every count" \
  "model expected opus[1m], running default;bypass expected on, missing;gateway expected a Claude pool, running https://claude.ipmedia.com.br/kimi;env ANTHROPIC_MODEL=k3.1-pro[1m]" \
  "$(drift 'opus[1m]' yolo claude --resume 4379477a ANTHROPIC_BASE_URL=https://claude.ipmedia.com.br/kimi 'ANTHROPIC_MODEL=k3.1-pro[1m]' 'CG_KIMI_PINNED=k3.1-pro[1m]')"
check "--model=value is read like --model value" "" "$(drift sonnet yolo claude --model=sonnet --dangerously-skip-permissions)"
check "another Claude model is drift" "model expected opus[1m], running sonnet" "$(drift 'opus[1m]' yolo claude --model sonnet --dangerously-skip-permissions)"
check "a non-yolo mode must be the one passed" "permission-mode expected auto, running default" "$(drift 'opus[1m]' auto claude --model 'opus[1m]')"
check "a non-yolo mode that matches does not drift" "" "$(drift 'opus[1m]' auto claude --model 'opus[1m]' --permission-mode auto)"
check "a pinned default of another vendor is drift" "env ANTHROPIC_DEFAULT_OPUS_MODEL=k3.1-pro[1m]" \
  "$(drift 'opus[1m]' yolo claude --model 'opus[1m]' --dangerously-skip-permissions 'ANTHROPIC_DEFAULT_OPUS_MODEL=k3.1-pro[1m]')"
check "a builder asked to run on Kimi is not judged by the Claude route" "" \
  "$(drift 'k3.1-pro[1m]' yolo claude --model 'k3.1-pro[1m]' --dangerously-skip-permissions ANTHROPIC_BASE_URL=https://claude.ipmedia.com.br/kimi 'ANTHROPIC_MODEL=k3.1-pro[1m]')"

check "no tokens (the process exited before ps read it) is not drift" "" "$(printf '' | bf_launch_drift 'opus[1m]' yolo | paste -sd ';' -)"
check "a CG_KIMI pin on the Claude route is not drift by itself" "" \
  "$(drift 'opus[1m]' yolo claude --model 'opus[1m]' --dangerously-skip-permissions ANTHROPIC_BASE_URL=https://claude.ipmedia.com.br 'CG_KIMI_PINNED=k3.1-pro[1m]')"

# The watchdog itself: one poll against stubbed processes and a stubbed herdr pane.
TMP=$(mktemp -d)
# Every watchdog this file starts is recorded in $TMP/pids and stopped here, on success, failure
# or ctrl-c. Before this, poll() recorded the pid of a wrapping subshell, killed that, and left the
# watchdog itself looping with PPID 1 in a deleted dir: five per run, ten a day on the Mini.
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
case "$*" in *"pane read"*) printf '⏺ waiting\n❯ \n';; esac
exit 0
H
printf '#!/usr/bin/env bash\necho 4242\n' > "$TMP/bin/pgrep"
printf '#!/usr/bin/env bash\necho p4242; echo "n%s"\n' "$WT" > "$TMP/bin/lsof"
cat > "$TMP/bin/ps" <<'P'
#!/usr/bin/env bash
cat "$PS_LINE"
P
chmod +x "$TMP/bin/"*
poll() { # ps-line [interval] [seconds] -> the DRIFT lines the watchdog printed in that time
  printf '%s\n' "$1" > "$TMP/ps.line"; rm -rf "$CM/.watchdog"; : > "$TMP/out"
  # exec, so $! is the watchdog itself and not a subshell waiting on it.
  ( cd "$TMP/repo" && PATH="$TMP/bin:$PATH" HOME="$TMP/home" PS_LINE="$TMP/ps.line" \
      exec "$HERE/watchdog.sh" --interval "${2:-30}" > "$TMP/out" 2>/dev/null ) &
  local wd=$!; echo "$wd" >> "$TMP/pids"
  for _ in $(seq 1 20); do [ -f "$CM/.watchdog/x.state" ] && break; sleep 0.3; done
  sleep "${3:-1}"; stop_wd "$wd"; wait 2>/dev/null
  grep DRIFT "$TMP/out" || true
}
got=$(poll "claude --resume 4379477a ANTHROPIC_BASE_URL=https://claude.ipmedia.com.br/kimi ANTHROPIC_MODEL=k3.1-pro[1m]")
case "$got" in
  "[watchdog] x DRIFT -- pid 4242 is not the builder its ledger launched: model expected opus[1m], running default;bypass expected on, missing;gateway expected a Claude pool"*"Relaunch it: resume.sh x")
    pass=$((pass + 1)) ;;
  *) fail=$((fail + 1)); printf 'FAIL watchdog emits DRIFT for a Kimi-restored builder\n  got: %s\n' "$got" ;;
esac
got=$(poll "claude --model opus[1m] --dangerously-skip-permissions ANTHROPIC_BASE_URL=http://100.127.163.81:3456")
check "watchdog stays silent for a builder on its ledger's launch" "" "$got"
check "...and that silence is a poll that ran the drift check" "present|0" \
  "$([ -f "$CM/.watchdog/x.drift" ] && [ ! -s "$CM/.watchdog/x.drift" ] && echo present)|$(cat "$CM/.watchdog/x.driftn" 2>/dev/null)"
got=$(poll "claude --resume 4379477a ANTHROPIC_BASE_URL=https://claude.ipmedia.com.br/kimi" 1 3.5)
check "an unchanged drift is announced once, not every poll" "1 polls>=3" \
  "$(printf '%s\n' "$got" | grep -c DRIFT) polls>=$([ "$(cat "$CM/.watchdog/x.driftn" 2>/dev/null || echo 0)" -ge 3 ] && echo 3 || cat "$CM/.watchdog/x.driftn")"

printf '#!/usr/bin/env bash\nexit 1\n' > "$TMP/bin/pgrep"
got=$(poll "" 1 3.5)
check "no drift line when nothing runs in the worktree" "" "$got"
check "a pane with no claude in its worktree is announced once, after the first poll" "1" "$(grep -c NOCLAUDE "$TMP/out")"
check "...naming the fix" "yes" "$(grep -q 'NOCLAUDE -- no claude is running in .*Resume it: resume.sh x' "$TMP/out" && echo yes)"
printf '#!/usr/bin/env bash\necho 4242\n' > "$TMP/bin/pgrep"; chmod +x "$TMP/bin/pgrep"
poll "claude --model opus[1m] --dangerously-skip-permissions" 30 1 >/dev/null
check "a running claude never reads as NOCLAUDE" "0" "$(grep -c NOCLAUDE "$TMP/out")"

# bf_builder_pid against a real process (real pgrep and lsof): a process whose argv[0] is claude, in WT.
( cd "$WT" && exec -a claude sleep 30 ) & REAL=$!
sleep 0.5
check "bf_builder_pid finds the claude running in the worktree" "$REAL" "$(bf_builder_pid "$WT" || echo none)"
check "bf_builder_pid finds nothing for another directory" "none" "$(bf_builder_pid "$TMP" || echo none)"
kill "$REAL" 2>/dev/null; wait "$REAL" 2>/dev/null

# A watchdog whose directory is removed under it exits instead of polling a deleted dir forever.
G="$TMP/gone/repo"; mkdir -p "$G/_bmad/handoff/cmux"; git init -q "$G"
( cd "$G" && PATH="$TMP/bin:$PATH" HOME="$TMP/home" exec "$HERE/watchdog.sh" --interval 1 > "$TMP/gone.out" 2>/dev/null ) &
GWD=$!; echo "$GWD" >> "$TMP/pids"
sleep 1.5
check "a watchdog in a live dir keeps running" "running" "$(kill -0 "$GWD" 2>/dev/null && echo running || echo exited)"
rm -rf "$TMP/gone"
for _ in $(seq 1 20); do kill -0 "$GWD" 2>/dev/null || break; sleep 0.3; done
check "...and exits within a poll or two once that dir is gone" "exited" "$(kill -0 "$GWD" 2>/dev/null && echo running || echo exited)"
check "...saying why" "yes" "$(grep -q 'exiting -- .*/gone/repo is gone' "$TMP/gone.out" && echo yes)"
stop_wd "$GWD"; wait "$GWD" 2>/dev/null

echo "drift.test.sh: $pass passed, $fail failed"
[ "$fail" -eq 0 ] && [ "$pass" -eq 23 ]
