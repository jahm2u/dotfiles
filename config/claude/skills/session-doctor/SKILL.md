---
name: session-doctor
description: Check every Claude session on this Mac (Orca tabs first) for stalls and move them into fresh tabs. Finds sessions whose last turn died on an API error (429, out of quota, credits), sessions started on an old API route after `cg on/off`, sessions on a non-Claude model (Kimi), orphaned builders, high context, background daemons still holding an old route, dead tabs, leftover builder ledgers and low disk. Then resumes each one in a new tab with the same conversation, flags and model, re-points builder ledgers and nudges it to carry on. Use when the user says "sessions are stalled", "the gateway ran out of credits", "move all sessions to this account", "restart the sessions", "what's stuck", "session doctor", "clean up old tabs", or after switching claude-gateway on or off.
---

# Session doctor

Three scripts in `~/.claude/skills/session-doctor/scripts/`:

| Script | What it does | Changes anything? |
|---|---|---|
| `scan.py [--prs] [--stale-hours N] [--json]` | Diagnoses every session and tab, prints the actions in order | no |
| `restart.sh <term_handle\|pid> [opts]` | Moves one session to a new tab in the same workspace | yes |
| `close.sh [--force] <term_handle>...` | Closes dead tabs (exited Claude or an idle shell) | yes |

## 1. Scan

```bash
~/.claude/skills/session-doctor/scripts/scan.py --prs      # --prs asks gh whether builder PRs merged
```

The first line is the **route a new shell gets** now (`direct` or the claude-gateway URL). A
session started under another route keeps it until it is restarted, because the route lives
in the process environment (`ANTHROPIC_BASE_URL`, set by `cg` in `~/.zshrc`).

Flags per live session:

| Flag | Meaning | Fix |
|---|---|---|
| `STALLED-API` | last turn was a synthetic API error (429, quota, credits) and it is idle | `restart.sh` if the route is the cause; otherwise just tell it to continue |
| `OFF-ROUTE` | started with a different `ANTHROPIC_BASE_URL` from a new shell's | `restart.sh` |
| `WAITING` | a question or permission prompt is on screen | the user answers it in that tab |
| `ORPHAN-BUILDER` | the orchestrator tab its ledger names is gone | restart the orchestrator, or repoint with cmux `resume.sh` |
| `HIGH-CTX` | over 70% of its window | have it run `/handoff`, then `restart.sh <h> --fresh` |
| `IDLE-LONG` | idle longer than `--stale-hours` (24) | ask the user whether it's finished; if so, exit it and `close.sh` |
| `PR-MERGED` | builder's PR merged | `/cmux-trash-collector <slug>` |

Roles: 🎛 orchestrator (builders' ledgers point at it, or its tab is named `🎛 …`),
🔨 cmux builder (`BF_SLUG`), 👷 ipm worker (`IPM_WORKER_SLUG`). Context size is the newest
turn's token usage from the transcript, since the statusline isn't readable from outside.

It also lists background daemons and spares still on an old route, tabs with no live Claude,
builder ledgers with no live builder, and disk free space.

Show the user the table and the suggested actions, and confirm before restarting or closing
anything they didn't ask for.

## 2. Move sessions

```bash
S=~/.claude/skills/session-doctor/scripts
$S/restart.sh term_…                          # same conversation, flags, model, effort
$S/restart.sh term_… --model 'opus[1m]'       # needed for a Kimi/other-model session
$S/restart.sh term_… --prompt "/handoff …"    # send something once it is up
$S/restart.sh term_… --fresh                  # new conversation (after a /handoff)
```

**Order: orchestrators first, then workers, then builders.** A builder goes through
cmux-orchestrator's `resume.sh`, which needs its orchestrator live. Restarting an orchestrator
rewrites `BF_ORCH_SURFACE` and `BF_ORCH_PEER` in every ledger that named its old tab, and
messages those builders the new name. `scan.py` lists its actions in this order.

What `restart.sh` does and why:

- **Refuses a busy session** unless its last turn was an API error (`--force` overrides) and
  refuses its own session. Stopping a session mid-turn loses the turn and every background
  shell and Monitor it was running.
- **Keeps the conversation:** `claude --resume <sessionId>` read from `~/.claude/sessions/<pid>.json`,
  started in the session's own folder. If that folder is gone (a removed worktree), it starts in
  the tab's workspace and says so.
- **Keeps flags, model and effort.** The gateway pins the model through `ANTHROPIC_MODEL`, and a
  bare resume would drop it, so `opus` becomes `opus[1m]` (several sessions run past 200k),
  `fable` stays `fable`, and `CLAUDE_CODE_EFFORT_LEVEL`, `IPM_WORKER_SLUG` and the Orca plugin
  dir carry over. A non-Claude model (Kimi `k3.1-pro`) stops with an error until you pass `--model`.
- **Leaves the route alone.** The new tab's login shell sources `cg.sh`, so it gets whatever
  `cg status` says now. Check `cg status` before a mass restart, and check the scan's route line after.
- **Nudges.** A resumed session sits at an empty prompt, and its scrollback still shows the old
  429s, so it looks as dead as before. When the last turn was an API error, `restart.sh` sends a
  message: what happened, the new peer name, that background shells are gone, redo the failed step.
- **Closes the old pane** once the new Claude is up (`--keep-old` keeps it).
- **Names orchestrators:** an orchestrator's new tab is titled `🎛 orchestrator · <repo>`, and a
  builder's `🔨 <slug>`. Other tabs keep the name a person gave them.

**Peer names change on every restart** (`rudderfish-2b` → `rudderfish-46`): the suffix is per
process. cmux builders are told automatically. ipm workers and other peers that address each
other by name are not, so after moving an orchestrator and its workers, message the
orchestrator its workers' new names (`orca terminal send --terminal <h> --text "…" --enter`).

## 3. Clean up

- **Dead tabs:** `close.sh <handles from the scan>`. It refuses a tab with a live Claude, and a tab
  whose last line isn't a shell prompt. Herdr/ssh tabs into the MBP that lost their connection
  are dead too; reattach with `herdr --remote mbp --session <s>` if the user wants them.
- **Daemons on an old route:** `claude daemon run` and its `bg-spare`/`bg-pty-host` children keep
  the environment they started with, so a background agent launched later from a restarted
  session could claim a spare that still points at the old gateway. Kill the pids the scan
  lists when no background agent is running under them; Claude starts a new daemon on demand.
- **Builders whose PR merged, or ledgers left behind:** `/cmux-trash-collector <slug>`.
- **Worktrees and disk:** `/disk-cleanup` when the scan reports under 40 GB free.

## Staying ahead of it

`/loop 30m /session-doctor scan only, and tell me only if there are suggested actions` keeps
watch for a working session. The scan is read-only and takes about 3 seconds.

## Limits

Restarts drive Orca only. Sessions in cmux, herdr or a plain terminal show up as `(not orca)` and
must be restarted by hand. Herdr sessions on the MBP are not seen from here at all.

## Order and scope

Run this when sessions stall (429s, a gateway seat out of quota or credits), after `cg on`/`cg off`, or when tabs pile up. Restart orchestrators before their builders. A process keeps the route it started with until it is restarted.
