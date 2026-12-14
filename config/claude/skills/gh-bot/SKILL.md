---
name: gh-bot
description: The jahm-builder[bot] GitHub App that agent sessions use on jahm2u repos. Load when the gh-bot shim fails, when a push or PR lands as the wrong author, when setting up a build session or launcher identity, or when a bot write to main is refused.
---

# Agent-built PRs are opened as `jahm-builder[bot]`, not as Jeff

GitHub does not let a pull request's author approve it, so a PR opened with Jeff's own login
(`jahm2u`) can only be merged around the rule. Agent sessions open their PRs as the GitHub App
**`jahm-builder[bot]`** (app `6082774`, installed on every `jahm2u` repository). Since 2026-12-08 it can
also push, and build sessions commit and push as the bot too. The kit is homelab `scripts/gh-bot`,
installed at `~/.local/lib/gh-bot` on Mini-2024, the MBP and the Golgi droplets.

```bash
git push -u origin <branch>
~/.local/lib/gh-bot/bin/gh pr create --repo jahm2u/<repo> --head <branch> ...   # same for pr edit / comment
```

The shim mints a one-hour token (Mini: OpenBao `homelab/github/builder-app`; MBP: over `ssh mini-2024`)
and **fails closed**: no token, no `gh` call. **Never** `GH_TOKEN=$(gh-builder-app-token …) gh …`: a
failed mint leaves `GH_TOKEN` empty and `gh` silently uses `jahm2u` (it opened
https://github.com/jahm2u/homelab/pull/155 as Jeff). If the shim fails, report the error; do not fall
back to plain `gh`.

- **Build sessions** (Golgi runners, cmux builders on `jahm2u` repos, mbp-builder) get the whole
  identity from `eval "$(~/.local/lib/gh-bot/gh-bot-env)"` in their launcher: git credentials, author
  and committer, and the shim first in `PATH`. A login shell can put `/opt/homebrew/bin` first again
  (2026-12-09), so a script calls the shim by its full path. A cmux builder sees `GH_BOT=1`; `BF_GH_BOT=0` (spawn)
  or `MBB_GH_BOT=0` (mbp) builds as `jahm2u`.
- **Orchestrators and seats** stay `jahm2u`, so they can approve and merge; they use the shim only
  to open a PR.
- `main` on the work repos is PR-only for bots (ruleset "main: PR only for bots", 0 approvals).
  Not for `meupatrocinio`/`jeffheartmp` repos: the app is not installed there.

The kit and its README are in the homelab repo at `scripts/gh-bot/`.
