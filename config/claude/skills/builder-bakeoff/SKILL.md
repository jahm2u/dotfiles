---
name: builder-bakeoff
description: Compare two models as cmux builders on the same real work. Find open bugs and features in the repo's backlog, give one spec to two builders (default Opus and Sonnet) from the same base, run both through the full builder flow (own review, Codex, PR, PR reviewers), prove which model each ran on, judge the two results blind, and write a scorecard per task into the shared record. Use when the user says "bakeoff", "builder bakeoff", "compare Sonnet and Opus as builders", "run the model comparison here", "repeat the builder test in this repo", or asks which model the builders should use.
---

# Builder bakeoff

You are the orchestrator of a model comparison. Two builders get the identical spec and the same base
commit, each started with a different `--model`. You supervise both with `/cmux-orchestrator`, measure
what each review stage finds, and judge the two results without knowing which is which.

This skill sits on top of `cmux-orchestrator`. Load that skill first and follow it for everything
about spawning, answering and collecting builders. What follows is only what the comparison adds.

The shared record is `50_subjects/tech/builder-model-comparison/builder-model-comparison.md` in Jeff's
PM repo (`python3 scripts/mp_repos.py --main` from PM, or ask for the path). Read its latest "Standing"
section before you start, and append your run to it when you finish. If you cannot write there, write
the same sections to a file in your own repo and say where.

## 0. Preflight, before any builder exists

Each of these stopped or spoiled a run on 3 Dec 2026. Check all four and print what you found.

1. **Route.** `printenv | grep -E '^(ANTHROPIC_|CLAUDE_CODE_SUBAGENT_MODEL|CG_)'`, hiding keys. A
   builder routes the way the pane that spawned it routes. If any variable remaps a model, stop and
   tell the human: the test would compare the wrong things.
2. **Codex.** Make one real call the way `codex-review.sh` will, from a shell like the builders'.
   On Jeff's machines plain Codex has no login and only works through the gateway. If it returns
   401, ask the human how Codex should authenticate before spawning. The answer on 3 Dec was the
   gateway for the review command only, never `cg on`: the exact command prefix goes into the spec.
3. **Merge rules.** Read the repo's CLAUDE.md for how PRs merge. If anything merges by itself when
   checks go green, find the label or setting that holds a PR and write it into the spec literally.
   In docs-ipm that label is `merge:hold`. `bot:hands-off` does not stop the auto-merge there, and a
   candidate PR merged itself to production because of that.
4. **Capacity.** Two builders per task. Four live builders was comfortable on a 12-core Mac. Do not
   pass five running full suites.

## 1. Pick the tasks

Read the backlog (Linear through its MCP, or the repo's tracker) for open bugs and features in this
repo. For each candidate, **prove it is still open in the code on `origin/main`**: grep for the thing
the ticket says is wrong, and `git log origin/main --grep=<ticket>`. A ticket in Backlog is not proof;
one planned task had been fixed weeks earlier.

Choose a mix on purpose, and say which kind each one is:

- a small, tightly specified fix;
- a bug with concurrency, ordering or money in it;
- a feature that crosses backend and client;
- at least one task where the spec leaves a **design decision** to the builder. That is where the
  two models differed most.

One task is one single-goal spec, as `cmux-orchestrator` defines it. No migrations unless the human
agreed. Tell the human which tasks you picked before the first spawn, unless they already said not
to wait.

## 2. One spec, two builders

Write ONE spec per task (Intent and Boundaries only) and hand the identical file to both builders.
Besides the usual boundaries, every bakeoff spec carries these lines in *Always*:

- "Commit the finished implementation locally BEFORE any review starts, and put `first-pass <sha>`
  in your first `review-round` report. Review fixes go in later commits, never amended into that one."
- "Reviews are not optional: the local Claude review, then Codex until no P0 to P2 is left, both
  before the PR. Put the P0/P1/P2/P3 counts of every Codex round in your `review-round` reports. If
  Codex cannot run, report `blocked`; never skip it." Add the Codex command from preflight 2.
- The hold rule from preflight 3, with the proof: "add the label, then confirm with
  `gh pr view <N> --json autoMergeRequest,labels` and put that output in your `pr-open` report."
- "`pr-watch.sh --wait` can hang for ever. Do not rely on it to wake you: once CI has settled, read
  the review bots' findings yourself and work the loop."
- "This is one of two candidate PRs for <ticket> built in parallel." plus the first line the PR body
  must open with, in the repo's language, and "Do not look at the other candidate's branch or PR."
- "Do not add `bot:hands-off` or any label that makes a review bot stand down." A candidate with that
  label gets no real bot review while the other does, and the comparison is no longer like for like.
- In *Ask First*: merging.

Spawn both from the same base, same mode, same MCP setting, one after the other:

```bash
S=~/.claude/skills/cmux-orchestrator/scripts
$S/spawn.sh --slug cmp-<ticket>-opus   --spec "$SPEC" --model 'opus[1m]' --orch-peer <you>
$S/spawn.sh --slug cmp-<ticket>-sonnet --spec "$SPEC" --model sonnet     --orch-peer <you>
```

Arm the watchdog for both, as `cmux-orchestrator` requires.

## 3. Prove the model, three times

The launch flag and the ledger are requests, not evidence. On 1 Nov 2026 two builders launched as
Opus ran as Kimi and the ledger said Opus throughout.

```bash
~/.claude/skills/builder-bakeoff/scripts/model_proof.py <worktree-opus> <worktree-sonnet>
```

It counts assistant turns by the model id the API reported, main session and subagents apart. Run it
in the first minute (kill and respawn a pair if either arm is on the wrong model), and again at the
end for the report. A builder with zero turns is "no evidence", never a pass. If some subagent turns
of an arm ran on another model, report that arm as mixed.

## 4. Supervise without coaching

Answer every checkpoint and question with the builder's own recommendation unless it breaks the
spec. Never give one arm a hint the other did not get. Count what each one asks. If a builder skips
the plan checkpoint, record it and let it go on.

When a builder asks you to override a reviewer or resolve a thread for it, do not. Tell it to leave
the thread open with its reasoning and report the check as it stands.

The moment each `pr-open` arrives, read `gh pr view <N> --json autoMergeRequest,labels` yourself.
Do not take the builder's word. Check again ten minutes later whether it is working or idle: a
builder waiting on a hung watcher logs nothing.

Neither builder merges. When both report `converged`, tell each to hold.

## 5. Measure

Collect per arm, from the ledger log, the Codex review files beside the ledger, the PR and git:

- minutes from `started` to the first-pass commit (wall-clock after that is noise: it includes
  waits on CI, bots and you);
- whether it stopped at the plan checkpoint;
- own review: findings, and how many it patched;
- Codex: findings per round by severity, and what it did with each;
- PR reviewers: findings per bot, fixed or declined;
- CI at the end, read as counts: pass, skipped, fail. A skipped check is skipped, not green;
- size of the final diff, and output tokens from the transcripts (`model_proof.py` prints them).

Run what you can yourself in a scratch worktree at each head: the arm's new tests against the old
code (they must fail) and against its own. Say which suites you did not run and why.

Keep the commits: `git update-ref refs/model-cmp/<slug> <branch>` for each final head and each
first-pass sha. These refs are local and never pushed, and they outlive the collector.

## 6. Judge blind

Export `git diff <base>..<sha>` for each arm's first pass and final into a scratch folder as
`A.*.diff` and `B.*.diff`, with the spec. **Make A the Sonnet arm on one task and the Opus arm on
the next**, so position cannot carry the result. Give a fresh subagent only that folder and:

- the facts you measured, stated neutrally (tests, CI, each review stage's findings and outcomes);
- five criteria scored 1 to 10 for each arm's first pass and final: correctness against the spec,
  judgement in the task's risk area (security, data, concurrency, product behaviour), tests, scope,
  readability;
- any specific claim one builder made about the other design, as a question to settle from the code;
- "say what you could not determine from the diffs rather than guessing";
- a verdict: which to merge, how big the gap is (negligible, small, meaningful, large), and whether
  either final state has a defect that should block merging.

**Also review each build alone.** The comparative question ("which would you merge") forces a winner
and rewards the build that did more than was asked. Before you call a task for one arm, give each
final diff, unlabelled and by itself, to a fresh subagent with only the spec, and ask: does it do
what the spec asked? Three verdicts: accept, accept with follow-up, reject. Tell it not to reward or
penalise doing more than the ask and to list what is outside the ask separately. Report both
readings in the scorecard. On the first eleven tasks the comparative judge preferred Opus nine
times while the solo review accepted every Sonnet build (Jeff, 4 Dec 2026: "if sonnet did the job
correctly we should say it worked").

The judge is a model. Spot-check its main claim against each arm in the diff or the code before you
repeat it, and settle from the code any fact it said it could not see.

## 7. Scorecard and record

Give the human one scorecard per task as soon as that pair is judged, then append it to the record:

| | Model A | Model B |
|---|---|---|
| PR | full URL | full URL |
| Design chosen | | |
| Size at the end | | |
| Minutes to first pass | | |
| Stopped at the plan checkpoint | | |
| Own review | | |
| Codex | | |
| PR reviewers | | |
| CI at the end | | |
| Output tokens | | |
| Blind judge, first pass | | |
| Blind judge, final | | |
| Judge would merge | | |

Under it, in a few plain sentences: what decided the task, what each review stage caught, what it
could not catch, and what you did not verify. Then update the record's "Standing" table with one
row per task: kind, review depth, which arm the judge preferred, and the gap.

Recommend which PR to merge and which to close. Merging and closing are the human's decision unless
they have told you otherwise for this run. After the decision, close the losing PR with one line
pointing at the winner, and collect both builders (`--force` for the unmerged one is the human's go).

## What the first runs found (3 Dec 2026, docs-ipm)

Read this as a prior to test, not a result to confirm.

- With no Codex and no PR review, Opus produced the better build on three of three replayed tasks.
- With the full loop, Sonnet was preferred by a small margin on a feature and on a bug whose design
  was settled at the checkpoint, at about a third of Opus's output tokens.
- On a bug where the spec left a design decision open, Opus chose the design that avoided a
  starvation problem and Sonnet did not. No review stage flagged it: Codex and the PR bots review
  the design they are given.
- Process: Sonnet skipped the plan checkpoint on two of three early tasks and its own review rarely
  patched anything. Opus found more in its own review and spent two to three times the tokens.
