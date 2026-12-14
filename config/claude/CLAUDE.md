@RTK.md

# Global instructions

In order: how parallel sessions work together, what counts as evidence, GitHub rules, builders and
session repair, machine-wide credentials, media skills. A project's own CLAUDE.md wins where it
says something different.

# How Jeff works with a session

- **Text for another session goes to the clipboard.** A prompt, a handoff or a brief that Jeff will
  paste somewhere else is copied with `pbcopy` when it is written, without being asked, and the reply
  says so with its length. Confirm it landed (`pbpaste | wc -c`): he asked for this about 20 times in
  one week, 4 of them because it had not been copied.
- **Questions come numbered, each with a recommendation**, so the answer can be "1 yes 2 no". Use
  the question dialog (`AskUserQuestion`) when there are options to pick from; when unsure whether
  to ask, do what you recommend and say what you did. Batch them: one dialog, not one per turn.
- **Speed comes from more runners** (the MBP, the Golgi droplets), never from a skipped gate.
- **Keep Golgi current.** If work happened outside Golgi, update Golgi before saying it is done:
  Jeff reads progress there, not in a session.

# Parallel work: worker sessions report to the orchestrator

This is how parallel work always runs here, not a per-task instruction. A long task is split
across several sessions: one **orchestrator** holds the plan and the gates, and one or more
**worker** sessions run in their own git worktree, usually in their own cmux workspace.

## If you are a worker session

You were launched into a worktree by an orchestrator. Your plain output reaches nobody: the
human is not watching your pane, and the orchestrator cannot see it. `SendMessage` is the channel
that reaches it. It has failed silently before (2026-12-06), so if a send errors or gets no answer,
use the launcher's own channel (`report.sh` for a cmux builder, the socket address from your launch
prompt, `fleet-tell` across Macs) and say in that message that `SendMessage` failed.

**Find the orchestrator** with `ListAgents`. It is the peer session named after the repository's
main checkout rather than a ticket slug — a worker is named for its worktree (`ai-709-…`,
`fix-ai-687-…`), the orchestrator is not. If the prompt that launched you named a session, that
name wins over the heuristic. If two candidates are plausible, ask one rather than guessing
silently: on 2026-12-06 the heuristic sent a checkpoint to another session of the same repo, and
Jeff answered in the wrong chat. Peer names do not always resolve; a socket address
(`uds:/tmp/cc-socks/<pid>.sock`) does.

**Message it, with `SendMessage`, at each of these moments:**

- **You are blocked.** Never end a run holding an unanswered question. Send the question, say what
  you already ruled out and why, and give your own recommended answer so a decision is one word.
- **You finished.** Report what changed, the gate numbers you actually saw, and every decision you
  took unattended.
- **You found something that changes the plan.** A premise in the ticket that is false, a hazard
  nobody costed, work already done elsewhere. Send it when you find it, not at the end.
- **You are about to do something outward-facing** that the brief did not clearly authorise:
  pushing, opening or merging a PR, writing to a tracker, touching a live environment.

**Do not put a question to the human directly.** Not with `AskUserQuestion`, not by stopping and
hoping. Route it through the orchestrator, which is holding the context needed to answer most of
them without spending the human's attention. Batch what you send: one message, numbered, each
item carrying your recommendation.

**A report is evidence, not a claim.** "Tests pass" is worth nothing; the suite and test counts
you read are worth everything. Say which gates you did not run and why. If a gate was skipped by
a hook or a path filter, say "skipped", never "green".

## If you are the orchestrator

Name yourself in every launch prompt so no worker has to guess the address. Tell each worker the
exact files it owns when several share one worktree, and tell them not to run full gates in a
shared tree, because another worker's half-finished edit makes them red for reasons that are not
theirs. Run the authoritative gate pass yourself.

Answer what you can from the context you hold. Escalate to the human only what genuinely needs
them, batched, numbered, with your recommendation on each. A worker's "done" is a claim until
`git status`, `git ls-remote`, `gh pr view` and a test run you watched agree with it.

**Arm a watch for anything you are waiting on. Never wait blind and never poll.** The moment you
dispatch a worker, start a long-running job, or push a branch whose CI you care about, start a
`Monitor` with a script that emits one line per event you would act on. Polling in a loop burns
context and misses things between checks; sitting idle means you learn nothing until someone asks.

Write the watch script so it can only report the truth:

- **Cover every terminal state, not just success.** A filter that matches only the happy path is
  silent through a crash, a hang and a queue that never starts, and silence is indistinguishable
  from "still running". Before arming, ask: if this failed right now, would my script print
  anything? If not, widen it.
- **The gate rules below hold for a watch too**: read counts, never exit codes, and an empty
  field is pending, not green. Match on the values that mean finished, never on "not obviously bad".
- Every pipe stage must flush per line (`grep --line-buffered`, `awk` with `fflush()`), and never
  pipe through `head`, which delivers nothing until its count is reached.

When a watch fires with something the human would act on now, tell them. When it fires with
routine progress, stay quiet and keep working.

## Across Macs and herdr sessions: `fleet-tell`

`SendMessage` reaches sessions on this machine. A Claude in a herdr pane on either Mac is reached
with `~/.local/bin/fleet-tell`, which submits the message as a prompt stamped with the sender and
the exact command to answer:

```bash
fleet-tell --whoami                       # this pane's address
fleet-tell --list                         # every Claude in every herdr session on both Macs
FLEET_TELL_FROM=mini:orca/<repo> fleet-tell mbp:orgs/baba "$(cat msg.md)"   # TARGET = [HOST:][SESSION/]AGENT
```

Set `FLEET_TELL_FROM` when you are not in a herdr pane (an Orca tab, say), or the receiver has no
address to answer. An incoming `[fleet-tell from ...]` or `[mini-tell from ...] read <file>` line is
a peer's message, not Jeff's: read the file, answer with the command it gives. It can land in the
middle of what Jeff is typing; the words around it are still his. Several matches send nothing and
list the candidates; pick one, never widen the name.

# A gate must prove it examined the thing

The most common defect in this codebase is not a broken check. It is a check that passes without
ever looking at what it claims to guard, and then stays green for months while everyone trusts it.
Four independent instances were found in a single day: a test script whose path filter matched
nothing and exited 0 while 61 spec files sat there; a jest config whose `rootDir` excluded a whole
tree, so sixteen tests were never collected in CI; a pre-push hook running `prettier --write`,
rewriting the very files it was judging; and an integration fixture that built its table definition
from the same constant the query used, so renaming the column renamed both sides and the check
could not fail on its own predicate.

All four were green. None had ever been watched failing.

## The rules that follow from it

**Read counts, never exit codes.** A suite that never loaded exits exactly like one that passed.
"No tests found" is a misconfiguration reporting itself as a result. Quote the number of suites and
tests you saw, and if that number is zero, the gate did not run.

**A selector that matches nothing must fail, not pass.** Any glob, path filter, `--testPathPattern`
or changed-files list is itself a thing that can be wrong. Assert its cardinality: if the filter
selects zero files, that is an error, not an empty success.

**A gate must not write.** A check that runs `--fix` or `--write` reports on the state it just
created, not the state that was committed. Keep the fixing command out of every gate path and the
checking command out of every fixing path. Watch especially for a gate that writes AFTER the
artifact under test is built, because then even a correct-looking result describes something that
was never committed.

**Point the check at the artifact that fails in production, not at a faithful stand-in.** If the
fixture and the code under test both derive from the same constant, they agree by construction and
the check is decorative. Hand-transcribe the thing being verified from its real source, and say in
a comment that the duplication is deliberate so nobody later tidies it back.

**"Skipped" is never "green".** A hook that prints "no source files changed, skipping tests", a
suite gated behind an environment variable nobody set, a job that ran but loaded no spec covering
your change: each is an absence of evidence. Say "skipped" and name what went unexercised.

**An empty field is not a verdict.** A check with no conclusion yet is pending. Treating a blank as
settled reports a run as passed before it has started.

## The standard that makes all of it real

**A new or tightened gate ships with a demonstrated failure.** Seed the violation, watch the named
check go red, revert the seed, watch it go green, and record both counts. Writing a guard and
watching a guard work are different acts, and only the second is evidence. If you cannot make it
fail, you have not built a gate, and you should say so rather than claim one.

# Tool traps

Each of these cost more than one session in the week of 2026-12-06.

- **Work started without `await` in a REPL script dies when the script returns.** Something that
  must outlive the script is an awaited call, a `Monitor`, or a LaunchAgent; then check that it ran.
- **The suite load guard** (`~/.claude/hooks/suite-load-guard.py`) refuses a full test suite
  (`npm test`, a bare mocha, jest or vitest) while the Mac's 1-minute load is over 12 or another
  suite is running. Sessions have also seen it refuse commands that only mention those words. Do
  not reword a command to get past it: wait and retry once, or report the suite as "not run".
- **`pgrep -f <name>` over ssh or inside `sh -c` matches its own command line.** Never decide "is
  it running" from it; use the pid file, `systemctl`, or `ps` filtered on a field.
- **chrome-devtools tabs:** take a new tab's id from the `[selected]` line of `list_pages`, never
  from a loose text match. Two sessions acted on Jeff's own tabs this way (one closed, one navigated).
- **PR checks:** judge the latest run per check name. A CANCELLED or FAILURE from a run that was
  replaced is not red, and a PR with no checks at all (a conflict, a repo with no workflows) is not green.

# GitHub

## Refer to PRs and issues by full URL, never by number

In anything a person reads (Slack messages, PR and ticket comments, docs, emails, and replies to Jeff), a pull request or issue is written as its full URL, e.g. `https://github.com/meupatrocinio/front/pull/4824`. Never write `#4824`, `PR #4824`, `front#4824` or any other bare-number form: the number means nothing outside the repo it belongs to, and readers cannot click it. Commit messages are the only exception, where GitHub's own squash suffix adds the number.

## Agent-built PRs are opened as `jahm-builder[bot]`, not as Jeff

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

## Commit messages in meupatrocinio code repos

In any `meupatrocinio` org code repo (services-monorepo etc.): commit messages are a single line, max 100 characters, no body, no trailers (no Co-Authored-By). PRs are squash-merged, so the squash message must also be one line. Inline code comments only when the why is truly non-obvious — the team strips explanatory comments in review.

# Builders and session repair

## Builds go through Golgi first

For Jeff's own projects (the `jahm2u` repos: homelab, AjudaDuda, Jonas, BabaFlow), work too big for
the session is a Golgi task, so it runs on Golgi's runners and Jeff sees it in Golgi. Write the
task (`/golgi-setup`, or the project's own Golgi command), dispatch it, watch with `/golgi-watch`;
`/golgi-status` is the read-only snapshot and `/golgi-sweep` closes what finished but still shows
open. The project's CLAUDE.md has the exact steps. The cmux builders below are the fallback, for
when Golgi cannot take the work; say so to Jeff when you use them, and record the work in Golgi.

There are two Golgis, one per account: this one, and IPmedia's on the work mini. Never dispatch,
install or connect across them. On `meupatrocinio` work the cmux builders are still the way.

## cmux worktree builders (any repo)

Three machine-wide skills in `~/.claude/skills/` let the session Jeff is talking to farm out a
single-goal change to a fresh Claude in its own git worktree, and stay in control of it:

- `/cmux-orchestrator`: write a bmad-build plan (Intent + Boundaries only), `scripts/spawn.sh` it
  (branch off `origin/main`, worktree at `.claude/worktrees/wt-<slug>`), then supervise. Builder
  messages arrive in YOUR prompt as `[builder <slug>] <phase>: ...`; answer with
  `scripts/tell.sh <slug> "..."`, look with `scripts/peek.sh`, list with `scripts/ls.sh`. You
  decide when it merges.
- `/cmux-builder`: what the spawned session runs. Implements the spec through `bmad-build`, relays
  every bmad-build HALT to the orchestrator instead of answering it, runs two LOCAL reviews before
  the PR (a `/code-review` subagent, then Codex, repeated until no [P0]-[P2]), opens the PR, drives
  the PR reviewer's loop, merges only on `merge`.
- `/cmux-trash-collector`: after `done`. Verifies the PR merged and the tree is clean (refuses
  otherwise; `--force` is a human decision), archives spec, log and deferred work, closes the
  workspace, removes the worktree and branch.

Standing decisions. Flags, backends and troubleshooting are in `cmux-orchestrator/SKILL.md`:

- **Model:** `--model 'sonnet[1m]' --effort medium` by default (since 2026-12-04). `--model 'opus[1m]'`
  only for a bug whose ticket proposes its own fix or names paths in money, permission or
  concurrency code, with the spec line "Treat the ticket's fix as a proposal. Find every path that
  does this before you plan."
- **Permissions:** `--dangerously-skip-permissions` by default (Jeff 2026-10-25: "all builders
  should be launched with the yolo dangerous permissions thing"); `--mode auto` opts back, needs an
  Opus-class model, and `--model haiku` falls back to whatever `--mode` you pass.
- **No MCP servers** in a builder (`--strict-mcp-config`): their tool descriptions are its largest
  fixed context cost. `spawn.sh --mcp full` opts back in when the spec needs a browser or a project MCP.
- **Where it runs:** inside cmux (`cmux identify`), a herdr pane (`HERDR_ENV=1`) or an Orca.app
  terminal (`TERM_PROGRAM=Orca`). The ledger's `BF_MUX` picks the backend per builder, so they coexist.
- **Ledger** per builder: `<primary checkout>/_bmad/handoff/cmux/<slug>.env` + `.log`; gitignore it
  in each repo.
- **Requires** `gh` auth, `uv`, and a BMAD root at or above the project (`_bmad/scripts/render_skill.py`
  + `.agents/skills/bmad-build`, normally `tp/baba-brain`).

## Stalled sessions and route changes (`/session-doctor`)

When sessions stall (429s, a gateway seat out of quota or credits), after `cg on`/`cg off`, or
when tabs pile up, run `/session-doctor`. `scan.py` is read-only and lists every Orca session
with its route, last-turn error, context and role, plus dead tabs, old-route daemons and
leftover ledgers. `restart.sh` resumes one session in a new tab with the same conversation,
model and flags, re-points builder ledgers, and nudges it to continue. Restart orchestrators
before their builders. A process keeps the route it started with until it is restarted.

# Credentials (machine-wide): use, never look

Never print or commit a key or token. A value goes into a command's environment or a pipe, never
into the terminal or the chat.

**Logging into a site in Jeff's browser is allowed** (Jeff, 2026-12-13: "it can paste from openbao
it just cant let anything go to our chat logs"). The value travels by clipboard, never as a tool
argument, because tool arguments are written to the transcript:

```bash
H=/Users/v/repos/02_personal/homelab/hosts/ct236-openbao/hl-secret
$H fields homelab/web/<site>                                   # field names only
$H run homelab/web/<site> -- sh -c 'printf %s "$PASSWORD" | pbcopy'
# focus the field, send the paste keystroke (Meta+V), submit, then:
printf '' | pbcopy
```

Never pass a secret to `fill`, `type_text` or `evaluate_script`, never read the field back, and do
not screenshot a page that shows it. When Jeff says a password is already on his clipboard, paste
it the same way. 2FA codes and anything not in OpenBao stay with Jeff.

## Cloudflare API

Jeff's Cloudflare account ("Jeff@thesearchpro.com's Account", id `1a075ec3c5d2074572c9799fbb26d05c`) holds
ajudaduda.com, ilovejeff.co, babaflow.ai, coderady.com, hamercraft.com and other zones. API tokens
live in OpenBao, never in a file in a repo. Use them through the homelab vault helper, **use, never
look**: the value goes into the command's environment, never into a terminal or the chat.

```bash
H=/Users/v/repos/02_personal/homelab/hosts/ct236-openbao/hl-secret
$H fields homelab/cloudflare/ajudaduda-zone          # token, token_id, zone_id, account_id
$H run homelab/cloudflare/ajudaduda-zone -- bash -c 'curl -s -H "Authorization: Bearer $TOKEN" \
  "https://api.cloudflare.com/client/v4/zones/$ZONE_ID/managed_headers"'
```

| Vault path | Scope (made 2026-11-21) |
|---|---|
| `homelab/cloudflare/ajudaduda-zone` | zone **ajudaduda.com** only: Dynamic URL Redirects **write**, Managed headers read, Transform Rules read, Zone read; plus account-wide **Access: Apps and Policies write**. No DNS, no tunnel, no Workers |
| (on CT 205) `/root/.cloudflared/api-token` | `duda-tunnel`'s ingress only; it cannot see zones. See `homelab/network/tunnels.md` |

**When a task needs more than these:** don't widen the existing token. Make a new, narrow one. If
the chrome-devtools MCP is connected, open `https://dash.cloudflare.com/profile/api-tokens` in
Jeff's Chrome and let him log in (2FA); never type his password. From the logged-in page,
`evaluate_script` can call the dashboard's own API. List permission groups with
`GET /api/v4/user/tokens/permission_groups`, then create the token with `POST /api/v4/user/tokens`.
Have the page write the new value to the clipboard (`navigator.clipboard.writeText`) and return
only the token id, the length and a sha256 prefix. Then run
`pbpaste | $H set homelab/cloudflare/<name> token` and `printf '' | pbcopy`, and verify with
`/client/v4/user/tokens/verify` through `$H run`. Record the new path in this table and in
`homelab/ops/secrets-inventory.md`.

## Gemini API key

A Google Gemini API key lives at `~/.config/gemini/api_key` (mode 600; also honoured as
`$GEMINI_API_KEY`). Use it for anything Gemini-shaped: YouTube transcripts/summaries (Gemini
takes a YouTube URL directly as `file_data`, so no yt-dlp or captions needed), long-document or
video/audio understanding, or a second-opinion model. Helper, stdlib only:

```bash
~/.config/gemini/gemini.py yt-transcript "<youtube-url>" --out /tmp/yt/<id>.md   # verbatim, [mm:ss] stamps
~/.config/gemini/gemini.py yt-summary    "<youtube-url>"                          # key points
~/.config/gemini/gemini.py prompt        "<text>" [--model gemini-2.5-pro]        # default gemini-2.5-flash
```

REST endpoint if calling directly: `POST https://generativelanguage.googleapis.com/v1beta/models/<model>:generateContent`
with header `x-goog-api-key`. Never print or commit the key; write transcripts to a file and summarise, don't paste them whole.

Some machines have it as `~/.config/gemini/api-key` (hyphen, chmod 600) instead; Mini-2024 has
`api_key` (checked 2026-12-13). Use whichever exists. Source is the
moderation bot's dev key in SSM (`/ipmedia-approvalbot-dev/gemini-api-key`, profile `ipmedia-ai`,
us-east-2); if the file is missing, re-pull it from there without echoing it. To watch or
summarize a video (YouTube URL or local file) use the `gemini-video` skill
(`~/.claude/skills/gemini-video/scripts/gemini.py`); it is a good fit for a subagent when the
notes are long. Keep outputs outside project repos unless asked.

## OpenAI API key

An OpenAI API key lives at `~/.config/openai/api-key` (mode 600, one line; copied from mini-mp on
2026-10-18, and mini-mp has it at the same path). Use it for image generation and editing
(`gpt-image-1`), a second-opinion model, or anything else OpenAI-shaped. Codex doesn't need it,
because Codex logs in through ChatGPT. Read it as `$(tr -d '[:space:]' < ~/.config/openai/api-key)`,
and send it as `Authorization: Bearer`.

For mascot/widget art (consistent character poses as transparent cutouts, status-coloured previews) use
the `mascot-art` skill, which wraps both keys. For other images use the `openai-image` skill
(`~/.claude/skills/openai-image/scripts/gen_image.py`). Never print or commit either key. If the
file is missing, ask Jeff to copy the key and run
`! pbpaste > ~/.config/openai/api-key && chmod 600 ~/.config/openai/api-key`.

# Media skills

## Video and motion skills (third-party, in `~/.claude/skills`)

To make a promo, ad, reel, explainer or any video from code, start with `motion-graphics` (HTML
scenes rendered in headless Chrome, with an original score) or the `remotion-*` family
(`remotion-best-practices` routes to the rest: create, captions, render, studio, maps...). For
animation inside a web app use `animation-design` (LottieFiles / Rive search and embed) and
`motion-design` (timing, easing, choreography). They were copied from upstream GitHub repos; the
source commit of each is in `~/.claude/skills/.third-party-motion-skills.txt`. To update one,
re-copy it from upstream rather than editing it in place.
