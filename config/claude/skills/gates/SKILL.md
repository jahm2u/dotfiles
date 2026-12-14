---
name: gates
description: How to write and judge a check so it cannot pass without looking. Load before writing, tightening or trusting a test script, lint, CI job, hook, path filter or watch script, and before reporting a gate as green.
---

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
