---
name: parallel-work
description: Rules for work split across sessions. Load before you dispatch a worker or builder, wait on a build, CI run or long job, arm a Monitor, verify a worker that says it is done, message a session on another Mac (fleet-tell), or when you were launched into a worktree as a worker and need to find and report to your orchestrator.
---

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
- **The gate rules (global CLAUDE.md, Evidence; the `gates` skill) hold for a watch too**: read counts, never exit codes, and an empty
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

# Builds go through Golgi first

For Jeff's own projects (the `jahm2u` repos: homelab, AjudaDuda, Jonas, BabaFlow), work too big for
the session is a Golgi task, so it runs on Golgi's runners and Jeff sees it in Golgi. Write the
task (`/golgi-setup`, or the project's own Golgi command), dispatch it, watch with `/golgi-watch`;
`/golgi-status` is the read-only snapshot and `/golgi-sweep` closes what finished but still shows
open. The project's CLAUDE.md has the exact steps. The cmux builders below are the fallback, for
when Golgi cannot take the work; say so to Jeff when you use them, and record the work in Golgi.

There are two Golgis, one per account: this one, and IPmedia's on the work mini. Never dispatch,
install or connect across them. On `meupatrocinio` work the cmux builders are still the way.
