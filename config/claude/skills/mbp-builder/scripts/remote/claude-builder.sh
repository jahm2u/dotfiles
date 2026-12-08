#!/bin/bash
# Starts claude in a builders pane on a Claude pool, set for this process only. The MBP's interactive shell
# pins another pool through the cg wrapper; this never edits ~/.config/claude-gateway/base (the live crews read it).
#   pool mp: IPMedia's pool, key ~/.config/claude-gateway/key (MP repos).
#   pool tp: the TP pool, key ~/.config/claude-gateway/tp-key (jahm2u / BabaFlow work; spec-660 says the fleet
#            belongs there). TP_POOL_URL overrides the address.
set -euo pipefail
model="${1:-claude-opus-5-5}"
slug="${2:?usage: claude-builder.sh <model> <slug> [mp|tp] [on|off]}"
pool="${3:-mp}"
ipm="${4:-on}"   # off: the ipm plugin is disabled for this session and IPM_WORKER_SLUG is not set, so its worker
                 # guard (which refuses every force push, having no ipm ledger record of the branch) never loads.
case "$pool" in
  mp) base=https://claude.ipmedia.com.br; keyfile="$HOME/.config/claude-gateway/key" ;;
  tp) base="${TP_POOL_URL:-http://100.127.163.81:3456}"; keyfile="$HOME/.config/claude-gateway/tp-key" ;;
  *) echo "claude-builder.sh: pool must be mp or tp" >&2; exit 2 ;;
esac
key=$(tr -d '[:space:]' < "$keyfile")
unset CG_KIMI_PINNED CG_KIMI_NATURAL_MODEL CG_CLAUDE_PINNED CG_ACTIVE ANTHROPIC_AUTH_TOKEN || true
export ANTHROPIC_BASE_URL="$base"
export ANTHROPIC_API_KEY="$key" CG_KEY="$key"
export ANTHROPIC_CUSTOM_HEADERS="x-api-key: $key"
export ANTHROPIC_MODEL="$model" CLAUDE_CODE_SUBAGENT_MODEL="$model"
export ANTHROPIC_DEFAULT_OPUS_MODEL=claude-opus-5-5 ANTHROPIC_DEFAULT_SONNET_MODEL=claude-sonnet-5-5
export ANTHROPIC_DEFAULT_HAIKU_MODEL=claude-haiku-5-5 ANTHROPIC_DEFAULT_FABLE_MODEL=claude-fable-5-1
export MBP_BUILDER="$slug" MBP_BUILDER_POOL="$pool" MBP_BUILDER_IPM="$ipm"
unset key
# jahm2u repos: commit, push and gh as jahm-builder[bot] (homelab scripts/gh-bot, 2026-12-08), so Jeff can approve
# the PRs. The mint goes over ssh to Mini-2024. Fails closed: without the bot env the builder would push as jahm2u.
# MBB_GH_BOT=0 opts out. The app is not installed on jeffheartmp/meupatrocinio, which keep their own identity.
owner=$(git remote get-url origin 2>/dev/null | sed -nE 's#.*github\.com[:/]([^/]+)/.*#\1#p')
if [ "$owner" = jahm2u ] && [ "${MBB_GH_BOT:-1}" != 0 ]; then
  gb="$HOME/.local/lib/gh-bot"
  [ -x "$gb/gh-bot-env" ] || { echo "claude-builder.sh: $gb missing (homelab scripts/gh-bot/install.sh); MBB_GH_BOT=0 builds as jahm2u" >&2; exit 3; }
  "$gb/gh-bot-token" >/dev/null || { echo "claude-builder.sh: could not mint a jahm-builder[bot] token (is mini-2024 reachable?)" >&2; exit 3; }
  eval "$("$gb/gh-bot-env")"
fi
case "$ipm" in
  on) export IPM_WORKER_SLUG="$slug"
      exec "$(command -v claude)" --effort medium --dangerously-skip-permissions ;;
  off) unset IPM_WORKER_SLUG || true
      exec "$(command -v claude)" --effort medium --dangerously-skip-permissions --settings '{"enabledPlugins":{"ipm@ipmedia-skills":false}}' ;;
  *) echo "claude-builder.sh: ipm must be on or off" >&2; exit 2 ;;
esac
