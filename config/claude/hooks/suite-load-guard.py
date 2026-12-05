#!/usr/bin/env python3
"""PreToolUse hook (Bash): refuse a full test-suite run while this Mac is overloaded.

Why: on 2026-11-28 in-session agents ran full backend suites in parallel on the Mini,
the 1-minute load went to 60-87 on 12 cores and the machine had to be reset (~20:55Z).
"One suite at a time, only under load 12" was prose in the builder kickoffs. Jeff chose
a hook (2026-11-28).

Refuses when the command starts a FULL suite (npm test / npm run test*, test-changed,
a bare mocha/jest/vitest) AND either the 1-minute load is over the limit or another
suite is already running. A run aimed at named test files is never refused.

Fails open: any error here allows the command. Limits: SUITE_GUARD_MAX_LOAD (default 12).
Test seams: SUITE_GUARD_LOAD and SUITE_GUARD_RUNNING stand in for the live readings.
"""

from __future__ import annotations

import json
import os
import re
import shlex
import subprocess
import sys

RUNNERS = ("mocha", "jest", "vitest")
PREFIX = re.compile(r"^(?:(?:[A-Za-z_][A-Za-z0-9_]*=\S*|rtk|time|nice|command|exec|npx|pnpm exec|yarn)\s+)+")
TEST_FILE = re.compile(r"[^\s-][^\s]*(?:\.(?:test|spec)\.[cm]?[jt]sx?|\.[cm]?[jt]sx?|/)")
NPM_TEST = re.compile(r"^(?:npm|pnpm|yarn)\s+(?:run\s+)?(?:test(?:[:\w-]*)|t)(?:\s|$)")


def segments(command: str) -> list[str]:
    return [s.strip() for s in re.split(r"&&|\|\||[;|\n]", command) if s.strip()]


def names_files(args: str) -> bool:
    """True when an argument, once the shell has removed its quotes, is a test file or a directory.
    An agent REPL single-quotes every argument, so 'a.test.js' must count as a.test.js; a string
    the shell could not parse (an unbalanced quote) names nothing."""
    try:
        tokens = shlex.split(args)
    except ValueError:
        return False
    return any(TEST_FILE.fullmatch(tok.split("=", 1)[1] if tok.startswith("-") and "=" in tok else tok) for tok in tokens)


def is_full_suite(segment: str) -> bool:
    seg = PREFIX.sub("", segment.lstrip("( "))
    seg = re.sub(r"^(?:\S*/)?node_modules/\.bin/", "", seg)
    if re.match(r"^(?:bash\s+|sh\s+)?(?:\S*/)?test-changed(?:\.sh)?(?:\s|$)", seg):
        return True
    if NPM_TEST.match(seg):
        after = seg.split(" -- ", 1)[1] if " -- " in seg else ""
        return not names_files(after)
    first = seg.split(" ", 1)
    if first[0] in RUNNERS:
        return not names_files(first[1] if len(first) > 1 else "")
    return False


def load_now() -> float:
    raw = os.environ.get("SUITE_GUARD_LOAD")
    return float(raw) if raw else os.getloadavg()[0]


SUITE_PROC = re.compile(
    r"^(?:\S*/)?(?:(?:node|bash|sh)\s+(?:--?[\w=.-]+\s+)*)?\S*node_modules/(?:\.bin/)?(?:mocha|jest|vitest)(?:/bin/[\w.-]+)?(?:\s|$)"
)
WORKER = re.compile(r"processChild|jest-worker|--type=worker|/workers?/")


def is_suite_process(cmd: str) -> bool:
    """True when the process IS a test runner: the runner path is the program, or the script an
    interpreter was given. A shell whose -c text merely mentions the path is not one (found live
    2026-11-28: one fake mocha counted as two, the second being its own wrapper zsh)."""
    return bool(SUITE_PROC.match(cmd)) and not WORKER.search(cmd)


def suites_running() -> list[str]:
    raw = os.environ.get("SUITE_GUARD_RUNNING")
    if raw is not None:
        return [line for line in raw.split(";") if line]
    out = subprocess.run(["ps", "-axo", "pid=,etime=,command="], capture_output=True, text=True, timeout=5).stdout
    found = []
    for line in out.splitlines():
        parts = line.split(None, 2)
        if len(parts) < 3:
            continue
        cmd = parts[2]
        # one line per suite, not per worker: workers carry the parent's runner path too
        if is_suite_process(cmd):
            found.append(f"pid {parts[0]} up {parts[1]}: {cmd[:90]}")
    return found


def main() -> int:
    payload = json.load(sys.stdin)
    command = (payload.get("tool_input") or {}).get("command") or ""
    hit = next((s for s in segments(command) if is_full_suite(s)), None)
    if not hit:
        return 0
    limit = float(os.environ.get("SUITE_GUARD_MAX_LOAD", "12"))
    load = load_now()
    running = suites_running()
    reasons = []
    if load > limit:
        reasons.append(f"the 1-minute load is {load:.1f}, over the limit of {limit:g}")
    if running:
        reasons.append(f"{len(running)} test suite(s) already running ({'; '.join(running[:3])})")
    if not reasons:
        return 0
    reason = (
        f"suite-load-guard: not starting a full test suite ({hit[:80]!r}) because "
        + " and ".join(reasons)
        + ". This Mac was reset on 2026-11-28 after parallel suites took the load to 60-87. "
        "Wait and try again (one sleep, not a retry loop), or run only the test files your change touches. "
        "Do not work around this by renaming the command."
    )
    json.dump({"hookSpecificOutput": {"hookEventName": "PreToolUse", "permissionDecision": "deny", "permissionDecisionReason": reason}}, sys.stdout)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except Exception as exc:  # fail open: a broken guard must never block work
        sys.stderr.write(f"suite-load-guard: skipped after error: {exc}\n")
        sys.exit(0)
