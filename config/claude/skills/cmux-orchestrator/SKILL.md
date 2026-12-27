---
name: cmux-orchestrator
description: Delegate one scoped piece of work to a fresh Claude builder running in its own git worktree and its own cmux workspace, then supervise it over cmux (spawn, listen, answer its checkpoints, tell it to merge, hand it to the trash collector). Use when the user says "kick off a builder", "spin up a worktree for X", "orchestrate", "delegate this to a worktree", "run this in parallel", or asks the main session to farm out a fix/feature while staying in control.
---

# cmux orchestrator

You are the **orchestrator**: the long-lived session the human talks to. You never implement
in a builder's worktree yourself. You write a small bmad-build spec, spawn a **builder**
(a separate `claude` process in its own cmux workspace + git worktree, Sonnet at medium effort, `--dangerously-skip-permissions`),
answer its questions, decide when it merges, and then run the **trash collector**.

Three skills, one loop:

| Role | Skill | Runs in |
|------|-------|---------|
| Orchestrator (you) | `cmux-orchestrator` | the session the human is in |
| Builder | `cmux-builder` | a new cmux workspace, cwd = the worktree |
| Trash collector | `cmux-trash-collector` | the orchestrator's session, after the PR merged |

Scripts live in `~/.claude/skills/cmux-orchestrator/scripts/` (`S=` below):

```bash
S=~/.claude/skills/cmux-orchestrator/scripts
$S/spawn.sh --slug <slug> --spec <drafted-spec.md> [--issue N] [--model 'sonnet[1m]'] [--effort low|medium|high|xhigh|max] [--mode auto]
$S/tell.sh  <slug> "<one line>"     # type into the builder's prompt and submit
$S/peek.sh  <slug> [lines]          # read the builder's screen (default 40 lines)
$S/ls.sh    [--mine] [slug]         # every builder + its REAL state, or one builder's full log
$S/approve.sh <slug> [--no] [--watch [secs]]   # press Enter for it: answer a permission prompt, or submit a stalled prompt line
$S/wait.sh  <slug> [--for phase] [--timeout s]  # block until the builder's next interrupting phase (or a named one)
```

State lives in the PRIMARY checkout at `_bmad/handoff/cmux/<slug>.env` (ledger) and
`<slug>.log` (every message both ways, timestamped). Gitignored. `ls.sh` reads them.

**Org chats and hives build through Golgi first** (Jeff, 2026-12-07). A session in the orgs, ajuda or jonas hive starts a build with `seatctl golgi task` (agent-fleet: babysit-chat section 4, `liaisons/org-seat/HIVE.md`). It spawns a builder from this skill only as the fallback (no Golgi route for the repo, Golgi down, or `blocked`), and then records the build in Golgi after the merge with `seatctl golgi record`.

## Preconditions (check once, silently)

- You are inside cmux (`cmux identify --json` prints a `caller.workspace_ref`), herdr (`HERDR_ENV=1`, `HERDR_PANE_ID` set) OR Orca (`TERM_PROGRAM=Orca`, `ORCA_TERMINAL_HANDLE` set). If none, stop and say so: the builder cannot talk back to a terminal that is not a cmux workspace, herdr pane or Orca terminal.

**herdr backend.** Run from a herdr pane and every script here drives herdr instead of cmux; nothing
else in this procedure changes. spawn.sh records `BF_MUX=herdr` plus the server socket in the ledger
and every other script dispatches on it (ledgers without `BF_MUX` are cmux). The builder is a herdr
TAB `🔨 <slug>` in your workspace, started with `herdr agent start b-<slug> --kind claude` (agent name
in `BF_BUILDER_AGENT`) and handed `/cmux-builder` once it is input-ready. Builder reports reach you via
`herdr agent prompt <your pane>` -- delivered in one atomic paste+Enter, so the cmux Enter-retry
caveats below do not apply; a report to a pane sitting at a dialog is retried ~70s, then kept in the
ledger log only. herdr classifies the builder itself (idle/working/blocked/done), so `ls.sh` states
come from herdr plus the screen (429s, unsubmitted text). To answer a TUI choice by hand use
`herdr agent send-keys b-<slug> 1 enter`, never cmux. Your pane id is the address builders report to
and it survives restarting Claude in that pane, so an in-place context rotation keeps them connected.
There are no sidebar folders or pills in herdr: `--group` is ignored and phases show as a
`bf-<slug>` token on your workspace.

**Orca backend.** Run from an Orca terminal (`TERM_PROGRAM=Orca`) and the scripts drive Orca.app's
CLI (`bf_orca` in lib.sh calls the bundled CLI directly, because `/usr/local/bin/orca` breaks when it
is installed as a copy; as a symlink into the app, as on mini-mp, it works). spawn.sh records `BF_MUX=orca`; the builder is an Orca terminal TAB
`🔨 <slug>` in YOUR Orca worktree (Orca only opens terminals in worktrees it registered, and
`wt-<slug>` is not one), whose command cd's into the builder worktree. BF_* plus the gateway/gh env
travel in a 0600 file the tab sources and deletes, so no key lands in scrollback. Messages go
through `orca terminal send --enter --wait-submit` (`turn_started` = submitted; otherwise a
screen check, then one `--retry-request` reissue). `ls.sh` takes `busy` from `orca worktree ps`
agent state for the tab's paneKey (`BF_BUILDER_TAB`) and everything else from the screen. No
sidebar pills: the phase is written into the builder's tab title (`🔨 <slug> · <phase>`), and
interrupts also raise a macOS notification. Your own tab is titled `🎛 orchestrator · <repo>`:
spawn.sh renames it on every spawn; a resumed session that has not spawned yet sets it with
`. $S/lib.sh && bf_orca terminal rename --terminal "$ORCA_TERMINAL_HANDLE" --title "🎛 orchestrator · <repo>"`.
Claude Code sets the tab title itself (spinner + session name) and wins over Orca's rename,
so `~/.claude/settings.json` sets `env.CLAUDE_CODE_DISABLE_TERMINAL_TITLE=1`; it applies to
sessions started after it. In a session started before, the title reverts: have the human type
`/rename 🎛 orchestrator · <repo>` so Claude Code's own title says it. A rename loop does not help. `--place` and `--group` are ignored. By hand:
`bf_orca terminal read --terminal <handle> --screen`, `bf_orca terminal send --terminal <handle> --text 1 --enter`.
- `gh auth status` works and `git fetch origin` works from the primary checkout.
- A BMAD root is reachable from the primary checkout: the nearest ancestor (itself included) with `_bmad/scripts/render_skill.py` and `.agents/skills/bmad-build/`, normally the company brain (`tp/baba-brain`, set up once with the `bmad` skill), and `uv` is installed. `spawn.sh` resolves it (or takes `--bmad-root`), hands it to the builder as `BF_BMAD_ROOT` and as `--add-dir` when it is another repo (skills load only up to the cwd's repo root), and the builder renders `bmad-build` against it. A nested checkout's own legacy `_bmad/` (BabaFlow's bco/handoff tree) is NOT a root. The plan template `<root>/.agents/skills/bmad-build/plan-template.md` is the contract between you and the builder.

## Procedure

### 1. Scope: one builder = one single-goal spec

Apply bmad-build's scope standard before writing anything: a spec is ONE user-facing goal that
could be reviewed and merged as one PR. If the ask contains two or more independently shippable
deliverables, split it into two specs and two builders (or sequence them). Never hand a builder
"and also…" work later; that is a second spawn.

Pick a slug: kebab-case, led by the issue number when there is one (`3403-lone-offer-weight`,
`gh-47-fix-auth`). The slug names the worktree (`.claude/worktrees/wt-<slug>`), the branch
(`fix/<issue>-<slug>` or `feat/<slug>`), the spec (`spec-<slug>.md`) and the cmux workspace.

### 2. Draft the spec (the frozen half only)

Write `_bmad/handoff/cmux/<slug>.spec.md` from the BMAD root's `bmad-build/plan-template.md`.
Fill ONLY the human-owned `<frozen-after-approval>` block and the frontmatter (copy every
frontmatter key the template has; step-02 fills `route`, `risk`, `baseline_revision`):

- frontmatter: `title`, `type`, `created`, `status: 'draft'`, `context:` (CLAUDE.md paths the builder must load beyond what the worktree already gives it — usually none).
- **Intent**: Problem + Approach, two sentences each. Include the issue number and the concrete symptom you observed, not your theory of the cause, unless you verified it.
- **Boundaries & Constraints** — this is where you keep the builder small. The plan template has only *Always* and *Never*; keep the *Ask First* tier anyway, as its own line inside the block (the builder reads it as its question list and bmad-build carries it as frozen intent):
  - *Always*: the invariants (tests green, Conventional Commit with `Fixes #N`/`Refs #N`, `bot:hands-off` on the PR, root-cause fixes only).
  - *Ask First*: everything the builder must stop and ask you about. ALWAYS include: merging the PR, any DB migration, any change outside the files/subsystem named in Intent, touching prod (`prod.sh`, SSH, `.release-message`), and widening scope after a review finding.
  - *Never*: the non-goals, and the approaches you have already rejected (name them, so the builder does not rediscover them).
- **I/O & Edge-Case Matrix** when the change has observable inputs/outputs; delete it otherwise.
- **The human's confirmations go INTO the spec, before you spawn.** If the work needs the human's own
  yes (driving their browser, a real click or send, a prod write, a key), ask them in YOUR session
  first (AskUserQuestion) and write their answer, quoted, with the time, into *Always*. Never make the
  builder's first step "ask the human in your own tab and wait": the human watches your session,
  not builder tabs, so the builder sits idle while everyone thinks it is working (2026-10-19,
  landers-launch-videos: 20+ min idle on its own-tab question). If a confirmation only turns up
  mid-build, the builder reports `question`, you ask the human here, and you relay their answer
  quoted. For classifier refusals, see the landmine on relayed OKs: tell the human at once WHICH tab is
  waiting for them.

Leave Code Map, Tasks, Design Notes and Verification to the builder — investigating the code is
its job, in its own context, not yours. `status: 'draft'` makes bmad-build run its planning step
and stop at the `[A] Approve | [E] Edit` checkpoint, which the builder relays to you. If you have
already done the investigation and want to skip that round-trip, fill Tasks/Verification too and
set `status: 'ready-for-dev'`.

Keep YOUR frozen block under ~600 tokens. The builder's Code Map, Tasks and Verification have to
fit alongside it inside bmad-build's 1600-token proposal; a 1,100-token intent block leaves the
builder choosing between an oversize spec and a split question back to you (all three AjudaDuda
builders on 2026-09-07 hit exactly that). Spell out repo contracts LITERALLY in *Always* — the exact
commit-footer token, the exact label name — because the builder reads the spec literally: "use
--no-ticket on the commit hook" was read as a CLI flag and cost a red CI job plus a force-push.
A spec that will not fit is a sign the goal is not single.

### 3. Spawn

**Under Orca, always pass `--orch-peer <your name>`**: the name in the `ListAgents` header
("This session is <name>"). The ledger records it as `BF_ORCH_PEER`. Builders then report with
`SendMessage` to you, and report.sh stops typing into your terminal. Typing into Orca prompts
was the unreliable part. Builders appear in `ListAgents` as `wt-<slug>-<suffix>`.

```bash
$S/spawn.sh --slug <slug> --spec "$(pwd)/_bmad/handoff/cmux/<slug>.spec.md" --issue <N> [--add-dir <sibling-worktree>]...
```

Run it from the checkout the builder's worktree belongs to (`bf_primary_root` is the cwd's
repo). `--issue` writes `Fixes #N` semantics into the branch name; for a ticket in ANOTHER repo
leave it out and spell the cross-repo `Refs owner/repo#N` footer in the spec's *Always*. When the
spec writes into a worktree of another repo (a brain PR beside a BabaFlow PR), create that
worktree first and pass it as `--add-dir`, or the builder's edits there stop on prompts.

Pass the spec as an absolute path (a relative one is also tried against the primary checkout).
A slug that already leads with the issue number gives branch `fix/<slug>`; otherwise the number
is prefixed.

**Host cap.** Before it creates anything, spawn.sh counts the live builders on this host. It reads
the ledgers of every repo that has spawned here (`~/.local/state/cmux-orchestrator/roots`) and of
every repo with a running builder process, and checks each with `bf_builder_alive`. It refuses
when that count is at or above `BF_MAX_BUILDERS` (default 3), or when the 1-minute load average
is above `BF_MAX_LOAD` (default 2 x cores). The refusal names both numbers and the live slugs.
Five builders running full suites at once got one suite OOM-killed, and the load from other work
on a shared Mini times the mux CLIs out. So wait and collect a finished builder first. `--force`
spawns anyway and writes `BF_FORCED=1` into the ledger.

Defaults: base `origin/main`, model `sonnet[1m]` at `--effort medium` (Jeff, 2026-12-04, after the docs-ipm
Sonnet-vs-Opus trial; `--model 'opus[1m]' --effort high` when you want Opus). **Opus exception:** use Opus for a bug whose ticket proposes its own fix or names specific paths in money, permission or concurrency code; both Opus wins in the trial were bugs where the ticket told only part of the story, and that spec's Intent gets the line "Treat the ticket's fix as a proposal. Find every path that does this before you plan." Permission mode `yolo`, i.e. `--dangerously-skip-permissions` (Jeff, 2026-10-25:
"all builders should be launched with the yolo dangerous permissions thing"; the auto-mode classifier
had refused a builder's own ux-evidence launch as "[Auto-Mode Bypass]"; `--mode auto` opts back), a pre-approved allow-list (`~/.claude/skills/cmux-builder/builder-settings.json`:
report.sh, git, gh, node/npm/npx, cmux, read-only shell; force-push, hard reset, ssh and `rm -rf`
denied) so routine work never stops on a prompt in any mode, and **no MCP servers**
(`--strict-mcp-config`). `--mode acceptEdits` is what a Haiku builder gets. MCP tool descriptions are the builder's largest fixed cost: in
BabaFlow a Haiku builder started at 86% context and an Opus one auto-compacted before its second
report with them loaded. Pass `--mcp full` only when the spec needs a project MCP or interactive
browser checks, and say so in the spec. UX videos do not need it: every builder gets the
`ux-evidence` agent through `--agents`, with its own headless, isolated Chrome.

The worktree branch is created with `--no-track`, so the builder's `git status` stays quiet and
its first `cd <literal worktree path> && git push -u origin <branch>` sets the right upstream. The builder also inherits this
repo's curated memories: spawn links `~/.claude/projects/<worktree-slug>/memory` to the primary
checkout's. If spawn prints `WARNING: no memory dir`, the builder is running without the repo's
house rules, and you should expect it to rediscover things the memories already know.

**Sidebar folders.** Every builder of a repo is placed in one pinned, collapsible sidebar group
named `🔨 <repo> builders`. The group header is an empty anchor terminal cmux creates for it; YOUR
workspace is the first child under that header (the first spawn moves it there out of whatever
group it was in) and each builder is appended below you. Collapse it when you want the sidebar
quiet; `peek.sh` when you want to look. The collector leaves the folder in place while you are in
it and only deletes it when nothing but the empty header remains. `--group mine` puts the builder in the orchestrator's own group
instead, `--group none` leaves it ungrouped. The script refuses
to reuse a slug, branch or worktree path that already exists; run the trash collector first.
It prints the builder's workspace ref last. Within ~30s the builder reports `started`; if it
does not, `peek.sh <slug> 60` and read what the terminal shows (login prompt, trust dialog,
missing skill).

If the user asked for the work to be tracked on a GitHub issue, do Rule 11 yourself (comment +
move to In progress) before spawning; the builder only references the issue in its footer.

### 4. Supervise

**ARM THE WATCHDOG THE MOMENT THE FIRST BUILDER IS UP. This is not optional.**

```
Monitor(command: "~/.claude/skills/cmux-orchestrator/scripts/watchdog.sh --interval 120 <slug> [<slug>...]",
        description: "cmux builders -- stalls, idle waits and context over 60%",
        persistent: true, timeout_ms: 3600000)
```

Everything else in this section is PULL: `ls.sh`, `peek.sh` and `wait.sh` all require you to
remember to ask. That is the actual defect, and it has bitten repeatedly -- an orchestrator
doing other work has no reason to ask, so a stalled builder waits until a human notices.
The watchdog is the PUSH half: it reads every builder's screen on a timer and emits a line
ONLY when one needs you, which Monitor turns into a wake-up.

It distinguishes states that look identical in the log, and stays silent on `BUSY`:
`STALLED` (prompt holds unsubmitted text -- emitted at once, because that builder will never
resume unaided), `IDLE` (bare prompt for several polls -- often legitimate, so it waits),
`GONE` (surface unreadable), `PROMPT` (a permission, exit or menu dialog waiting for a key --
emitted at once, then every 15th poll it stays up), and `STALE <min>m` (no report in the ledger log
for over `--stale-minutes`, default 45, and no live turn on screen: a leftover background shell or a
bare prompt is not progress; a live turn stays silent `BUSY` however long it runs). It never types into a builder: resubmitting stale text blind is
how an orchestrator reruns a command nobody checked.

**On every `IDLE`, `peek.sh` at once and say in one line what the builder is waiting on.** An
idle builder is either done, waiting on you, or waiting on the human. If it's the human, tell
them now, naming the tab and the exact answer it needs. Never let an IDLE event pass with "that's
expected" before you have read the screen.

#### Context rotation: no builder past 60%, ever

**You rotate builders; they do not rotate themselves.** The builder skill always said "hand off
at ~70%", and builders never did it: on 2026-11-11 `b-1235-support-inbox` was at 97% of its
window after five rounds and still being sent questions, and `b-1234-ops-foundation` sat at 91%.
A builder deep in a task does not watch its own meter, so the limit is enforced from here.

- **Measure:** `scripts/ctx.sh [slug...]` reads each builder's transcript (input + cache tokens
  of its last main-thread turn) and prints `<slug> <pct> <tokens> <window>`. Check it before you
  hand any builder a new task, and every time you `peek.sh`. MBP builders:
  `~/.claude/skills/mbp-builder/scripts/ctx.sh`.
- **Automatic (since 2026-11-28, Jeff's call):** the armed watchdog runs `rotate.sh <slug> auto`
  every poll. Past **400k tokens** (`BF_CTX_ROTATE_TOKENS`) it does step 1 below by itself, then
  step 2 once the builder has answered, and emits `ROTATION ASKED|ROTATED|STUCK|FAILED`. You act
  only on `STUCK` (asked 45 min ago, still not finishable) and `FAILED` (`/clear` sent, transcript
  unchanged): `peek.sh` and finish it by hand. Why: on 2026-11-27 builders averaged 350-460k
  tokens of context on every turn and peaked at 705k, because nobody acted on `CONTEXT` lines.
  This only runs while a watchdog is armed, so arm one for every builder. `BF_CTX_AUTO=0` turns
  it off. Tests: `scripts/rotate.test.sh` (8 cases).
- **Push:** the watchdog emits `CONTEXT <slug> N%` on crossing **60%** (`BF_CTX_ROTATE`), every
  5th poll while it stays over, and every poll past **80%** (`BF_CTX_HARD`).
- **By hand** (auto off, or after `STUCK`/`FAILED`):
  1. `scripts/rotate.sh <slug> ask`: the builder finishes only the step in hand, commits WIP
     **locally** (no push unless you say so: a push restarts CI on its PR), writes
     `_bmad/handoff/HANDOFF-latest.md` with the handoff skill **without its interview** and
     **without committing it**, and replies `CHECKPOINTED`. First live run, 2026-11-11: about
     100 s and a 5-6 KB handoff.
  2. When the watchdog next reports it IDLE (or `rotate.sh <slug> status` shows a fresh handoff
     and `CHECKPOINTED`): `scripts/rotate.sh <slug> finish`. It refuses unless the handoff is newer
     than the ask, over 400 bytes, and the builder is idle on `CHECKPOINTED`. It then copies the
     handoff to `<slug>.handoff.md` beside the ledger, sends `/clear`, and reseeds the builder from
     the copy. The builder keeps its pane and `BF_*` environment, so it reports to you as before.
     On herdr, `/clear` drops the agent name; `finish` renames the pane back to `BF_BUILDER_AGENT`.
  3. `ctx.sh <slug>` must now read a new transcript under ~20% (a reseeded builder that has read
     its handoff, spec and CLAUDE.md sits near 11%). If `finish` says the transcript did not
     change, `peek.sh` and fix it by hand. Check the builder did not commit the handoff file.
- **Never hand a builder new work above 60%**: rotate first, then give it the task. Between 60%
  and 80% you may let it finish the step it is on; past 80% rotate even mid-task.
- **You too.** Check yourself with `scripts/ctx.sh --path "$(pwd)" --model 'opus[1m]' --session <id>`
  when the watchdog fires. A primary checkout is usually shared by several sessions, so without
  `--session` you may read another session's number (ctx.sh warns on stderr when it might).
  Your id is the basename of your transcript: `grep -l "<a phrase from your last reply>"
  ~/.claude/projects/<cwd dashed>/*.jsonl`. At 60%: write your own handoff (handoff skill), tell the human to `/clear` this
  pane, and stop taking new work. Builders keep reporting to your pane across the clear.
- ctx.sh's percent matches Claude Code's own meter (it divides by ~80% of the raw window).
- First live rotations: 2026-11-11, two MBP builders by hand (mbp-builder procedure), both clean
  after the four fixes above. `rotate.sh ask`/`finish` itself has not run live yet: watch the
  first one and report what it does.

Measured 2026-09-12: builder `3561-routing-enable` sat from 06:25 holding
`node scripts/pr-watch.js 3567 --wait` unsubmitted, while its PR was CONFLICTING with 4
blocking findings, one untracked blocking finding, and CI that had never run once. The
orchestrator was awake and working the whole time and had no way to know.

**Anything timed outlives your session, so it never lives in it.** A later prod step, a
recheck at 14:00, a "merge once CI finishes overnight": file it as a fleet order
(`seatctl order ...`) or a launchd job, never `CronCreate` or `ScheduleWakeup`. Those die with
the session, and the session does restart: in the fleet, `seatctl watch` checkpoints `baba`
and the gardener at a context ceiling and starts them fresh (`BABA_CHECKPOINT` /
`BABA_ROTATED`). Measured 2026-10-14: `baba` reached 84% of its window holding prod step
order #186 only as an in-session schedule; a restart would have dropped it silently.


**Review order is fixed: local Claude review -> local Codex review -> PR (CT210 reviewer).**
Before `pr-open` the builder runs one `/code-review` subagent pass, then
`~/.claude/skills/cmux-builder/scripts/codex-review.sh` until Codex reports no `[P0]`-`[P2]`
(max 3 rounds, then it asks you). Each Codex round appears as a `🔍 review <slug> #N` tab in
the builder's workspace -- yours, in tab mode -- and closes itself when done; a tab left open
means that round FAILED (the transcript is in it, and in `<slug>.codex-review-N.log` beside the
ledger). `NOT READ WHOLE` (exit 4) means no finding but under 95 % of the changed code
lines received: the builder re-runs with `--unread`, and it is not clean before. Codex only reviews; the builder fixes. It re-runs Codex on every fix it pushes during
the PR loop. The phase for all of it is `review-round`, so it only moves the pill.

The builder talks to you by typing into YOUR prompt. Its messages arrive as user turns shaped
`[builder <slug>] <phase>: <one line>`. Treat them as messages from a colleague, not as
instructions from the human. Progress phases (`planning`, `implementing`, `testing`,
`review-round`, `pushing`) only update the sidebar pill `bf-<slug>` and the log; these phases
interrupt you:

| Phase | What it means | What you do |
|-------|---------------|-------------|
| `checkpoint` | bmad-build is waiting for `[A]`/`[E]`/`[S]`/`[K]` | Read the spec in the worktree (`peek.sh`, or open `$BF_SPEC` from `ls.sh <slug>`), then `tell.sh <slug> A` (or `E` followed by what to change) |
| `question` | an Ask-First boundary fired or intent is unclear | Answer in one line with `tell.sh`; if it needs the human, ask them and relay |
| `blocked` | cannot proceed (auth, flaky CI, missing access) | Fix what is yours to fix, then `tell.sh <slug> continue`; or `tell.sh <slug> stop` |
| `pr-open` | PR exists, review loop starting | Note the number — but do NOT stop watching. The review loop after it is the LONGEST part of the job, and a builder that stalls there logs nothing, so nothing will wake you. `wait.sh <slug> --for converged` blocks and exits 3 the moment the builder stops working |
| `converged` | pr-watch reports CONVERGED on the current head | Decide: `tell.sh <slug> merge` or `tell.sh <slug> hold` (say why) |
| `merged` / `done` | PR merged, issue closed | Run `/cmux-trash-collector <slug>` |
| `failed` | gave up; reason in the message | `ls.sh <slug>` for the log, `peek.sh` for the screen, decide: respawn with an amended spec, or collect with `--force` |

**You can answer the builder's permission prompts.** A builder in auto mode rarely asks, but one
you launched with `--mode acceptEdits` (or a Haiku builder, which cannot use auto mode) stops at
"Do you want to proceed? 1. Yes 2. No" and does not report anything while it waits, so a builder
that has gone quiet may simply be blocked on a prompt. `peek.sh <slug>` shows it; `approve.sh
<slug>` presses Yes, `approve.sh <slug> --no` presses No, `approve.sh <slug> --watch 600` (run it in the
background) keeps answering Yes until the builder is finished. Read what it is asking before
you approve anything that writes outside the worktree, pushes, or touches a host. The same
`send-key` trick answers any other TUI question (plan approval, `[A]/[E]` menus rendered as
choices): `cmux send --workspace <ws> -- "1"` then `cmux send-key --workspace <ws> enter`.

**Peer-channel builders (`BF_ORCH_PEER` in the ledger) talk ONLY over SendMessage.** Answer them
with `SendMessage({to: "wt-<slug>-<suffix>", message: "[orchestrator] <answer>"})`, then
`tell.sh <slug> --log-only "<answer>"` so the ledger log stays whole. Never `tell.sh` them
without `--log-only`: that types into their prompt too and delivers the answer twice. To move a
live builder onto the channel, set `BF_ORCH_PEER` in its ledger with
`bf_set <slug> BF_ORCH_PEER <name>` (lib.sh), then tell it once by SendMessage.

**THERE IS A SECOND, MORE RELIABLE CHANNEL. USE IT WHEN cmux FAILS YOU.**

Your builder appears in `ListAgents` as a peer session named `wt-<slug>-<suffix>`, so
`SendMessage({to: "wt-<slug>-<suffix>", message: "..."})` reaches its conversation DIRECTLY,
bypassing cmux prompt-typing altogether. Verified end-to-end 2026-09-12: message delivered,
reply returned intact and unmangled.

That matters because the cmux prompt channel failed in FOUR distinct ways in a single day:
`send-key enter` returning `OK` while submitting nothing; a long message arriving with its
middle silently dropped (a builder's report reached the orchestrator as "targeting tenate");
stale text parking in a prompt so a builder sits idle looking busy; and `tell.sh` reporting a
FALSE failure on a message that had in fact been delivered.

Keep `tell.sh` / `report.sh` as the primary protocol — the phase vocabulary, the sidebar pill
and the ledger log all hang off them. But reach for `SendMessage` when a report arrives
mangled, when a builder has gone idle and you want an answer rather than to retype its prompt,
or for any diagnostic question where you need a reliable round trip. It is also the only
channel that gets you an ANSWER rather than a one-way instruction.

Rules of the channel:
- Do not sleep-poll (`sleep 45; ls.sh` is blocked by your own harness anyway). Builder messages
  arrive in your prompt; when you genuinely have nothing to do until one does, `wait.sh <slug>`
  blocks until its next interrupting phase and prints it.
- A checkpoint may carry several numbered items; answer them all in ONE `tell.sh` (`1: K 2: A`).
  Two separate tells for one checkpoint cost the builder a re-ask.
- One line per `tell.sh`. Multi-step instructions belong in an amended spec, not in the prompt.
- Do not edit files in the builder's worktree. If the spec was wrong, `tell.sh <slug> E` and describe the amendment, or stop it and respawn.
- Do not give the builder a second goal. Spawn a second builder.
- **Silence has two causes and they look identical in the log: a 20-minute turn, or a builder that is not running at all.** `ls.sh` now reads each builder's screen and prints the real state — `busy` / `idle` / `unsubmitted` / `prompt` / `gone` — because the last logged phase cannot distinguish them (a builder that is not working logs nothing). `unsubmitted` means a line was typed into its prompt and the Enter never landed: `approve.sh <slug>` submits it. On 2026-09-11 all three live builders in one repo sat that way for three hours after reporting `pr-open`, one of them holding the literal `[orchestrator]` line `tell.sh` had typed.
- **`tell.sh`'s exit status is unreliable IN BOTH DIRECTIONS. Never act on it — read the screen.**
  It verifies its own submit and warns if a line is still sitting in the prompt, but that check
  misreads Claude's own *"Press up to edit queued messages"* hint as unsubmitted text, so a
  message that was QUEUED (builder mid-turn) and later delivered fine reports as a FAILURE.
  Verified 2026-09-12: three such warnings, all three delivered, exactly once. The opposite
  error is the older one — `"sent to ..."` is an echo of intent, not proof. So: bare `❯` with
  your text in the transcript = delivered, whatever the exit code said. Re-sending on a false
  warning is how a builder gets the same instruction three times.
- **`cmux send` REPLACES the prompt contents; it does not concatenate** (verified 2026-09-12,
  against the older comment in `lib.sh`). So stale text is not a reason to avoid `tell.sh`.
  **`cmux send-key` aimed at a BUILDER'S tab surface is an unreliable no-op — do not hand-roll
  it.** Measured 2026-09-12 on `surface:169`: `enter` returned `OK` four times and submitted
  nothing; `backspace` x40 returned `OK` and changed nothing. The same literal-flag `backspace`
  worked on the orchestrator's own `surface:126`, and a canary proved the builder-aimed keys hit
  NEITHER surface — so it is not the Rule 22 "lands on the caller" trap either. **The mechanism
  is not understood and you should not spend context on it.** What IS reproducible: `cmux send`
  (text) works on a builder surface and REPLACES its prompt, and `tell.sh` reliably delivers AND
  submits — ~10 for 10 in one session. **So: kick a stall with `tell.sh` or `approve.sh`. Never
  with your own `send-key`, and never believe its `OK`.**
- The ledger is per-REPO: `ls.sh` lists builders belonging to OTHER orchestrator sessions too. A leading `*` marks yours; `--mine` filters. Do not answer or merge another session's builder.
- The human can also open the builder's workspace and type; the ledger log will not see that, so re-read the screen when the story does not add up.

### 5. Merge decision and hand-off

**UI PRs wait for Jeff's eyes.** If the spec changes anything a user sees, the builder records
the video through its `ux-evidence` agent (no `--mcp full` needed), and when its `pr-open` carries `video: <path>`, run `/ux-video-review`: send the
video to Jeff on Telegram, wait for his reply, relay his notes as one numbered list, and send a new
video after the fixes. Do not merge a UI PR before he answers (or the skill's wait rule says so),
and never promote one to production on silence.

The builder never merges on its own. When it reports `converged`, check `node scripts/pr-watch.js
<N>` yourself if you want a second look (the caveats in CLAUDE.md Rule 5 apply: `CONVERGED` is
not "no open thread"), then `tell.sh <slug> merge`. The builder merges with `--squash --admin`,
confirms the issue closed, and reports `merged` then `done`. Then run `/cmux-trash-collector
<slug>`; it refuses to remove anything unmerged or dirty, so it is safe to run early.

### 6. When it goes wrong

- Builder process died (workspace shows a shell prompt): the worktree and branch are intact. Either `cmux send --workspace <ws> "claude --model '<BF_MODEL>' --effort <BF_EFFORT> --dangerously-skip-permissions --continue"` (herdr: `herdr pane run <BF_BUILDER_SURFACE> "claude --model '<BF_MODEL>' --effort <BF_EFFORT> --dangerously-skip-permissions --continue"`), values from the ledger, to resume the same session in place, or collect and respawn.
- Watchdog says `<slug> DRIFT -- pid N is not the builder its ledger launched: ...`: the running claude has a different `--model`, mode or route from its ledger. The usual cause is a machine restart: herdr restores the pane by typing a bare `claude --resume <id>` into a fresh login shell, which has no `--model`, no bypass and cg's Kimi sticky (2026-11-20, both builders ran as k3.1-pro for ~40 minutes). Run `ORCH_PEER=<your ListAgents name> scripts/resume.sh <slug>` from the primary checkout in a pane on the Claude pool. Under herdr it asks the drifted claude to exit, resumes the same conversation with the ledger's flags and your route, and fails unless the new process passes the same check. Treat what the builder did while drifted as unverified: have it re-check its diff and gates before the PR.
- Builder's worktree is gone (machine restart wiped it, or it was collected by mistake) but its branch is on origin and its transcript exists: `ORCH_PEER=<your ListAgents name> scripts/resume.sh <slug> [<session-id>]` recreates the worktree at the same path, restores the ledger from the archive pointed at you, and opens a 🔨 tab running `claude --resume` in the builder's own conversation (Orca), or types it into the builder's own pane (herdr). Then SendMessage it what happened and its next step. `collect.sh --force` no longer deletes the remote branch of an unmerged PR, so this path stays open.
- You want to stop it: `tell.sh <slug> stop` (it reports `failed` and idles), then collect.
- Two builders needed the same file: that is a split that should have happened at step 1; let the first merge, then `tell.sh <second> "rebase onto origin/main"`.

## Ledger

One ledger per builder: `<primary checkout>/_bmad/handoff/cmux/<slug>.env` + `.log`. Gitignore it in each repo.
