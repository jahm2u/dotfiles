#!/usr/bin/env python3
"""codex-coverage.py --base REF [--unread] TRANSCRIPT... : how much of the committed diff Codex received.

Run in the reviewed worktree. TRANSCRIPT is the saved stderr of a `codex review` round; every round
of the branch counts. The transcript only names the session: it prints outputs whole that Codex
received cut (measured 2026-12-27: 99 % by transcript, 93 % by record), so the lines are looked up
in the session record of the review sub-session under $CODEX_HOME/sessions. An earlier round without
a record adds nothing; the last one must have one.

Exit 0 = at least MIN_SHARE % of the changed lines outside tests and generated files were received
     2 = cannot be measured: no changed line, no transcript, no session record, no output in it
     4 = less than that. --unread prints the files with lines not received, one per line.
"""
import argparse
import glob
import json
import os
import re
import subprocess
import sys

MIN_SHARE = 95
TEST = re.compile(r"\.(test|spec)\.|[._-]test[._-]|(^|/)(tests?|__tests__|testing|fixtures|e2e)/|(^|/)test_[^/]*$|_test\.[a-z]+$")
GENERATED = re.compile(r"(^|/)(package-lock\.json|pnpm-lock\.yaml|yarn\.lock|poetry\.lock)$|\.generated\.|\.snap$|\.min\.(js|css)$")
SESSION = re.compile(r"^session id: ([0-9a-f-]{36})", re.M)
ESCAPES = {"n": "\n", "t": "\t", "r": "", "b": "", "f": ""}
MIN_LENGTH = 12


class Unmeasurable(Exception):
    pass


def unescape(text):
    def one(m):
        return chr(int(m[1][1:], 16)) if len(m[1]) == 5 else ESCAPES.get(m[1], m[1])
    return re.sub(r"\\(u[0-9a-fA-F]{4}|.)", one, text)


def output_texts(payload):
    out = payload.get("output")
    parts = [out] if isinstance(out, str) else [x.get("text", "") for x in out or [] if isinstance(x, dict)]
    return [unescape(p) if '"output":"' in p else p for p in parts]


def record_outputs(path, session):
    texts = []
    with open(path, errors="replace") as fh:
        for i, line in enumerate(fh):
            try:
                payload = json.loads(line).get("payload") or {}
            except (ValueError, AttributeError):
                continue
            if i == 0 and session not in (payload.get("id"), payload.get("parent_thread_id")):
                return []
            if re.search(r"call_output$", str(payload.get("type"))):
                texts += output_texts(payload)
    return texts


def received(transcripts, home):
    lines, rounds = set(), 0
    for path in transcripts:
        last = path == transcripts[-1]
        with open(path, errors="replace") as fh:
            session = SESSION.search(re.sub(r"\x1b\[[0-9;]*m", "", fh.read()))
        if not session:
            if last:
                raise Unmeasurable(f"{path} names no session")
            continue
        texts = []
        for record in glob.glob(os.path.join(home, "sessions", "*", "*", "*", "*.jsonl")):
            if os.path.getmtime(record) >= os.path.getctime(path) - 86400:
                texts += record_outputs(record, session[1])
        if not texts:
            if not last:
                continue
            raise Unmeasurable(f"no session record with an output for {session[1]} under {home}/sessions")
        rounds += 1
        for line in "\n".join(texts).split("\n"):
            s = line.strip()
            lines.update((s, s[1:].strip(), re.sub(r"^(?:[^\s:]+:)?\d+[:\t -]+", "", s).strip()))
    return lines, rounds


def changed_lines(base):
    diff = subprocess.run(
        ["git", "-c", "core.quotepath=off", "diff", "--no-ext-diff", "--no-renames", "--src-prefix=a/", "--dst-prefix=b/", f"{base}...HEAD"],
        check=True, capture_output=True, text=True, errors="replace").stdout
    files, name, old, body = {}, None, None, False
    for line in diff.split("\n"):
        if line.startswith("diff --git "):
            body = False
        elif not body and line.startswith("--- "):
            old = line[6:]
        elif not body and line.startswith("+++ "):
            name = old if line == "+++ /dev/null" else line[6:]
        elif line.startswith("@@"):
            body = True
        elif body and line[:1] in "+-" and line[1:].strip():
            files.setdefault(name, []).append(line[1:].strip())
    return {f: [x for x in ls if len(x) >= MIN_LENGTH] or ls for f, ls in files.items()}


def share(files, seen):
    total = sum(len(ls) for ls in files.values())
    got = sum(x in seen for ls in files.values() for x in ls)
    return got, total, (100 * got // total if total else None)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True)
    ap.add_argument("--unread", action="store_true")
    ap.add_argument("transcripts", nargs="*")
    args = ap.parse_args()
    try:
        files = {f: ls for f, ls in changed_lines(args.base).items() if not GENERATED.search(f)}
        if not files:
            raise Unmeasurable(f"no changed line between {args.base} and HEAD outside generated files")
        if not args.transcripts:
            raise Unmeasurable("no transcript given")
        seen, rounds = received(args.transcripts, os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex"))
    except (Unmeasurable, OSError, subprocess.CalledProcessError) as e:
        print(f"coverage: NOT MEASURED, {e}", file=sys.stderr if args.unread else sys.stdout)
        return 2
    tests = {f: ls for f, ls in files.items() if TEST.search(f)}
    code = {f: ls for f, ls in files.items() if f not in tests}
    judged = code or tests
    unread = [f for f in sorted(judged) if any(x not in seen for x in judged[f])]
    if args.unread:
        print("\n".join(unread))
        return 0
    got, total, percent = share(judged, seen)
    whole = f"{'code' if code else 'tests only'} {percent} % ({got} of {total} changed lines, {len(judged)} files)"
    beside = ""
    if code:
        t_got, t_total, t_percent = share(tests, seen)
        beside = f", tests {t_percent} % ({t_got} of {t_total})" if t_total else ", no tests changed"
    print(f"coverage: Codex received {whole}{beside}, over {rounds} round(s)")
    if percent >= MIN_SHARE:
        return 0
    print(f"NOT READ WHOLE: under {MIN_SHARE} %. Files with lines Codex did not receive:")
    print("\n".join(f"  {f}" for f in unread[:40]) + (f"\n  and {len(unread) - 40} more" if len(unread) > 40 else ""))
    return 4


if __name__ == "__main__":
    sys.exit(main())
