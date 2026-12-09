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
   that login: fix it before watching.
2. **Arm a Monitor** on
   `python3 -I $API --as ops watch <code>... --interval 90`
   It prints `HH:MMZ <work line> ci=<green|pending|red|?|-> | <phase line>` only when something
   changes, `TERMINAL <code> <reason>` once per item, and `watch: all <n> terminal, exiting` at the
   end. Every terminal state prints: merged, closed, halted, ci-red, ask, session-gone,
   session-ended, ended:<outcome>, gone. An empty CI conclusion is `pending`, never green.
3. **Act on lines, not on silence.** `TERMINAL … ask`: read the ask (`get /api/work/<code>`) and
   answer or escalate it. `ci-red`: look at the PR's checks. `halted` / `session-*`: read the halt
   and decide. `merged`: report it. An error line repeats only when the error changes;
   `watch: recovered` follows it.
4. **Re-arm on expiry.** When the Monitor ends without `watch: all … terminal` (its timeout, the
   session restarted), arm it again on the codes not yet terminal. Exit 2 means credentials were
   refused: stop and report, don't loop.

## Never

Treat `phase` as the verdict, poll by hand in a loop, or use `--interval` under 5 s without
`--max-polls`.

## Improving this skill

When a watch misses a state, reports one wrongly, or the skill misleads you, fix it in a pull
request: the skill in the dotfiles repo (`config/claude/skills/golgi-watch/SKILL.md`), the
`watch` logic in jahm2u/homelab (`hosts/ct239-golgi/golgi-api.py` `terminal_reason`, with a
test case in `golgi-api.test.py`). Say what the session saw.
