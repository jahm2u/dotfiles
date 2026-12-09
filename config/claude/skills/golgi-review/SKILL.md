---
name: golgi-review
description: Run a roadmap review of Golgi workspaces like the 2026-12-08 one. Snapshot every workspace, fan out one read-only reviewer per workspace, interview Jeff in batched numbered questions with a recommended option each, then hand the agreed changes to golgi-setup. Use when Jeff asks to review the roadmap, the workspaces, efforts or Golgi's setup, or "what should Golgi look like".
---

# golgi-review

```bash
API=${GOLGI_API:-/Users/v/repos/02_personal/homelab/hosts/ct239-golgi/golgi-api.py}
```

## Steps

1. **Snapshot all workspaces** as Ops into one dated folder:
   `python3 -I $API --as ops snapshot <slug> --out "$TMPDIR/golgi-review/<date>"` for each slug
   (`get /api/workspaces`). Keep the summary lines; a channel marked in `messagesMore` was cut at
   200 messages.
2. **Fan out one reviewer per workspace** (Agent tool, general-purpose, in parallel). Each gets
   the reviewer prompt below with the snapshot folder and its slug. They read only: no writes to
   Golgi, git, GitHub, Telegram or any box.
3. **Merge** their reports into one view: the roadmap per workspace (Now, Next, Later,
   Stalled), the setup gaps with counts, and every question.
4. **Interview Jeff** in batches, numbered, at most four per batch, each with 2 to 4 concrete
   options and one marked (Recommended) with a one-line why. Only questions whose answer changes
   the setup.
5. **Hand over** the agreed changes to `golgi-setup` as one plan per workspace.

## Reviewer prompt

> You are a READ-ONLY reviewer of one Golgi workspace (`<slug>`) for Jeff. Do not write
> anything anywhere: no POST/PATCH/DELETE to Golgi, no git commits or pushes, no gh writes, no
> messages, no box changes. Never print secrets.
>
> Data: `<dir>/<slug>.json` = {bootstrap, efforts, cycles, tasks, queue, work-queue, work,
> knowledge, knowledge/stats|topics|attention|questions, docs, doc-statuses, releases,
> unreleased-work, home, incidents, task-proposals, dora, context, recipes, members,
> closed-channels, perChannel{name:{channel,decisions,effort,schedules,pins,effortProposals}},
> perEffort{id:{taskBoard,epics}}}; `<dir>/<slug>.messages-docs.json` = {messages{channel: up to
> 200}, messagesMore, docs{title: full doc}}. Process them with python3, never cat them whole. A
> key holding `{"http": …}` is a read that failed. Golgi's source (pull-only):
> `/Users/v/repos/02_personal/golgi` (`docs/`, `packages/protocol/src`). Work items: judge by
> `outcome`, never `phase`.
>
> Be concrete: names, counts, dates, full PR URLs. Mark each roadmap claim STATED (cite it) or
> INFERRED. Return, in at most ~1,500 words: 1. Snapshot (3-5 lines). 2. Roadmap as the evidence
> shows it: Now / Next / Later / Stalled, each with its source and who drives it. 3. Setup audit:
> channels, efforts, cycles, tasks (open, stale > 7 days, duplicates, done but open), work items,
> queue and releases, knowledge, schedules, decisions, with counts. 4. Proposed setup: efforts
> (name, goal, outcome, owner, decide-by), cycle cadence, milestones, knowledge and docs, release
> workflow, queue clean-up; only what helps. 5. Questions for Jeff: numbered, 2-4 options each,
> one (Recommended) with why.

## Improving this skill

When a review step wastes Jeff's time, a reviewer misses something the snapshot had, or the
snapshot lacks a read, fix it in a pull request: the skill and its prompt in the dotfiles repo
(`config/claude/skills/golgi-review/SKILL.md`), the snapshot's read set in jahm2u/homelab
(`hosts/ct239-golgi/golgi-api.py` `SNAPSHOT_*`, with a test).
