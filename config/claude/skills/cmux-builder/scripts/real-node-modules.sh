#!/usr/bin/env bash
# real-node-modules.sh -- give a worktree real node_modules folders, cloned from the primary checkout.
#
#   real-node-modules.sh [worktree]      default: $BF_WORKTREE, else the current git toplevel
#
# spawn.sh (and resume.sh) already clone node_modules, admin-app/ and apps/caio-web/api/ into a new
# worktree. This script covers the rest: every other app's node_modules (apps/duda-mobile, duda-pwa,
# duda-ops...), and worktrees made before the fix, which still hold symlinks into the primary.
# Run it before starting Metro/Expo in a worktree: bundlers that only see files inside the project
# cannot use a missing or linked node_modules (2026-10-21, builder 660 sat 30 min on Metro's red
# "Unable to resolve module" because apps/duda-mobile/node_modules pointed into the primary).
#
# Every node_modules the primary has (root and per app, not nested ones) that is a symlink or missing
# in the worktree becomes an APFS clone (`cp -c`): real folders, copy-on-write, so almost no extra
# disk, and an install in the worktree no longer rewrites the primary's tree. ~25 s for 166k files.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
LIB="$HERE/../../cmux-orchestrator/scripts/lib.sh"
[ -f "$LIB" ] || LIB="$HOME/.claude/skills/cmux-orchestrator/scripts/lib.sh"
# shellcheck disable=SC1090
. "$LIB"

WT="${1:-${BF_WORKTREE:-$(git rev-parse --show-toplevel)}}"
WT="$(cd "$WT" && pwd -P)"
ROOT="$(git -C "$WT" worktree list --porcelain | sed -n '1s/^worktree //p')"
[ -n "$ROOT" ] && [ "$ROOT" != "$WT" ] || { echo "$WT is not a linked worktree (primary: ${ROOT:-?})" >&2; exit 2; }

RELS=()
while IFS= read -r src; do
  RELS+=("${src#"$ROOT"/}")
done < <(find "$ROOT" -maxdepth 4 -type d -name node_modules -not -path '*/node_modules/*' \
           -not -path '*/.claude/worktrees/*' -not -path '*/.git/*' 2>/dev/null | sort)

bf_clone_node_modules "$ROOT" "$WT" ${RELS[@]+"${RELS[@]}"}
n=$BF_NM_CLONED
echo "real-node-modules: $n cloned in $WT"
[ "$n" = 0 ] || echo "restart Metro/Expo with --clear so it drops the cached failed lookups"
