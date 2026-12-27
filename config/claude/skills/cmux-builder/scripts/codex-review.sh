#!/usr/bin/env bash
# codex-review.sh [--base origin/main] [--model gpt-6-astra] [--effort low] [--timeout 540]
#                 [--no-tab] [--keep-tab] [--unread]
#
# Local review #2 of the builder loop (after the Claude `/code-review`, before the PR opens
# and the CT210 reviewer takes over). Codex reviews the COMMITTED diff of this worktree's
# branch against --base, in a cmux tab next to the caller so the human can watch it; this
# script blocks until it finishes and prints the review.
#
# Exit: 0 = no P0-P2 findings
#       1 = at least one P0-P2 finding (address each: fix it, or record why it is wrong)
#       2 = the review failed / timed out (codex may still be running in its tab) / came back
#           empty, not from the gateway, or in a format with findings this script could not parse
#       3 = refused before reviewing (dirty tree, no commits, no codex, bad args) -- NOT findings
#       4 = NOT READ WHOLE: no findings, but over all rounds of this branch Codex received under
#           95 % of the changed code lines. Re-run with --unread: that round gets only the files
#           with missing lines. Repeat until it says CLEAN. A coverage that cannot be measured is 2.
# Why: one long output is cut before Codex receives it, and the review never says so. On 2026-12-27
# a 1.9 MB diff came back "clean" with 52 % of its code lines received (codex-coverage.py).
# Codex tags findings [P0]..[P3]; P3 is a nit. P2 is NOT optional: in testing gpt-6-astra
# rated a plain off-by-one that returned NaN for every input as P2.
#
# Measured gotchas (2026-09-24, codex-cli 0.154.0) -- each is why a line below exists:
#   * `-c` overrides must go BEFORE the subcommand. `cg codex review -c model=x` makes the
#     subcommand's -c layer replace cg's gateway provider block and the call goes straight
#     to api.openai.com -> 401 "Missing bearer". `cg codex -c model=x review` works.
#   * The interactive TUI stops on "Do you trust the contents of this directory?" in any repo
#     not yet trusted -- even with --yolo. Worktrees inherit trust from the primary checkout.
#     `codex review` itself never asks, but the tab is watched anyway and the prompt is
#     answered with Enter (default = "Yes, continue"); codex then persists the trust itself.
#   * The TUI also opens on an "Update available" menu: check_for_update_on_startup=false.
#   * `codex review` prints the final review on STDOUT and its whole transcript on STDERR.
#   * No `~/.local/bin/cg` on the MBP (2026-10-03): cg is only the cg.sh shell function there,
#     which a script does not inherit, so a bare `codex` went to api.openai.com -> 401. The
#     provider block cg.sh's wrapper prepends is re-created below from CG_ACTIVE/CG_KEY, and
#     the key reaches the review tab (a fresh shell) through a 0600 file, never argv/scrollback.
#
# From a builder: call it by its literal path (a $VAR in the command defeats the pre-approved
# allow-list) with a Bash timeout of 600000.
set -euo pipefail
LIB="$HOME/.claude/skills/cmux-orchestrator/scripts/lib.sh"
# shellcheck disable=SC1090
. "$LIB"
# Refusals must not share exit 1 with "findings" (lib.sh's bf_die exits 1).
die() { echo "ERROR: $*" >&2; exit 3; }

BASE="origin/main"
MODEL="${CODEX_REVIEW_MODEL:-gpt-6-astra}"
EFFORT="${CODEX_REVIEW_EFFORT:-low}"
TIMEOUT=540          # fits inside the builder's 600s Bash ceiling
TAB=1 KEEP_TAB=0 UNREAD=0
while [ $# -gt 0 ]; do
  case "$1" in
    --base) BASE=$2; shift 2;;
    --model) MODEL=$2; shift 2;;
    --effort) EFFORT=$2; shift 2;;
    --timeout) TIMEOUT=$2; shift 2;;
    --no-tab) TAB=0; shift;;
    --keep-tab) KEEP_TAB=1; shift;;
    --unread) UNREAD=1; shift;;
    -h|--help) sed -n '2,35p' "$0"; exit 0;;
    *) die "unknown arg $1";;
  esac
done

WT=$(git rev-parse --show-toplevel 2>/dev/null) || die "not inside a git worktree"
cd "$WT"
BRANCH=$(git branch --show-current)
git fetch -q origin 2>/dev/null || echo "WARNING: git fetch failed; reviewing against the local $BASE" >&2
# The review reads COMMITS. Uncommitted edits would be silently left out of it.
# Untracked counts too: a new file never committed would silently fall outside the review.
if [ -n "$(git status --porcelain -- . ':(exclude)_bmad-output')" ]; then
  git status --short -- . ':(exclude)_bmad-output' >&2
  die "uncommitted changes (above) would not be reviewed. Commit first, then re-run."
fi
[ -n "$(git log --oneline "$BASE..HEAD" 2>/dev/null)" ] || die "no commits on $BRANCH beyond $BASE; nothing to review"

# The codex BINARY via the gateway helper when present. In an interactive zsh `codex` is a
# function that routes through cg; a script does not inherit that function.
# Without the binary, a shell that cg.sh put on the gateway (CG_ACTIVE + CG_KEY exported)
# gets the same provider block its `codex` wrapper prepends -- same keys, BEFORE the subcommand.
CG_PRE=() CG_SHIM=0 KEYFILE=""
CG_BIN=""
for c in "$HOME/.local/bin/cg" "$HOME/.local/bin/tpcg"; do [ -x "$c" ] && { CG_BIN=$c; break; }; done
if [ -n "$CG_BIN" ]; then CODEX=("$CG_BIN" codex)
else
  CODEX=("$(command -v codex)") || die "codex is not installed"
  if [ -n "${CG_ACTIVE:-}" ] && [ -n "${CG_KEY:-}" ]; then
    # cg.sh semantics: CG_CODEX_URL, when set, IS the codex base URL; else CG_URL + the path.
    CG_PRE=(-c model_provider=teamclaude
            -c model_providers.teamclaude.name=teamclaude
            -c "model_providers.teamclaude.base_url=${CG_CODEX_URL:-${CG_URL:-https://claude.ipmedia.com.br}/backend-api/codex}"
            -c model_providers.teamclaude.wire_api=responses
            -c model_providers.teamclaude.requires_openai_auth=false
            -c 'model_providers.teamclaude.env_http_headers={ "x-api-key" = "CG_KEY" }')
    CG_SHIM=1
  else
    echo "WARNING: no ~/.local/bin/cg or tpcg and this shell is not on the gateway (CG_ACTIVE/CG_KEY unset); codex will use its own auth" >&2
  fi
fi

# Artifacts live beside the ledger (gitignored, in the PRIMARY checkout) so the worktree stays
# clean for the collector; without a ledger they go to a temp dir.
SLUG="${BF_SLUG:-$(basename "$WT")}"
if [ -n "${BF_SLUG:-}" ] && { [ -z "${BF_LEDGER:-}" ] || [ ! -f "$BF_LEDGER" ]; }; then
  if _found=$(bf_find_ledger "$BF_SLUG" 2>/dev/null); then BF_LEDGER="$_found/$BF_SLUG.env"; fi
fi
if [ -n "${BF_LEDGER:-}" ]; then OUTDIR=$(dirname "$BF_LEDGER"); else OUTDIR="${TMPDIR:-/tmp}/codex-review"; fi
LEDGER_OK=0
if [ -n "${BF_SLUG:-}" ] && [ -n "${BF_LEDGER:-}" ] && [ -f "$BF_LEDGER" ]; then
  _bf_pinned_dir=$(cd "$(dirname "$BF_LEDGER")" && pwd -P); LEDGER_OK=1
fi
mkdir -p "$OUTDIR"
N=1; while [ -e "$OUTDIR/$SLUG.codex-review-$N.md" ]; do N=$((N + 1)); done
P="$OUTDIR/$SLUG.codex-review-$N"
REVIEW="$P.md" TRANSCRIPT="$P.log" DONE="$P.exit" RUNNER="$P.sh"
# The review tab is a fresh shell without this shell's CG_KEY, and env_http_headers reads
# the key from codex's ENVIRONMENT. So the runner exports it from a 0600 file beside the
# other artifacts and deletes the file as soon as it has read it; this script removes it on
# exit too. The key is never on a command line and never printed.
#
# Same for a shell routed by `cg env` (ANTHROPIC_BASE_URL + ANTHROPIC_API_KEY, settings.json
# off): `cg codex` in the tab only routes when it sees that pair with ANTHROPIC_BASE_URL equal
# to its CG_URL, so the runner gets the URLs below and ANTHROPIC_API_KEY through this file.
KEYVAR=""
CG_URL_EFF="${CG_URL:-}"
if [ -z "$CG_URL_EFF" ] && [ -n "${ANTHROPIC_API_KEY:-}" ] && [[ "${ANTHROPIC_BASE_URL:-}" =~ ^https?://[^/]+/?$ ]]; then
  CG_URL_EFF="${ANTHROPIC_BASE_URL%/}"
fi
CG_URL_EFF="${CG_URL_EFF:-$(tr -d '\r\n' < "$HOME/.config/claude-gateway/base" 2>/dev/null)}"
if [ $CG_SHIM = 1 ]; then KEYVAR=CG_KEY
elif [ -n "$CG_BIN" ] && [ "${CODEX[0]}" = "$CG_BIN" ] && [ -n "${ANTHROPIC_API_KEY:-}" ] \
     && [ -n "$CG_URL_EFF" ] && [ "${ANTHROPIC_BASE_URL:-}" = "$CG_URL_EFF" ]; then
  KEYVAR=ANTHROPIC_API_KEY; CG_URL=$CG_URL_EFF
fi
if [ -z "$KEYVAR" ] && [ -n "$CG_BIN" ] && [ -n "${ANTHROPIC_BASE_URL:-}" ] \
   && ! jq -e '.env.ANTHROPIC_BASE_URL // empty' "$HOME/.claude/settings.json" >/dev/null 2>&1; then
  die "this shell is on a gateway ($ANTHROPIC_BASE_URL) but codex cannot follow it (CG_URL=${CG_URL_EFF:-unset}); plain codex would 401 against api.openai.com. Export CG_URL to the pool this shell uses (and CG_KEY_FILE to its key), then re-run. Never 'codex login'."
fi
if [ -n "$KEYVAR" ]; then
  KEYFILE="$P.key"
  (umask 077; printf '%s' "${!KEYVAR}" > "$KEYFILE")
  trap 'rm -f "$KEYFILE"' EXIT
fi

# Codex REVIEWS; the builder fixes. --yolo lets codex run code (it smoke-tests), so snapshot
# the tree and flag anything it wrote -- a change the builder did not make must not be committed.
TREE_BEFORE=$(git status --porcelain --untracked-files=all | sed '/\.watchman-cookie-/d')

q() { printf '%q' "$1"; }
# ${arr[@]+...}: bash 3.2 (macOS /bin/bash) trips `set -u` on an empty array otherwise.
ARGS=(${CG_PRE[@]+"${CG_PRE[@]}"}
      --yolo -c check_for_update_on_startup=false -c "model=$MODEL" -c "model_reasoning_effort=$EFFORT"
      review)
COVERAGE="$(cd "$(dirname "$0")" && pwd)/codex-coverage.py"
# Every earlier round that wrote a review counts; this round's transcript goes last.
ROUNDS=()
for ((r = 1; r < N; r++)); do [ -s "$OUTDIR/$SLUG.codex-review-$r.log" ] && ROUNDS+=("$OUTDIR/$SLUG.codex-review-$r.log"); done
if [ $UNREAD = 1 ]; then
  [ ${#ROUNDS[@]} -gt 0 ] || die "--unread needs an earlier round of $SLUG in $OUTDIR"
  FILES=$(python3 "$COVERAGE" --base "$BASE" --unread "${ROUNDS[@]}") || die "the earlier rounds could not be measured (above)"
  [ -n "$FILES" ] || die "every changed code line was already received in an earlier round; nothing is unread"
  ARGS+=("Review the changes of this branch against $BASE in the files below, and only those. Read every changed line of each: run \`git diff $BASE...HEAD -- <file>\` for a few files at a time, and when an output says it was truncated, read the rest in smaller parts. The other files were reviewed before; open them only for context.
$FILES")
else
  ARGS+=(--base "$BASE")
fi
{
  echo '#!/usr/bin/env bash'
  echo "cd $(q "$WT") || { echo 97 > $(q "$DONE"); exit 97; }"
  echo "echo '== codex review round $N: $BRANCH vs $BASE ($MODEL, effort $EFFORT) =='"
  # The review tab is a fresh shell: carry this shell's gateway routing into it (URLs, not
  # secrets), or `cg codex` there compares a different CG_URL with ANTHROPIC_BASE_URL, finds
  # no match and execs plain codex -> 401 "Missing bearer" (kev-client-keys, 2026-10-08).
  for v in CG_URL CG_CODEX_URL ANTHROPIC_BASE_URL; do
    [ -n "${!v:-}" ] && echo "export $v=$(q "${!v}")"
  done
  if [ -n "$KEYFILE" ]; then
    echo "[ -r $(q "$KEYFILE") ] && $KEYVAR=\$(cat $(q "$KEYFILE")); export $KEYVAR; rm -f $(q "$KEYFILE")"
  fi
  # SHOW=1 (the tab) streams the transcript to the terminal; inline keeps it on disk only.
  printf '%s' "$(printf '%q ' "${CODEX[@]}" "${ARGS[@]}")"
  # </dev/null: with a non-tty stdin codex waits to read a prompt from it and never starts.
  echo "</dev/null > $(q "$REVIEW") 2> >(if [ \"\${SHOW:-0}\" = 1 ]; then tee $(q "$TRANSCRIPT") >&2; else cat > $(q "$TRANSCRIPT"); fi)"
  echo 'rc=$?; sleep 1'
  echo "echo \$rc > $(q "$DONE").tmp && mv $(q "$DONE").tmp $(q "$DONE")"
  echo "echo; echo \"== review done (exit \$rc) ==\"; cat $(q "$REVIEW")"
} > "$RUNNER"
chmod +x "$RUNNER"
logl() { [ $LEDGER_OK = 1 ] && [ -f "$BF_LEDGER" ] && bf_logline "$BF_SLUG" codex-review "$1" || true; }
logl "round $N started ($MODEL/$EFFORT vs $BASE)"

# herdr: the caller is a herdr pane, so the review tab is a herdr tab in the caller's
# workspace. RTAB is its tab id (closing the tab closes its pane); SURFACE is the pane.
SURFACE="" WS="" RTAB="" HERDR=0 ORCA=0
bf_caller_is_herdr && HERDR=1
bf_caller_is_orca && ORCA=1
r_key()   { if [ $HERDR = 1 ]; then herdr pane send-keys "$SURFACE" "$1" >/dev/null 2>&1; elif [ $ORCA = 1 ]; then BF_MUX=orca bf_send_key "$SURFACE" "$1"; else cmux send-key --workspace "$WS" --surface "$SURFACE" "$1" >/dev/null 2>&1; fi; }
r_read()  { if [ $HERDR = 1 ]; then herdr pane read "$SURFACE" --source recent --lines "$1" 2>/dev/null; elif [ $ORCA = 1 ]; then BF_MUX=orca bf_read "$SURFACE" "$1"; else cmux read-screen --workspace "$WS" --surface "$SURFACE" --lines "$1" 2>/dev/null; fi; }
r_close() { if [ $HERDR = 1 ]; then herdr tab close "$RTAB" >/dev/null 2>&1; elif [ $ORCA = 1 ]; then bf_orca terminal close --terminal "$SURFACE" --tab --json >/dev/null 2>&1; else cmux close-surface --workspace "$WS" --surface "$SURFACE" >/dev/null 2>&1; fi; }
if [ $TAB -eq 1 ] && [ $ORCA = 1 ]; then
  # orca: a terminal tab in the caller's Orca worktree; its --command is typed into the new
  # shell, so this is the whole launch (no separate send + Enter step below).
  WS=$ORCA_WORKTREE_ID
  OUT=$(bf_orca terminal create --worktree "id:$WS" --title "🔍 review $SLUG #$N" --command "cd $(q "$WT") && SHOW=1 bash $(q "$RUNNER")" --json 2>/dev/null || true)
  SURFACE=$(printf '%s' "$OUT" | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["terminal"]["handle"])' 2>/dev/null || true)
  [ -n "$SURFACE" ] && [ $LEDGER_OK = 1 ] && [ -f "$BF_LEDGER" ] && bf_set "$BF_SLUG" BF_REVIEW_TABS "$(grep '^BF_REVIEW_TABS=' "$(bf_ledger_file "$BF_SLUG")" 2>/dev/null | cut -d= -f2)${SURFACE},"
elif [ $TAB -eq 1 ] && [ $HERDR = 1 ]; then
  WS=$HERDR_WORKSPACE_ID
  OUT=$(herdr tab create --workspace "$WS" --cwd "$WT" --label "🔍 review $SLUG #$N" --no-focus 2>/dev/null || true)
  read -r RTAB SURFACE < <(printf '%s' "$OUT" | python3 -c 'import json,sys; p=json.load(sys.stdin)["result"]["root_pane"]; print(p["tab_id"], p["pane_id"])' 2>/dev/null) || true
  # Recorded (comma-separated: the ledger is SOURCED, so a space would break it) so the
  # trash collector can close a review tab left open after a failure.
  [ -n "$RTAB" ] && [ $LEDGER_OK = 1 ] && [ -f "$BF_LEDGER" ] && bf_set "$BF_SLUG" BF_REVIEW_TABS "$(grep '^BF_REVIEW_TABS=' "$(bf_ledger_file "$BF_SLUG")" 2>/dev/null | cut -d= -f2)${RTAB},"
elif [ $TAB -eq 1 ] && WS=$(bf_my_workspace 2>/dev/null) && [ -n "$WS" ]; then
  OUT=$(cmux new-surface --type terminal --workspace "$WS" --focus false 2>/dev/null || true)
  SURFACE=$(echo "$OUT" | sed -n 's/^OK \(surface:[0-9]*\).*/\1/p' | tail -1)
fi
if [ -n "$SURFACE" ]; then
  sleep 0.5
  if [ $ORCA = 1 ]; then :   # launched by terminal create --command above
  elif [ $HERDR = 1 ]; then
    herdr pane run "$SURFACE" "SHOW=1 bash $(q "$RUNNER")" >/dev/null
  else
    cmux rename-tab --workspace "$WS" --surface "$SURFACE" "🔍 review $SLUG #$N" >/dev/null 2>&1 || true
    # Short on purpose: a long `cmux send` loses its middle. The command lives in $RUNNER.
    cmux send --workspace "$WS" --surface "$SURFACE" -- "SHOW=1 bash $(q "$RUNNER")" >/dev/null
    sleep 0.7
    cmux send-key --workspace "$WS" --surface "$SURFACE" enter >/dev/null
  fi
  # `send-key enter` can return OK and submit nothing. The transcript file appearing is the
  # proof it started; one more Enter, then give up on the tab and run inline.
  started=0
  for i in $(seq 1 30); do
    [ -e "$TRANSCRIPT" ] && { started=1; break; }
    [ "$i" = 10 ] && r_key enter
    sleep 0.5
  done
  if [ $started -eq 0 ]; then
    echo "WARNING: the review tab $SURFACE never started; closing it and running inline" >&2
    r_close || true
    SURFACE=""
  else
    echo "==> codex review round $N running in tab $SURFACE ($MODEL, effort $EFFORT)"
  fi
fi
if [ -z "$SURFACE" ]; then
  echo "==> codex review round $N running inline ($MODEL, effort $EFFORT)"
  SHOW=0 bash "$RUNNER" >/dev/null 2>&1 &
fi

end=$(( $(date +%s) + TIMEOUT ))
while [ ! -e "$DONE" ]; do
  if [ "$(date +%s)" -ge "$end" ]; then
    echo "TIMEOUT after ${TIMEOUT}s. Codex is still running${SURFACE:+ in tab $SURFACE}; transcript: $TRANSCRIPT"
    echo "Re-run with a larger --timeout, or read $REVIEW once $DONE exists."
    logl "round $N timed out"
    exit 2
  fi
  # Answer codex's startup dialogs if one ever renders in the tab (Enter = the default:
  # "Yes, continue" on trust; the update menu is already suppressed by config).
  if [ -n "$SURFACE" ] && r_read 30 | grep -q "Do you trust the contents of this directory"; then
    echo "==> answering codex's trust prompt in $SURFACE"
    r_key enter || true
  fi
  sleep "${CODEX_REVIEW_POLL:-3}"
done
RC=$(cat "$DONE")

if [ "$RC" != 0 ] || [ ! -s "$REVIEW" ]; then
  echo "codex review FAILED (exit $RC). Tab left open${SURFACE:+ ($SURFACE)}. Transcript tail:"
  tail -15 "$TRANSCRIPT" 2>/dev/null || true
  logl "round $N failed exit=$RC"
  exit 2
fi
if ! grep -qE '^provider: (claude-gateway|teamclaude)$' "$TRANSCRIPT"; then
  echo "codex review did not reach the gateway ($(grep -m1 '^provider:' "$TRANSCRIPT" 2>/dev/null || echo 'no provider line')). Tab left open${SURFACE:+ ($SURFACE)}. Transcript: $TRANSCRIPT"
  logl "round $N: review did not reach the gateway"
  exit 2
fi
if [ -n "$SURFACE" ] && [ $KEEP_TAB -eq 0 ]; then
  r_close || true
fi

cat "$REVIEW"
TREE_AFTER=$(git -C "$WT" status --porcelain --untracked-files=all | sed '/\.watchman-cookie-/d')
if [ "$TREE_AFTER" != "$TREE_BEFORE" ]; then
  echo
  echo "WARNING: codex changed the worktree during the review (it should only read). Inspect and"
  echo "revert anything you did not write before committing:"
  diff <(printf '%s\n' "$TREE_BEFORE") <(printf '%s\n' "$TREE_AFTER") | sed -n 's/^> /  /p' || true
  logl "round $N: codex modified the worktree"
fi
c() { grep -cE "^[[:space:]]*- \[$1\]" "$REVIEW" || true; }
P0=$(c P0) P1=$(c P1) P2=$(c P2) P3=$(c P3)
BLOCK=$((P0 + P1 + P2))
if [ $((BLOCK + P3)) -eq 0 ] && grep -qiE 'review comment|\[P[0-9]' "$REVIEW"; then
  echo "== codex round $N: findings present but not in the '- [Pn]' shape; read them above. (saved: $REVIEW)"
  logl "round $N: unparsed findings"
  exit 2
fi
# An --unread round does not look at the files of earlier findings, so it cannot clear them: they
# stand until a round over the whole branch comes back without them (.whole = such a round ended
# with a readable review; a failed round has none and clears nothing).
OPEN=0
if [ $UNREAD = 1 ]; then
  for ((r = N - 1; r > 0; r--)); do
    n=$(grep -cE '^[[:space:]]*- \[P[012]\]' "$OUTDIR/$SLUG.codex-review-$r.md" || true)
    [ "$n" -eq 0 ] || echo "round $r reported $n finding(s) that this --unread round did not check again: $OUTDIR/$SLUG.codex-review-$r.md"
    OPEN=$((OPEN + n))
    [ ! -e "$OUTDIR/$SLUG.codex-review-$r.whole" ] || break
  done
else
  : > "$P.whole"
fi
echo
COV_RC=0
python3 "$COVERAGE" --base "$BASE" ${ROUNDS[@]+"${ROUNDS[@]}"} "$TRANSCRIPT" || COV_RC=$?
EXIT=0
if [ $BLOCK -gt 0 ]; then VERDICT="$BLOCK to address"; EXIT=1
elif [ $OPEN -gt 0 ]; then VERDICT="$OPEN of earlier rounds still open, fix them and run a whole round"; EXIT=1
elif [ $COV_RC = 0 ]; then VERDICT=CLEAN
elif [ $COV_RC = 4 ]; then VERDICT="NOT READ WHOLE, re-run with --unread"; EXIT=4
else VERDICT="NO VERDICT, coverage not measured"; EXIT=2
fi
echo "== codex round $N: P0=$P0 P1=$P1 P2=$P2 P3=$P3 -> $VERDICT (saved: $REVIEW)"
logl "round $N: P0=$P0 P1=$P1 P2=$P2 P3=$P3 -> $VERDICT"
exit $EXIT
