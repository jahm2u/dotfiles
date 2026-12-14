---
name: golgi-watch
description: Watch Golgi work items and their PRs until each reaches a terminal state (merged, closed, halted, CI red, an ask opened, the session gone, the item gone), with a Monitor that prints one line per change and re-arms when it expires. Use after dispatching or handing off Golgi work, when waiting on a w-… item or its PR, or when asked to "watch", "keep an eye on" or "tell me when" a work item lands.
---

# golgi-watch

```bash
API=${GOLGI_API:-/Users/v/repos/02_personal/homelab/hosts/ct239-golgi/golgi-api.py}
```

## Steps

1. **Check the codes first:** `python3 -I $API --as ops work <code>...`, one line each, outcome
   first. A code printed `gone or not visible to this login (404)` is a typo or invisible to
   that login: fix it before watching. A line with `live=unbound phase=-` is an item that was
   never sent to a computer (its dispatch was waiting for a free slot and the waiter died): send
   the task again before watching, or the watch stays silent.
2. **Arm a Monitor** on
   `python3 -I $API --as ops watch <code>... --interval 90`
   It prints `HH:MMZ <work line> ci=<green|pending|red|?|-> | <phase line>` only when something
   changes, `TERMINAL <code> <reason>` once per item, and `watch: all <n> terminal, exiting` at the
   end. Every terminal state prints: merged, closed, halted, ci-red, ask, session-gone,
   session-ended, ended:<outcome>, gone. An empty CI conclusion is `pending`, never green.
3. **Act on lines, not on silence.** `TERMINAL … ask`: read it with `python3 -I $API --as ops
   asks` (one line per open ask, who it is for, `needsJeff`); the full text is under `.asks` of
   `get /api/work/<code>` (the item itself is under `.item`). Read the rest of the same line
   first: `outcome=merge-ready … ci=green` with an ask means the builder finished and left
   follow-up questions, so review and merge the PR, then answer or escalate the asks. `ci-red`:
   look at the PR's checks. `halted` / `session-*`: read the halt and decide. `ended:ci-failing`:
   look at the checks before believing it; a session that timed out on jobs still **queued** is
   reported the same way, and queued is pending, not red. `merged`: report it. An error line
   repeats only when the error changes; `watch: recovered` follows it.
4. **After a merge, the item is not done.** In homelab: apply the change to the box, then
   `hosts/ct239-golgi/golgi-release.sh <homelab|hass> <merge sha>`. The task closes by itself
   within 10 minutes (LaunchAgent `com.homelab.golgi-live` on Mini-2024 runs `golgi-api.py live`);
   `python3 -I $API --as ops live --state ~/.local/state/golgi-live/state.json` is the dry run
   that shows what it would close or ask about. A task whose PR shipped in a repo's first
   (baseline) release is not listed by any release and stays open: close it with `golgi-setup`.
5. **Re-arm on expiry.** A Monitor lasts at most 30 minutes. When it ends without `watch: all …
   terminal` (its timeout, the session restarted), arm it again on the codes not yet terminal. Exit 2 means credentials were
   refused: stop and report, don't loop.

## A whole workspace, not named items

When asked to watch a workspace ("keep an eye on babaflow"), arm a Monitor on

```bash
bash /Users/v/repos/02_personal/homelab/hosts/ct239-golgi/golgi-workspace-watch.sh --as hive babaflow
```

(`--as ops` for homelab, jonas and claude-gateway; several slugs allowed). It prints `NEW` or `CHANGED` once per
event (an open ask, an unanswered mention, a halted or CI-failing item, a merged PR whose item is still open) and
`STILL <kind> <workspace> <code> <minutes>m` every 30 minutes while a halt or an ask stays open. Routine progress
is not printed: a clean finish is silent. Tell the person about a `STILL` line; it means nobody acted.

## Sessions stuck with no halt in Golgi

Golgi shows a build that stopped on a gateway refusal (a 429 at a seat's limit) or on a dialog only as "waiting
for your input". When builds run on the droplets, arm a second Monitor beside the item or workspace watch:

```bash
bash /Users/v/repos/02_personal/homelab/hosts/do-golgi-runners/stall-watch.sh
```

`STALL golgi-do-N <code> api-error | …`: read the screen before acting. Any prompt wakes it, but it stalls again
while the session stays pinned to that seat. `STALL … dialog`: read the dialog, never answer it blind. A droplet
that cannot be read is reported as unreadable, never as "nothing stalled". `--once` gives one pass with counts.

## Typing a line into a build

Only for your own builds, or when the owning orchestrator asks. One line, once, through
`hosts/do-golgi-runners/relay-type.sh` (its header has the two commands): it refuses on a dialog, on typed text
in the prompt, on zero or several matching sessions and on a second run, and prints how often the line is on
screen and in the transcript. Report those counts. Never copy an older relay script, never send Esc, never
restart or re-dispatch someone else's build.

## Never

Treat `phase` as the verdict, poll by hand in a loop, or use `--interval` under 5 s without
`--max-polls`.

## Improving this skill

When a watch misses a state, reports one wrongly, or the skill misleads you, fix it in a pull
request: the skill in the dotfiles repo (`config/claude/skills/golgi-watch/SKILL.md`), the
`watch` logic in jahm2u/homelab (`hosts/ct239-golgi/golgi-api.py` `terminal_reason`, with a
test case in `golgi-api.test.py`; `golgi-workspace-watch.sh`, `session-stalls.sh` and `relay-type.sh`, each
with a `.test.sh` that has `--seed` bugs). Say what the session saw.
