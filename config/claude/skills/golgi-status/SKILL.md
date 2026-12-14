---
name: golgi-status
description: Read-only snapshot of one Golgi workspace or all of them, with efforts and their due dates, epics, open tasks, work items grouped by outcome, asks waiting on a person, and the queue. Use when someone asks "where do we stand in Golgi", "what's open in <workspace>", "what is waiting on me", or before planning work in Golgi. Never writes.
---

# golgi-status

One read-only look at Golgi, built from `golgi-api.py`, never from the web UI or memory.

```bash
API=${GOLGI_API:-/Users/v/repos/02_personal/homelab/hosts/ct239-golgi/golgi-api.py}
```

## Steps

1. **Pick the login.** `--as ops` (admin, sees every workspace; Mini only, through OpenBao) when it
   works; else `--as hive` (member of babaflow and ajudaduda only). Say which one you used: Hive
   can't see homelab, and a 404 there means "not visible", not "gone".
2. **Snapshot** each workspace asked about (all: `python3 -I $API --as ops get /api/workspaces`
   lists the slugs):
   `python3 -I $API --as ops snapshot <slug> --out "$TMPDIR/golgi-status/<date>"`
   The last line is the summary; a 403 at a key is normal for Hive.
3. **Read the files with code, never by cat** (they are large): python3 over `<slug>.json` for
   efforts (`efforts`, each `decideBy`), epics (`perEffort.<id>.epics`), open tasks (`tasks`,
   status not done), work items (`work`), the queue (`queue`, `work-queue`). Asks need no
   snapshot: `python3 -I $API --as ops asks` lists every open ask and unanswered mention across
   the workspaces, one line each, with who must answer and `needsJeff`.
   Merged but not live: `python3 -I $API --as ops live --state ~/.local/state/golgi-live/state.json`
   (a dry run, writes nothing) lists the tasks that would close and the merged work that is not
   in a production release; `get /api/workspaces/<slug>/unreleased-work` is the raw list.
4. **Work items by outcome, never by phase.** Group by `outcome` (merged, merge-ready, pr-open,
   halted, ci-failing, diagnosed, skipped, no-pr, none). A phase of `ci` with outcome `merged` is
   merged. For the few that matter, `python3 -I $API --as ops work <code>...` gives one line each.
5. **Runners, when the question is about builds or quota:**
   `bash /Users/v/repos/02_personal/homelab/hosts/do-golgi-runners/runner-routes.sh` prints, for each of the six
   runners, the gateway and default model a new session gets and (droplets) the routes today's sessions took;
   `DIFF` or `UNREADABLE` lines go in the report. Golgi's own pages show neither. `golgi-api.py runners` says
   whether each runner is online.
6. **Report**: per workspace, efforts with due dates (overdue first), open tasks by priority,
   work items by outcome with PR URLs (full URLs, never `#123`), asks waiting with who must
   answer, the queue's next items. Counts, names and dates. Nothing invented: a field you could not
   read is `?`.

## Never

Write to Golgi (no `apply`), print a secret, or paste a whole snapshot file into the chat.

## Improving this skill

When this skill falls short (a read it lacks, a field that moved in a new Golgi version, a step
that misled you), fix it in a pull request: the skill lives in the dotfiles repo
(`config/claude/skills/golgi-status/SKILL.md`), the client in jahm2u/homelab
(`hosts/ct239-golgi/golgi-api.py`, with its test and `routes-check`). Say in the PR what went
wrong in the session that found it.
