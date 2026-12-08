#!/usr/bin/env bash
# spawn.sh — create a worktree + cmux workspace + Claude builder for one spec.
#
# Usage:
#   spawn.sh --slug <kebab-slug> --spec <path-to-drafted-spec.md> [--issue <N>] \
#            [--base origin/main] [--model sonnet[1m]] [--effort low|medium|high|xhigh|max] [--mode yolo|auto|acceptEdits] [--focus] [--spec-dir _bmad-output/implementation-artifacts] [--mcp none|full] [--place tab|workspace] [--group repo|mine|none]
#            [--bmad-root <dir>] [--add-dir <dir>]... [--force]
#
# BMAD root: the nearest ancestor of the primary checkout (itself included) that carries the new
# BMAD runtime (_bmad/scripts/render_skill.py + .agents/skills/bmad-build). Normally the company
# brain (tp/baba-brain). It reaches the builder as BF_BMAD_ROOT and, when it is another repo, as
# --add-dir (skills load only up to the cwd's repo root; --add-dir loads that dir's .claude/skills
# and makes it writable under the builder's permission mode). --add-dir also names sibling
# worktrees a spec writes into.
#
# What it does (idempotent per slug: refuses if a ledger already exists):
#   1. git worktree add .claude/worktrees/wt-<slug> -b <branch> --no-track <base>   (Rule 20)
#   2. APFS-clone node_modules, admin-app/ and apps/caio-web/api/ node_modules from the primary (never symlink)
#   3. copy the spec into the worktree's _bmad-output/implementation-artifacts/spec-<slug>.md
#   4. write the ledger  _bmad/handoff/cmux/<slug>.env
#   5. cmux new-workspace (env BF_* set) running `claude --model <m> --permission-mode <mode> /cmux-builder`
#   6. add the workspace to the "🔨 <repo> builders" sidebar group (created on first use)
#   7. put a status pill on the ORCHESTRATOR's workspace so the human sees it in the sidebar
# Prints: the builder workspace ref on the last line.
#
# herdr: run from a herdr pane (HERDR_ENV=1) and steps 5-7 happen in herdr instead -- the
# builder is a new herdr TAB in the caller's workspace, or in the workspace labelled $BF_HERDR_BUILDERS_WS (found or created),
# Claude is started there with `herdr agent start` under an agent name (b-<slug>), and the
# ledger records BF_MUX=herdr plus the server socket, tab, pane and agent name. Steps 1-4
# are identical. --group does not apply (herdr has no sidebar folders).
#
# Orca: run from an Orca terminal (TERM_PROGRAM=Orca) and the builder is a new Orca terminal
# TAB in the orchestrator's Orca worktree, titled "🔨 <slug>" (the title doubles as the phase
# pill). The ledger records BF_MUX=orca, the terminal handle and its paneKey. --place and
# --group do not apply.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck disable=SC1091
. "$HERE/lib.sh"

SLUG="" SPEC="" ISSUE="" BASE="origin/main" MODEL="sonnet[1m]" EFFORT="medium" MODE="yolo" FOCUS="false" MCP="none" GROUP="repo" PLACE="tab" SPEC_DIR="_bmad-output/implementation-artifacts" BMAD_ROOT="" ORCH_PEER="${BF_ORCH_PEER:-}" FORCE=0
ADD_DIRS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --slug) SLUG=$2; shift 2;;
    --spec) SPEC=$2; shift 2;;
    --issue) ISSUE=$2; shift 2;;
    --base) BASE=$2; shift 2;;
    --model) MODEL=$2; shift 2;;
    --effort) EFFORT=$2; shift 2;;
    --mode) MODE=$2; shift 2;;
    --focus) FOCUS="true"; shift;;
    --spec-dir) SPEC_DIR=$2; shift 2;;
    --mcp) MCP=$2; shift 2;;   # none (default) | full
    --place) PLACE=$2; shift 2;; # tab (default: a tab in THIS workspace) | workspace (its own sidebar row)
    --group) GROUP=$2; shift 2;;
    --bmad-root) BMAD_ROOT=$2; shift 2;;
    --orch-peer) ORCH_PEER=$2; shift 2;; # the orchestrator's Claude Code peer name (ListAgents header): reports then travel by SendMessage
    --force) FORCE=1; shift;;
    --add-dir) ADD_DIRS+=("$2"); shift 2;; # repo (default: "🔨 <repo> builders" folder, orchestrator as its header) | mine (the orchestrator's own group) | none
    *) bf_die "unknown arg $1";;
  esac
done
[ -n "$SLUG" ] || bf_die "--slug required"
case "$EFFORT" in ""|low|medium|high|xhigh|max) ;; *) bf_die "--effort must be low|medium|high|xhigh|max: $EFFORT";; esac
[[ "$SLUG" =~ ^[a-z0-9][a-z0-9-]*$ ]] || bf_die "slug must be kebab-case: $SLUG"
if [ ! -f "$SPEC" ]; then
  # a relative --spec is tried against the cwd first, then the primary checkout (orchestrators
  # often run from a worktree or another directory than the one they drafted the spec in)
  alt="$(bf_primary_root)/$SPEC"; [ -f "$alt" ] && SPEC=$alt
fi
[ -f "$SPEC" ] || bf_die "--spec file not found: $SPEC (tried the cwd and the primary checkout; pass an absolute path)"
grep -q '^status:' "$SPEC" || bf_die "spec has no 'status:' frontmatter (use bmad-build's plan-template.md)"

ORCH_CWD="$PWD"      # the orchestrator's own checkout; org chats run in Baba{F,f}low-<ORG>
ROOT=$(bf_primary_root)
command -v uv >/dev/null || bf_die "uv not found (brew install uv): bmad-build renders through it"
if [ -z "$BMAD_ROOT" ]; then
  d=$ROOT
  while [ "$d" != / ]; do
    if [ -f "$d/_bmad/scripts/render_skill.py" ]; then BMAD_ROOT=$d; break; fi
    d=$(dirname "$d")
  done
fi
[ -n "$BMAD_ROOT" ] && [ -f "$BMAD_ROOT/_bmad/scripts/render_skill.py" ] \
  || bf_die "no BMAD runtime at or above $ROOT (run the bmad skill's setup in the brain, or pass --bmad-root). A legacy _bmad/ tree without scripts/render_skill.py does not count."
BMAD_ROOT=$(cd "$BMAD_ROOT" && pwd -P)
[ -d "$BMAD_ROOT/.agents/skills/bmad-build" ] || bf_die "$BMAD_ROOT has no .agents/skills/bmad-build"
if [ "$BMAD_ROOT" != "$(cd "$ROOT" && pwd -P)" ]; then ADD_DIRS=("$BMAD_ROOT" ${ADD_DIRS[@]+"${ADD_DIRS[@]}"}); fi
ADD_DIR_FLAGS=()
for d in ${ADD_DIRS[@]+"${ADD_DIRS[@]}"}; do
  [ -d "$d" ] || bf_die "--add-dir is not a directory: $d"
  ADD_DIR_FLAGS+=(--add-dir "$(cd "$d" && pwd -P)")
done
echo "==> BMAD root $BMAD_ROOT${ADD_DIRS[@]+ (add-dir: ${ADD_DIRS[*]})}"
LEDGER=$(bf_ledger_file "$SLUG")
[ ! -f "$LEDGER" ] || bf_die "ledger already exists for '$SLUG' ($LEDGER). Run the trash collector first, or pick another slug."
while IFS= read -r r; do
  [ ! -f "$r/_bmad/handoff/cmux/$SLUG.env" ] || bf_die "ledger already exists for '$SLUG' in another repo ($r/_bmad/handoff/cmux/$SLUG.env); slugs must be unique across repos. Collect it first, or pick another slug."
done < <(bf_known_roots "$ROOT")

ROOTS_FILE=$(bf_roots_file)
live_builders() {
  local r f
  bf_known_roots "$ROOT" | while IFS= read -r r; do
    for f in "$r"/_bmad/handoff/cmux/*.env; do
      [ -f "$f" ] || continue
      ( unset BF_MUX BF_HERDR_SOCKET BF_BUILDER_TAB BF_BUILDER_AGENT BF_BUILDER_WS BF_BUILDER_SURFACE
        set -a; # shellcheck disable=SC1090
        . "$f"; set +a
        bf_herdr_env
        bf_builder_alive && echo "$(basename "$r")/$(basename "$f" .env)" ) || true
    done
  done
}
MAX_BUILDERS=${BF_MAX_BUILDERS:-3}
[[ "$MAX_BUILDERS" =~ ^[0-9]+$ ]] || bf_die "BF_MAX_BUILDERS must be a whole number: $MAX_BUILDERS"
CORES=$(sysctl -n hw.ncpu 2>/dev/null || nproc 2>/dev/null || true)
if [ -n "${BF_MAX_LOAD:-}" ]; then MAX_LOAD=$BF_MAX_LOAD
elif [[ "$CORES" =~ ^[0-9]+$ ]]; then MAX_LOAD=$((2 * CORES))
else MAX_LOAD=""; fi
LOAD1=$({ sysctl -n vm.loadavg 2>/dev/null || cat /proc/loadavg 2>/dev/null; } | tr -d '{}' | awk 'NF {print $1; exit}')
LIVE=$(live_builders)
NLIVE=$(printf '%s\n' "$LIVE" | grep -c . || true)
OVER=""
[ "$NLIVE" -ge "$MAX_BUILDERS" ] && OVER="builders"
if ! [[ "$LOAD1" =~ ^[0-9]+([.][0-9]+)?$ && "$MAX_LOAD" =~ ^[0-9]+([.][0-9]+)?$ ]]; then OVER="$OVER${OVER:+, }load unreadable"
elif awk -v l="$LOAD1" -v m="$MAX_LOAD" 'BEGIN { exit !(l > m) }'; then OVER="$OVER${OVER:+, }load"; fi
CAPACITY="$NLIVE live builders on this host (max BF_MAX_BUILDERS=$MAX_BUILDERS)${LIVE:+: $(printf '%s' "$LIVE" | tr '\n' ' ' | sed 's/ $//')}; 1-min load ${LOAD1:-unknown} (max BF_MAX_LOAD=${MAX_LOAD:-unknown}, ${CORES:-?} cores)"
if [ -z "$OVER" ]; then
  echo "==> capacity: $NLIVE/$MAX_BUILDERS live builders, load $LOAD1/$MAX_LOAD"
elif [ "$FORCE" = 1 ]; then
  echo "==> --force: spawning past the cap ($OVER). $CAPACITY"
else
  bf_die "refusing to spawn '$SLUG' ($OVER): $CAPACITY. Wait for a builder to finish and collect it, set BF_MAX_BUILDERS / BF_MAX_LOAD higher for this spawn, or pass --force (recorded as BF_FORCED=1 in the ledger)."
fi

if bf_caller_is_herdr; then MUX=herdr; elif bf_caller_is_orca; then MUX=orca; else MUX=cmux; fi
export BF_MUX=$MUX
ORCH_WS=$(bf_my_workspace) || bf_die "cannot identify the orchestrator's cmux workspace (not inside cmux or herdr?)"
[ -n "$ORCH_WS" ] || bf_die "cannot identify the orchestrator's workspace"
HERDR_SOCK=""; [ "$MUX" = herdr ] && HERDR_SOCK="${HERDR_SOCKET_PATH:-}"
# Surface too: builders are tabs in this same workspace, so the workspace ref alone
# cannot tell report.sh which prompt is the orchestrator's. Non-fatal if unavailable --
# report.sh falls back to the workspace-only form.
ORCH_SURFACE=$(bf_my_surface 2>/dev/null || echo "")
WT="$ROOT/.claude/worktrees/wt-$SLUG"
[ ! -e "$WT" ] || bf_die "worktree path already exists: $WT"
# Slugs conventionally lead with the issue number already; never write fix/71-71-foo.
if [ -n "$ISSUE" ]; then
  case "$SLUG" in "$ISSUE"-*|gh-"$ISSUE"-*) BRANCH="fix/${SLUG}";; *) BRANCH="fix/${ISSUE}-${SLUG}";; esac
else BRANCH="feat/${SLUG}"; fi
git -C "$ROOT" show-ref --verify --quiet "refs/heads/$BRANCH" && bf_die "branch already exists: $BRANCH"

# Gateway routing, PER PANE. A builder routes the way the pane that spawned it routes:
# the MP hives export their own ANTHROPIC_* (their gateway, their key, their model
# names) into each seat's shell, so if this shell carries them they are passed through
# verbatim. Only a shell with no routing of its own falls back to `cg env`, which prints
# this machine's stored key + pool as exports (no settings.json write). Nothing is
# written globally: an `env` block in ~/.claude/settings.json beats a shell export, so
# a global `cg on` on a box that also hosts hive seats would silently redirect them --
# which is why such a box runs `cg off` and relies on this instead. Values never reach
# the ledger or the log; the key must not end up in a file.
GW_VARS=(ANTHROPIC_BASE_URL ANTHROPIC_API_KEY ANTHROPIC_CUSTOM_HEADERS ANTHROPIC_MODEL
         ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_SONNET_MODEL ANTHROPIC_DEFAULT_HAIKU_MODEL
         ANTHROPIC_DEFAULT_FABLE_MODEL CLAUDE_CODE_SUBAGENT_MODEL CG_ACTIVE CG_KEY_FILE CG_URL)
GW_SRC=""
if [ -n "${ANTHROPIC_BASE_URL:-}" ]; then GW_SRC="this pane's exports"
  if [ -z "${CG_URL:-}" ] && [[ "$ANTHROPIC_BASE_URL" =~ ^https?://[^/]+/?$ ]]; then CG_URL=${ANTHROPIC_BASE_URL%/}; fi
elif GW_CG=$(command -v tpcg || command -v cg) && GW_OUT=$($GW_CG env); then eval "$GW_OUT"; GW_SRC="$GW_CG env"
  # Pin CG_URL to the URL cg just chose, so every cg the builder runs later (cg codex, and
  # codex-review.sh's review tab) routes to the SAME place. Without it, a builder moved to
  # another URL failed cg codex's ANTHROPIC_BASE_URL == CG_URL check and fell back to plain
  # codex -> 401 (kev-client-keys, 2026-10-08). herdr tabs cannot reach the LAN address
  # (macOS Local Network privacy, EHOSTUNREACH) but can reach tailscale, so the Mac's
  # ~/.config/claude-gateway/base points at http://claude-gateway:3457.
  CG_URL=${CG_URL:-$ANTHROPIC_BASE_URL}
fi   # cg env says on stderr why it refused (tpcg on a Mac where IPMedia's cg owns the name)
GH_OWNER=$(git -C "$ROOT" remote get-url origin 2>/dev/null | sed -nE 's#.*github\.com[:/]([^/]+)/.*#\1#p')
# A builder asked for a Claude model must not inherit a Kimi route: /kimi answers every model as
# Kimi, so on 2026-11-01 and again on 2026-11-14 builders spawned with opus[1m] ran as k3.1-pro and
# their codex review called /kimi/backend-api/codex (404). The Kimi sticky belongs to the MP hives
# (Jeff 2026-11-01), so a jahm2u repo refuses and any other repo is warned. To run a builder on
# Kimi on purpose, pass the Kimi model with --model.
is_claude_model() { [[ "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" =~ claude|opus|sonnet|haiku|fable ]]; }
GW_KIMI=""
if [ -n "$GW_SRC" ] && is_claude_model "$MODEL"; then
  [[ "${ANTHROPIC_BASE_URL:-}" =~ /kimi/?$ ]] && GW_KIMI="ANTHROPIC_BASE_URL=$ANTHROPIC_BASE_URL"
  for v in ANTHROPIC_MODEL ANTHROPIC_DEFAULT_OPUS_MODEL ANTHROPIC_DEFAULT_SONNET_MODEL ANTHROPIC_DEFAULT_HAIKU_MODEL \
           ANTHROPIC_DEFAULT_FABLE_MODEL CLAUDE_CODE_SUBAGENT_MODEL; do
    if [ -n "${!v:-}" ] && ! is_claude_model "${!v}"; then GW_KIMI="$GW_KIMI${GW_KIMI:+, }$v=${!v}"; fi
  done
fi
if [ -n "$GW_KIMI" ]; then
  GW_KIMI_MSG="'$SLUG' asked for $MODEL but the route from $GW_SRC is not Claude ($GW_KIMI), so it would run on Kimi. Export the Claude pool for this repo in this shell (ANTHROPIC_BASE_URL, ANTHROPIC_API_KEY, CG_URL; unset the model variables) and spawn again, or pass the Kimi model with --model to mean it."
  [ "$GH_OWNER" = jahm2u ] && bf_die "refusing to spawn $GW_KIMI_MSG"
  echo "WARNING: $GW_KIMI_MSG" >&2
fi
GW_ENVS=()
for v in "${GW_VARS[@]}"; do [ -n "${!v:-}" ] && GW_ENVS+=(--env "$v=${!v}"); done
# IPMedia's cg.sh, sourced by every interactive zsh, re-activates its cached pool when its
# sticky file exists and CG_ACTIVE is unset -- overwriting the ANTHROPIC_* the pane was created
# with and pinning every model to the saved Kimi default. On 2026-11-01 two builders spawned
# with opus[1m] from a TP-pool pane ran as k3.1-pro on /kimi. cg.sh keeps a preset
# CG_STICKY_FILE, so a builder pane that inherits routing points it at a file that never exists.
[ -n "$GW_SRC" ] && GW_ENVS+=(--env "CG_STICKY_FILE=$HOME/.config/claude-gateway/.sticky-off-for-builders")
if [ -z "${GH_TOKEN:-}" ] && [ -n "$GH_OWNER" ] && GH_PIN=$(gh auth token --user "$GH_OWNER" 2>/dev/null); then
  GH_TOKEN=$GH_PIN
fi
if [ -n "${GH_TOKEN:-}" ]; then
  GW_ENVS+=(--env "GH_TOKEN=$GH_TOKEN")
  echo "==> gh for the builder pinned to ${GH_OWNER:-the caller GH_TOKEN}"
fi
# Builders on jahm2u repos commit, push and open PRs as jahm-builder[bot] (homelab scripts/gh-bot,
# 2026-12-08), so Jeff can approve their PRs. The app is installed on jahm2u repos only. BF_GH_BOT=0
# in the orchestrator's env builds as jahm2u instead. Fails closed: a missing kit or a failed mint
# stops the spawn, because a builder without the bot env would push as Jeff without a word.
# GH_BOT_KV is the exports minus PATH, for the launchers whose env is set BEFORE the shell's own init
# (herdr, cmux workspace): zsh init puts /opt/homebrew/bin first again, so there the builder reaches
# the gh shim by its full path (cmux-builder: GH_BOT=1).
GH_BOT_DIR="$HOME/.local/lib/gh-bot" GH_BOT=0 GH_BOT_KV=() GH_BOT_ENVARGS=()
if [ "$GH_OWNER" = jahm2u ] && [ "${BF_GH_BOT:-1}" != 0 ]; then
  [ -x "$GH_BOT_DIR/gh-bot-env" ] \
    || bf_die "builders on jahm2u repos act as jahm-builder[bot], but $GH_BOT_DIR is not installed: run homelab scripts/gh-bot/install.sh (or BF_GH_BOT=0 to build as jahm2u)"
  "$GH_BOT_DIR/gh-bot-token" >/dev/null \
    || bf_die "could not mint a jahm-builder[bot] token, so the builder could not push or open its PR as the bot (BF_GH_BOT=0 builds as jahm2u)"
  while IFS= read -r kv; do GH_BOT_KV+=("$kv"); done < <(bash -c 'eval "$("$1/gh-bot-env")"
    for v in $("$1/gh-bot-env" | sed -n "s/^export \([A-Z0-9_]*\)=.*/\1/p"); do [ "$v" = PATH ] || printf "%s=%s\n" "$v" "${!v}"; done' _ "$GH_BOT_DIR")
  [ "${#GH_BOT_KV[@]}" -ge 5 ] || bf_die "gh-bot-env printed ${#GH_BOT_KV[@]} exports; expected the git credential and identity set"
  for kv in "${GH_BOT_KV[@]}"; do GH_BOT_ENVARGS+=(--env "$kv"); done
  GH_BOT=1
  echo "==> the builder commits, pushes and opens PRs as jahm-builder[bot]"
fi
[ -n "$GW_SRC" ] && echo "==> gateway env for the builder from $GW_SRC (${ANTHROPIC_BASE_URL%%/teamclaude*})" \
  || echo "==> no gateway env in this pane and no cg key: the builder uses its own login / global settings"

echo "==> fetching $BASE"
git -C "$ROOT" fetch -q origin
echo "==> git worktree add $WT -b $BRANCH --no-track $BASE"
# --no-track is REQUIRED. Without it git sets the new branch's upstream to origin/main
# (branch.autoSetupMerge defaults on for a remote-tracking start point), and then every
# `git status` in the worktree reports "Your branch and 'origin/main' have diverged,
# and have N and M different commits each" -- noise with no real remote counterpart --
# and a `git pull` there would try to merge main INTO the feature branch. The builder's
# first push is `git push -u origin <branch>` (see cmux-builder section 2), which is what
# sets the branch's own remote ref as upstream.
git -C "$ROOT" worktree add -q "$WT" -b "$BRANCH" --no-track "$BASE"

echo "==> node_modules clones"
# APFS clones, never symlinks: an npm ci through a link rewrote the PRIMARY's tree for every
# builder (jahm2u/ajuda-brain issue 400). A clone shares disk blocks until written (~25 s for
# ajudaduda's 166k files) and is a real dir, so the `node_modules/` ignore rule matches it.
# caio-web's API keeps its own node_modules (@nestjs/testing lives only there). apps/duda-mobile
# is left to the builder (real-node-modules.sh), as before.
bf_clone_node_modules "$ROOT" "$WT" node_modules admin-app/node_modules apps/caio-web/api/node_modules

# Claude Code's file-based memory lives at ~/.claude/projects/<cwd-slug>/memory/, keyed by the
# CWD, with no git awareness and no fallback to the parent repo. A worktree is a different cwd,
# so without this link every builder starts with ZERO curated memories and none of the repo's
# house rules reach it. The link is two-way on purpose: a memory the builder saves is visible
# everywhere immediately. (Two worktrees saving at the same moment can race on the MEMORY.md
# index line; if an index entry goes missing, re-add it -- the memory file itself was written.)
echo "==> memory symlink"
# Every non-alphanumeric character becomes a dash, not just the slashes. pwd -P first: an
# unexpanded ~ or a symlinked path slugifies to a directory that does not exist, and the
# mkdir + ln below would then succeed in the wrong place.
bf_slug_path() { printf '%s' "$1" | sed 's|[^A-Za-z0-9]|-|g'; }
# $ROOT is already physical (bf_primary_root resolves it), so these normally agree. They differ
# only when the repo itself sits under a symlink, and then it is not knowable from here which
# form Claude Code keyed its projects dir on -- so read whichever one actually has the memories,
# and write the worktree link under BOTH forms when they differ.
MAIN_SLUG=$(bf_slug_path "$(cd "$ROOT" && pwd -P)")
MAIN_SLUG_L=$(bf_slug_path "$ROOT")
WT_SLUG=$(bf_slug_path "$(cd "$WT" && pwd -P)")
WT_SLUG_L=$(bf_slug_path "$WT")
MEM_SRC=""
for cand in "$MAIN_SLUG" "$MAIN_SLUG_L"; do
  if [ -d "$HOME/.claude/projects/$cand/memory" ]; then MEM_SRC=$cand; break; fi
done
if [ -n "$MEM_SRC" ]; then
  for dest in "$WT_SLUG" "$WT_SLUG_L"; do
    if [ "$dest" = "$MEM_SRC" ]; then continue; fi
    mkdir -p "$HOME/.claude/projects/$dest"
    # A leftover link whose target is gone reads as ABSENT to -e, and ln then fails "File exists".
    if [ -L "$HOME/.claude/projects/$dest/memory" ] && [ ! -e "$HOME/.claude/projects/$dest/memory" ]; then
      rm "$HOME/.claude/projects/$dest/memory"
    fi
    [ -e "$HOME/.claude/projects/$dest/memory" ] || \
      ln -s "$HOME/.claude/projects/$MEM_SRC/memory" "$HOME/.claude/projects/$dest/memory"
    echo "    $dest/memory -> $MEM_SRC/memory"
    # a trailing `[ ... ] && break` here would leave the loop non-zero under set -e
    if [ "$WT_SLUG" = "$WT_SLUG_L" ]; then break; fi
  done
else
  # A mis-derived slug and a genuinely absent memory directory skip IDENTICALLY. Print what
  # does exist so the difference is visible, and say the builder started without memories
  # rather than letting silence read as success.
  echo "    WARNING: no memory dir at ~/.claude/projects/$MAIN_SLUG/memory" >&2
  echo "    builder starts WITHOUT curated memories. Projects matching this repo:" >&2
  found=0
  for d in "$HOME"/.claude/projects/*"$(basename "$ROOT")"*; do
    [ -d "$d" ] || continue
    echo "      $(basename "$d")" >&2; found=1
  done
  [ $found -eq 1 ] || echo "      (none)" >&2
fi

SPEC_DIR="$WT/$SPEC_DIR"
mkdir -p "$SPEC_DIR"
SPEC_IN_WT="$SPEC_DIR/spec-$SLUG.md"
cp "$SPEC" "$SPEC_IN_WT"
echo "==> spec at $SPEC_IN_WT"

cat > "$LEDGER" <<LEDGER
BF_SLUG=$SLUG
BF_ISSUE=$ISSUE
BF_BRANCH=$BRANCH
BF_WORKTREE=$WT
BF_SPEC=$SPEC_IN_WT
BF_ORCH_WS=$ORCH_WS
BF_ORCH_SURFACE=$ORCH_SURFACE
BF_ORCH_PEER=$ORCH_PEER
BF_MODEL=$MODEL
BF_EFFORT=$EFFORT
BF_MODE=$MODE
BF_MCP=$MCP
BF_GH_BOT=$GH_BOT
BF_STATUS=spawning
BF_PR=
BF_CREATED=$(bf_now)
BF_BUILDER_WS=
BF_BUILDER_SURFACE=
BF_MUX=$MUX
BF_HERDR_SOCKET=$HERDR_SOCK
BF_BUILDER_TAB=
BF_BUILDER_AGENT=
BF_BMAD_ROOT=$BMAD_ROOT
BF_ADD_DIRS='${ADD_DIRS[*]+${ADD_DIRS[*]}}'
BF_FORCED=$FORCE
LEDGER
{ mkdir -p "$(dirname "$ROOTS_FILE")" && { grep -qxF "$ROOT" "$ROOTS_FILE" 2>/dev/null || printf '%s\n' "$ROOT" >> "$ROOTS_FILE"; }; } \
  || echo "WARNING: could not record $ROOT in $ROOTS_FILE; spawns from other repos will not count its builders" >&2
bf_logline "$SLUG" spawning "worktree=$WT branch=$BRANCH base=$BASE orch=$ORCH_WS"
SHARED_ROOTS=("$ROOT")
for d in ${ADD_DIRS[@]+"${ADD_DIRS[@]}"}; do
  r=$(cd "$d" && bf_cwd_root 2>/dev/null) && SHARED_ROOTS+=("$r")
done
bf_shared_snapshot "$SLUG" "$WT" "${SHARED_ROOTS[@]}" \
  || echo "WARNING: shared-state snapshot failed; report.sh and collect.sh will not check this builder's drift" >&2

# The builder skill reads BF_* from its environment; the ledger path lets report.sh find the rest.
# MCP servers are the builder's biggest fixed context cost (this repo's babaflow MCP alone is
# ~78k tokens per turn; a Haiku builder started at 86% context and an Opus one auto-compacted
# before its second report). Default: no MCP servers. --mcp full keeps the project's config.
MCPFLAG=""; [ "$MCP" = "none" ] && MCPFLAG="--strict-mcp-config"
# The builder's own tooling (report.sh, git, gh, node/npm/npx, cmux, read-only shell) is
# pre-approved through a settings file so routine work never stops on a permission prompt in
# ANY mode; force-push, hard reset, ssh and rm -rf stay denied there.
SETTINGS="$HOME/.claude/skills/cmux-builder/builder-settings.json"
# An MCP-free builder also runs without the context-mode plugin: its PreToolUse hook redirects
# gradle/maven/curl to ctx_execute whenever ANY session on the machine has the MCP server up, and a
# --strict-mcp-config builder has no such tool, so the build is refused (Jeff 2026-11-13: allow
# build tools for builders). The variant is regenerated from the base file on every launch.
# It turns off EVERY plugin this machine or the worktree knows, not only context-mode: an
# interactive claude (2.1.326) drops the --agents definitions as soon as any plugin loads
# (marketplace, project or --plugin-dir), so one enabled plugin costs the builder ux-evidence,
# frame-reviewer and ux-lift. Print mode keeps them, which is why a `claude -p` probe looks fine.
if [ "$MCP" = none ]; then
  NOMCP_SETTINGS="${SETTINGS%.json}.nomcp.json"
  PLUGIN_SRCS=()
  for f in "$HOME/.claude/settings.json" "$HOME/.claude/plugins/installed_plugins.json" \
           "$WT/.claude/settings.json" "$WT/.claude/settings.local.json"; do
    [ -f "$f" ] && jq -e . "$f" >/dev/null 2>&1 && PLUGIN_SRCS+=("$f")
  done
  jq -s '(map((.enabledPlugins // {}) + (.plugins // {}) | keys) | add) as $known
         | .[0] | .enabledPlugins = (reduce $known[] as $k ({}; .[$k] = false))
         | .enabledPlugins["context-mode@context-mode"] = false' \
    "$SETTINGS" ${PLUGIN_SRCS[@]+"${PLUGIN_SRCS[@]}"} > "$NOMCP_SETTINGS.$$" \
    && mv "$NOMCP_SETTINGS.$$" "$NOMCP_SETTINGS" && SETTINGS="$NOMCP_SETTINGS" \
    || { rm -f "$NOMCP_SETTINGS.$$"; echo "WARNING: could not write $NOMCP_SETTINGS; builder keeps its plugins, so it cannot run gradle and loses the --agents helpers (ux-evidence, frame-reviewer, ux-lift)" >&2; }
else
  echo "NOTE: --mcp $MCP keeps the plugins on, and an interactive claude with any plugin loaded drops --agents: this builder will NOT have ux-evidence, frame-reviewer or ux-lift" >&2
fi
case "$MODE" in
  yolo) MODEFLAG="--dangerously-skip-permissions";;   # trusted spec in its isolated worktree: no prompts at all
  *)    MODEFLAG="--permission-mode $MODE";;
esac
ADDDIRSTR=""; for d in ${ADD_DIR_FLAGS[@]+"${ADD_DIR_FLAGS[@]}"}; do case "$d" in --add-dir) ADDDIRSTR="$ADDDIRSTR --add-dir";; *) ADDDIRSTR="$ADDDIRSTR '$d'";; esac; done
EFFORTFLAG=""; [ -n "$EFFORT" ] && EFFORTFLAG=" --effort $EFFORT"
# Helper agents (ux-evidence, frame-reviewer) go in through --agents, the one route that keeps an
# agent's own MCP server under --strict-mcp-config: the builder stays MCP-free and only
# ux-evidence gets a browser (its own headless, isolated Chrome, never the user's).
AGENTS_PY="$HOME/.claude/skills/ux-video-review/scripts/agents_json.py"
AGENTSFLAG=""; [ -f "$AGENTS_PY" ] && AGENTSFLAG=" --agents \"\$(python3 '$AGENTS_PY')\""
CLAUDE_CMD="claude --model '$MODEL'$EFFORTFLAG $MODEFLAG --settings $SETTINGS $MCPFLAG$AGENTSFLAG$ADDDIRSTR -- '/cmux-builder'"


BUILDER_WS="" BUILDER_SURFACE="" GROUP_REF=""
if [ "$MUX" = orca ]; then
  # The builder is a tab in the ORCHESTRATOR's Orca worktree (Orca only creates terminals in
  # worktrees it has registered; wt-<slug> is not one), and its command cd's into the builder
  # worktree. `terminal create` has no --env, and its --command is TYPED into the shell, so
  # anything inlined lands in scrollback. The BF_* plus the gateway/gh variables therefore go
  # in a 0600 file the command sources and deletes before claude starts -- that keeps the
  # gateway key out of the terminal, which the cmux tab mode could only do by dropping it.
  [ "$PLACE" = tab ] || echo "NOTE: --place $PLACE is ignored under Orca; the builder is a tab" >&2
  ENVF=$(mktemp "${TMPDIR:-/tmp}/bf-env-$SLUG.XXXXXX"); chmod 600 "$ENVF"
  {
    echo "unset CLAUDE_CODE_PLUGIN_DIRS"
    for kv in "BF_SLUG=$SLUG" "BF_LEDGER=$LEDGER" "BF_ORCH_WS=$ORCH_WS" "BF_ORCH_SURFACE=$ORCH_SURFACE" \
              "BF_WORKTREE=$WT" "BF_SPEC=$SPEC_IN_WT" "BF_BRANCH=$BRANCH" "BF_ISSUE=$ISSUE" \
              "BF_MUX=orca" "BF_BMAD_ROOT=$BMAD_ROOT"; do
      printf 'export %s=%q\n' "${kv%%=*}" "${kv#*=}"
    done
    for e in ${GW_ENVS[@]+"${GW_ENVS[@]}"}; do
      [ "$e" = --env ] && continue
      printf 'export %s=%q\n' "${e%%=*}" "${e#*=}"
    done
    [ "$GH_BOT" = 1 ] && "$GH_BOT_DIR/gh-bot-env"
  } > "$ENVF"
  CMD="cd '$WT' && . '$ENVF' && rm -f '$ENVF' && $CLAUDE_CMD"
  FOCUSFLAG=(); [ "$FOCUS" = true ] && FOCUSFLAG=(--focus)
  echo "==> orca terminal create in ${ORCH_WS##*::} ($CLAUDE_CMD)"
  OUT=$(bf_orca terminal create --worktree "id:$ORCH_WS" --title "🔨 $SLUG" --command "$CMD" ${FOCUSFLAG[@]+"${FOCUSFLAG[@]}"} --json) \
    || { rm -f "$ENVF"; bf_die "orca terminal create failed: $OUT"; }
  read -r BUILDER_SURFACE PANE_KEY < <(printf '%s' "$OUT" | python3 -c '
import json,sys
t=json.load(sys.stdin)["result"]["terminal"]; print(t["handle"], t.get("paneKey",""))') \
    || { rm -f "$ENVF"; bf_die "could not parse orca terminal handle from: $OUT"; }
  BUILDER_WS=$ORCH_WS   # the HOST worktree, as in cmux tab mode
  bf_set "$SLUG" BF_BUILDER_WS "$BUILDER_WS"
  bf_set "$SLUG" BF_BUILDER_SURFACE "$BUILDER_SURFACE"
  bf_set "$SLUG" BF_BUILDER_TAB "$PANE_KEY"
  # Name the orchestrator's own tab too, so it reads apart from the 🔨 builders beside it
  # (Jeff, 2026-10-18). Re-applied on every spawn; harmless when it already matches.
  [ -n "$ORCH_SURFACE" ] && bf_orca terminal rename --terminal "$ORCH_SURFACE" \
    --title "🎛 orchestrator · $(basename "$ROOT")" --json >/dev/null 2>&1 || true
  # The env file is removed by the command itself; if the shell never ran it, do not leave
  # a key on disk past a minute.
  ( sleep 60; rm -f "$ENVF" ) >/dev/null 2>&1 &
elif [ "$MUX" = herdr ]; then
  # The claude argv as an array: herdr agent start passes it through verbatim, no shell
  # quoting layer to get wrong. '/cmux-builder' is NOT in it -- it is submitted with
  # `agent prompt` once herdr has seen Claude reach its input box.
  CLAUDE_ARGS=(--model "$MODEL")
  [ -n "$EFFORT" ] && CLAUDE_ARGS+=(--effort "$EFFORT")
  if [ "$MODE" = yolo ]; then CLAUDE_ARGS+=(--dangerously-skip-permissions); else CLAUDE_ARGS+=(--permission-mode "$MODE"); fi
  CLAUDE_ARGS+=(--settings "$SETTINGS")
  [ -n "$MCPFLAG" ] && CLAUDE_ARGS+=("$MCPFLAG")
  [ -f "$AGENTS_PY" ] && CLAUDE_ARGS+=(--agents "$(python3 "$AGENTS_PY")")
  CLAUDE_ARGS+=(${ADD_DIR_FLAGS[@]+"${ADD_DIR_FLAGS[@]}"})
  ENVS=(--env "BF_SLUG=$SLUG" --env "BF_LEDGER=$LEDGER" --env "BF_ORCH_WS=$ORCH_WS" --env "BF_ORCH_SURFACE=$ORCH_SURFACE"
        --env "BF_WORKTREE=$WT" --env "BF_SPEC=$SPEC_IN_WT" --env "BF_BRANCH=$BRANCH" --env "BF_ISSUE=$ISSUE"
        --env "BF_MUX=herdr" --env "BF_HERDR_SOCKET=$HERDR_SOCK" --env "BF_BMAD_ROOT=$BMAD_ROOT" ${GW_ENVS[@]+"${GW_ENVS[@]}"})
  ENVS+=(${GH_BOT_ENVARGS[@]+"${GH_BOT_ENVARGS[@]}"})
  FOCUSFLAG=--no-focus; [ "$FOCUS" = true ] && FOCUSFLAG=--focus
  case "$PLACE" in
    tab)
      TAB_WS=$ORCH_WS
      if [ -n "${BF_HERDR_BUILDERS_WS:-}" ]; then
        TAB_WS=$(herdr workspace list | python3 -c 'import json,sys
print(next((w["workspace_id"] for w in json.load(sys.stdin)["result"]["workspaces"] if w.get("label") == sys.argv[1]), ""))' "$BF_HERDR_BUILDERS_WS") \
          || bf_die "could not read the herdr workspace list"
      fi
      if [ -n "$TAB_WS" ]; then
        OUT=$(herdr tab create --workspace "$TAB_WS" --cwd "$WT" --label "🔨 $SLUG" "${ENVS[@]}" "$FOCUSFLAG")
      else
        OUT=$(herdr workspace create --cwd "$WT" --label "$BF_HERDR_BUILDERS_WS" "${ENVS[@]}" "$FOCUSFLAG")
        RENAME_TAB=1
      fi ;;
    workspace) OUT=$(herdr workspace create --cwd "$WT" --label "🔨 $SLUG" "${ENVS[@]}" "$FOCUSFLAG") ;;
    *) bf_die "--place must be tab|workspace";;
  esac
  read -r BUILDER_WS BUILDER_TAB BUILDER_SURFACE < <(printf '%s' "$OUT" | python3 -c '
import json,sys
r=json.load(sys.stdin)["result"]; p=r["root_pane"]
print(p["workspace_id"], p["tab_id"], p["pane_id"])') || bf_die "could not parse herdr ids from: $OUT"
  bf_set "$SLUG" BF_BUILDER_WS "$BUILDER_WS"
  bf_set "$SLUG" BF_BUILDER_TAB "$BUILDER_TAB"
  [ -n "${RENAME_TAB:-}" ] && { herdr tab rename "$BUILDER_TAB" "🔨 $SLUG" >/dev/null || true; }
  bf_set "$SLUG" BF_BUILDER_SURFACE "$BUILDER_SURFACE"
  # herdr agent names: [a-z][a-z0-9_-]{0,31}, unique among live agents.
  AGENT=$(printf 'b-%s' "$SLUG" | cut -c1-32 | sed 's/-*$//')
  echo "==> herdr agent start $AGENT in $BUILDER_SURFACE (claude ${CLAUDE_ARGS[*]})"
  sleep 1   # let the new tab's shell reach its prompt
  if ! AOUT=$(herdr agent start "$AGENT" --kind claude --pane "$BUILDER_SURFACE" --timeout 90000 -- "${CLAUDE_ARGS[@]}" 2>&1); then
    case "$AOUT" in
      *agent_not_ready*) ;;   # started, but held at a startup dialog; handled below
      *name*|*exists*|*duplicate*)
        AGENT=$(printf 'b-%s' "$SLUG" | cut -c1-26 | sed 's/-*$//')-$((RANDOM % 9000 + 1000))
        herdr agent start "$AGENT" --kind claude --pane "$BUILDER_SURFACE" --timeout 90000 -- "${CLAUDE_ARGS[@]}" >/dev/null \
          || bf_die "herdr agent start failed twice: $AOUT";;
      *) bf_die "herdr agent start failed: $AOUT";;
    esac
  fi
  bf_set "$SLUG" BF_BUILDER_AGENT "$AGENT"
  # Prove the builder runs where it was sent: read the started claude's own environment (the
  # values exec saw, after every shell init) and compare it with what this pane handed over.
  # A mismatch is a silent model swap, so it stops the spawn instead of warning.
  if [ -n "$GW_SRC" ]; then
    BPID=""
    for i in $(seq 1 20); do
      for p in $(pgrep -f -- "--settings $SETTINGS" 2>/dev/null); do
        [ "$(lsof -a -p "$p" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')" = "$WT" ] && { BPID=$p; break; }
      done
      [ -n "$BPID" ] && break
      sleep 1
    done
    if [ -z "$BPID" ]; then
      echo "WARNING: could not find $AGENT's claude process to verify its gateway route" >&2
    else
      BENV=$(ps eww -o command= -p "$BPID" | tr ' ' '\n')
      got_url=$(printf '%s\n' "$BENV" | sed -n 's/^ANTHROPIC_BASE_URL=//p' | head -1)
      got_model=$(printf '%s\n' "$BENV" | sed -n 's/^ANTHROPIC_MODEL=//p' | head -1)
      if [ "$got_url" != "${ANTHROPIC_BASE_URL:-}" ] || [ "$got_model" != "${ANTHROPIC_MODEL:-}" ]; then
        bf_die "$AGENT (pid $BPID) is NOT on the route it was spawned with: ANTHROPIC_BASE_URL=${got_url:-unset} (expected ${ANTHROPIC_BASE_URL:-unset}), ANTHROPIC_MODEL=${got_model:-unset} (expected ${ANTHROPIC_MODEL:-unset}). Its shell init rewrote the gateway; stop it (herdr agent stop $AGENT) and find what did."
      fi
      echo "==> $AGENT verified on ${got_url%%/teamclaude*}, model ${got_model:-from --model $MODEL}"
    fi
  fi
  # A startup dialog (folder trust, a settings warning) blocks the first prompt. Wait for
  # herdr to see an input-ready agent; if it never does, say exactly what to do.
  ready=0
  for i in $(seq 1 30); do
    st=$(herdr agent get "$AGENT" 2>/dev/null | python3 -c 'import json,sys; r=json.load(sys.stdin)["result"]; a=r.get("agent") or r; print(a.get("agent_status",""))' 2>/dev/null || true)
    case "$st" in idle|done) ready=1; break;; esac
    sleep 2
  done
  if [ $ready = 1 ] && herdr agent prompt "$AGENT" "/cmux-builder" >/dev/null 2>&1; then
    echo "==> /cmux-builder submitted to $AGENT"
    for i in $(seq 1 10); do
      sleep 3
      st=$(herdr agent get "$AGENT" 2>/dev/null | python3 -c 'import json,sys; r=json.load(sys.stdin)["result"]; a=r.get("agent") or r; print(a.get("agent_status",""))' 2>/dev/null || true)
      [ "$st" = "working" ] && break
      herdr agent send-keys "$AGENT" enter >/dev/null 2>&1 && echo "==> $AGENT still $st after the submit; pressed enter again"
    done
    [ "$st" = "working" ] || echo "WARNING: $AGENT never started working (state: ${st:-?}); approve.sh $SLUG" >&2
  else
    echo "WARNING: $AGENT is not at an input prompt (state: ${st:-?}); /cmux-builder NOT submitted." >&2
    echo "         peek.sh $SLUG, clear the dialog (approve.sh $SLUG), then: herdr agent prompt $AGENT /cmux-builder" >&2
  fi
else
case "$PLACE" in
tab)
  # The builder is a TAB in this orchestrator's own workspace. cmux groups are flat --
  # a group's members are workspaces and a group cannot contain another group (verified:
  # passing a group ref where a workspace is expected returns not_found) -- so a builder
  # given its own workspace can never sit UNDER its orchestrator in the sidebar, only
  # beside it. As a tab it is inside the orchestrator's row, which is the nesting the
  # sidebar itself cannot express.
  #
  # `new-surface` has NO --env flag, unlike new-workspace, so the BF_* the builder skill
  # reads are inlined into the command instead. GW_ENVS deliberately are NOT: inlining
  # them would type the gateway key into the terminal, where it stays in scrollback. A
  # cmux tab builder routes through this machine's global settings (cg on), which is
  # the right answer on a box that hosts no hive seats. They must be quoted: a spec path or branch
  # with a space would otherwise split into stray argv and the builder would boot without
  # its ledger.
  ENVPFX="BF_SLUG='$SLUG' BF_LEDGER='$LEDGER' BF_ORCH_WS='$ORCH_WS' BF_ORCH_SURFACE='$ORCH_SURFACE' BF_WORKTREE='$WT'"
  ENVPFX="$ENVPFX BF_SPEC='$SPEC_IN_WT' BF_BRANCH='$BRANCH' BF_ISSUE='$ISSUE' BF_BMAD_ROOT='$BMAD_ROOT'"
  CMD="$ENVPFX $CLAUDE_CMD"
  [ "$GH_BOT" = 1 ] && CMD="eval \"\$('$GH_BOT_DIR/gh-bot-env')\" && $CMD"
  echo "==> cmux new-surface in $ORCH_WS ($CLAUDE_CMD)"
  OUT=$(cmux new-surface --type terminal --workspace "$ORCH_WS" \
    --working-directory "$WT" --focus "$FOCUS")
  BUILDER_SURFACE=$(echo "$OUT" | sed -n 's/^OK \(surface:[0-9]*\).*/\1/p' | tail -1)
  [ -n "$BUILDER_SURFACE" ] || bf_die "could not parse surface ref from: $OUT"
  BUILDER_WS=$ORCH_WS   # the HOST workspace, not a workspace of the builder's own
  bf_set "$SLUG" BF_BUILDER_WS "$BUILDER_WS"
  bf_set "$SLUG" BF_BUILDER_SURFACE "$BUILDER_SURFACE"
  cmux tab-action --action rename --tab "$BUILDER_SURFACE" --workspace "$ORCH_WS" \
    --title "🔨 $SLUG" >/dev/null 2>&1 || true
  # Keep the orchestrator's own tab first, so builders accumulate to its right rather
  # than pushing the session you are talking to along the tab strip.
  FIRST=$(cmux list-pane-surfaces --workspace "$ORCH_WS" 2>/dev/null \
    | sed -n 's/^[* ]*\(surface:[0-9]*\) .*/\1/p' | head -1)
  [ -n "$FIRST" ] && [ "$FIRST" != "$BUILDER_SURFACE" ] \
    && cmux tab-action --action pin --tab "$FIRST" --workspace "$ORCH_WS" >/dev/null 2>&1 || true
  # A terminal surface takes text, not a --command: type it, then submit.
  sleep 0.5
  cmux send --workspace "$ORCH_WS" --surface "$BUILDER_SURFACE" -- "$CMD" >/dev/null
  sleep 0.7
  cmux send-key --workspace "$ORCH_WS" --surface "$BUILDER_SURFACE" enter >/dev/null
  ;;
workspace)
  echo "==> cmux new-workspace ($CLAUDE_CMD)"
  OUT=$(cmux new-workspace --name "🔨 $SLUG" --description "builder · $BRANCH" \
    --cwd "$WT" --focus "$FOCUS" \
    --env "BF_SLUG=$SLUG" --env "BF_LEDGER=$LEDGER" --env "BF_ORCH_WS=$ORCH_WS" --env "BF_ORCH_SURFACE=$ORCH_SURFACE" \
    --env "BF_WORKTREE=$WT" --env "BF_SPEC=$SPEC_IN_WT" --env "BF_BRANCH=$BRANCH" --env "BF_ISSUE=$ISSUE" --env "BF_BMAD_ROOT=$BMAD_ROOT" \
    ${GW_ENVS[@]+"${GW_ENVS[@]}"} ${GH_BOT_ENVARGS[@]+"${GH_BOT_ENVARGS[@]}"} --command "$CLAUDE_CMD")
  BUILDER_WS=$(echo "$OUT" | sed -n 's/^OK \(workspace:[0-9]*\).*/\1/p' | tail -1)
  [ -n "$BUILDER_WS" ] || bf_die "could not parse workspace ref from: $OUT"
  bf_set "$SLUG" BF_BUILDER_WS "$BUILDER_WS"

  # Sidebar folder: keep every builder of this repo under one collapsible group.
  case "$GROUP" in
    repo) GROUP_REF=$(bf_group_join "$BUILDER_WS" "$ORCH_WS") || echo "WARNING: could not group $BUILDER_WS" >&2;;
    mine) GROUP_REF=$(cmux workspace-group list --json | jq -r --arg w "$ORCH_WS" '.groups[] | select(.member_workspace_refs[]==$w) | .ref' | head -1)
          [ -n "$GROUP_REF" ] && cmux workspace-group add --group "$GROUP_REF" --workspace "$BUILDER_WS" >/dev/null;;
    none) ;;
    *) bf_die "--group must be repo|mine|none";;
  esac
  ;;
*) bf_die "--place must be tab|workspace";;
esac
fi
bf_set "$SLUG" BF_GROUP "$GROUP_REF"
[ -n "$GROUP_REF" ] && echo "==> in sidebar group $GROUP_REF"
# If this orchestrator IS an org chat, record the builder in that org's sidecar. The
# sidecar is the org's only durable memory, and a tab-mode builder dies with the chat
# workspace -- without this, a /clear or a relaunch leaves no trace that it existed.
# Best-effort and never fatal: a non-org orchestrator simply has no org to infer.
ORG_FROM_CWD=$(basename "$ORCH_CWD" 2>/dev/null | sed -n 's/^[Bb]aba[Ff]low-\([A-Za-z][A-Za-z]\)$/\1/p' | tr '[:lower:]' '[:upper:]')
BLOG="$HOME/.claude/skills/babysit-chat/scripts/builder-log.sh"
if [ -n "$ORG_FROM_CWD" ] && [ -x "$BLOG" ] && [ -f "$HOME/.claude/skills/babysit-chat/state/$ORG_FROM_CWD.md" ]; then
  "$BLOG" "$ORG_FROM_CWD" "$SLUG" spawned \
    ${BUILDER_SURFACE:+--tab "$BUILDER_SURFACE"} \
    ${ISSUE:+--note "issue #$ISSUE"} >/dev/null 2>&1 \
    && echo "==> logged to $ORG_FROM_CWD sidecar" || true
fi

bf_set "$SLUG" BF_STATUS "started"
bf_logline "$SLUG" spawned "builder at ${BUILDER_SURFACE:-$BUILDER_WS}"

BF_BUILDER_SURFACE=$BUILDER_SURFACE bf_pill "$SLUG" spawned "#8fbcbb" "$ORCH_WS"
bf_wslog "$ORCH_WS" "" orchestrator "spawned builder $SLUG at ${BUILDER_SURFACE:-$BUILDER_WS} ($BRANCH)"

echo "builder=${BUILDER_SURFACE:-$BUILDER_WS} place=$PLACE worktree=$WT branch=$BRANCH spec=$SPEC_IN_WT ledger=$LEDGER"
echo "${BUILDER_SURFACE:-$BUILDER_WS}"
