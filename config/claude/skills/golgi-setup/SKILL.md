---
name: golgi-setup
description: Change Golgi's setup (efforts, epics, tasks, workspace settings, docs, knowledge topics) as a plan file of writes, each with its undo, then dry run, apply as Ops, read back, and draft the homelab change-log entry with Undo. Use when asked to set up, reorganise or fix efforts, tasks, cycles, settings, docs or knowledge in Golgi, or when golgi-review hands over agreed changes.
---

# golgi-setup

Writes to Golgi only through `golgi-api.py apply`, never from a browser tab.

```bash
API=${GOLGI_API:-/Users/v/repos/02_personal/homelab/hosts/ct239-golgi/golgi-api.py}
```

## Steps

1. **Read before you write.** Snapshot the workspace (`golgi-status`) and get the current value of
   every field you will change. Look up the write API for each change in Golgi's protocol at the
   served version (`packages/protocol/src` in the pull-only clone; `routes-check` tells you the
   sha) and the feature guide's pitfalls (the first epic add moves every task in the channel; a
   task needs `acceptanceMd` and `size` to be queued; cycles and incidents are owner-only).
2. **Write the plan file** (`$TMPDIR/golgi-setup/<date>-<what>.json`): a list of
   `{label, method, path, body, undo: {method, path, body}, readback: {path, expect: {"dotted.key": value}}}`.
   Every action has an undo that restores the value you read in step 1, and a readback where one
   exists.
3. **Dry run:** `python3 -I $API --as ops apply PLAN.json`. It refuses the whole plan, sending
   nothing, on an action without an undo, an unknown key, or a route the served protocol lacks.
   Show the dry run to the person who asked, and get their go.
4. **Apply:** `python3 -I $API --as ops apply PLAN.json --apply`. Writes in order, reads each one
   back, stops at the first failure, and keeps the undo log (`PLAN.applied.json`, never
   overwritten). The last line names it.
5. **Undo** if needed: `python3 -I $API --as ops undo PLAN.applied.json` (dry run), then `--apply`.
6. **Change-log draft.** In homelab, write the `ops/change-log.md` entry (newest first): Why, What
   (each action), `**Undo:**` with the exact `undo … --apply` command and where the log is kept,
   Docs touched. Attach the undo log to the PR or the work item, never secrets.

## Pitfalls

- **A write whose answer carries a secret does not go through `apply`.** Minting a release token
  (`POST /api/workspaces/<slug>/release-tokens`) returns the secret once. Send it from a short
  script that pipes `secret` straight into `hl-secret set <path> token` and prints only the
  token's id and name; record the undo (`DELETE …/release-tokens/<id>`) in the change-log.
- **Using the client as a module with the Ops login.** `load_creds('ops')` re-runs
  `golgi-api.py` itself under `hl-secret`, so an importing script gets the client's usage error.
  Run the script as `GOLGI_API_REEXEC=1 hl-secret run homelab/golgi/ops-user -- python3 -I
  script.py`. The Hive login imports without this.
- **Dispatching is not a plan action.** `POST /api/tasks/:id/develop` answers `overSlots` when the
  computer is full; that is a question, not a refusal. Homelab tasks need `machineId` of a
  droplet (Hive's default computer, the MBP, has no homelab checkout); the droplets have no
  BabaFlow or agent-fleet checkout.
- **A dispatch is placed only when the item has a session.** Read `overSlots` in the develop answer (the running
  codes on a full computer); `/api/machines` `activeRunCount` is not the free-slot count and read 0 with every
  droplet full. After dispatching, `work <code>` must not say `live=unbound phase=-`; if it does, dispatch the
  same task again when a slot frees (the item code is reused).
- **A droplet build cannot reach the LAN** (mox, the NAS, CT 224, the vault). When a task's acceptance needs a
  real capture, take it from the Mini, mask what must be masked, copy it to the droplet and name its path in the
  task before dispatching; otherwise the build halts in planning with an ask.
- **Closing tasks after a release is not yours to plan.** The LaunchAgent `com.homelab.golgi-live`
  does it every 10 minutes; plan a close only for what it cannot see (a PR that shipped in a
  repo's first, baseline release).

## Never

Write without a dry run the person saw, write as Hive what needs an owner, or put a secret in a
plan, a log or the change-log.

## Improving this skill

When a write needs a route or check the client lacks, or a pitfall bites, fix it in a pull
request: the skill in the dotfiles repo (`config/claude/skills/golgi-setup/SKILL.md`), the client
in jahm2u/homelab (`hosts/ct239-golgi/golgi-api.py`, with a test). Add the pitfall here.
