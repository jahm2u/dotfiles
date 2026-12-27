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
HUNK = re.compile(r"@@ [-+,\d ]+ @@")


class Unmeasurable(Exception):
    pass


def unescape(text):
    def one(m):
        return chr(int(m[1][1:], 16)) if len(m[1]) == 5 else ESCAPES.get(m[1], m[1])
    return re.sub(r"\\(u[0-9a-fA-F]{4}|.)", one, text)


def wrapped_outputs(text):
    """The "output" strings of JSON results in the text; one that is cut before its end counts as far as it goes."""
    for m in re.finditer(r'"output"\s*:\s*"', text):
        try:
            yield json.decoder.scanstring(text, m.end(), False)[0]
        except ValueError:
            yield unescape(text[m.end():])


def output_texts(payload):
    out = payload.get("output")
    parts = [out] if isinstance(out, str) else [x.get("text", "") for x in out or [] if isinstance(x, dict)]
    return [t for p in parts for t in (p, *wrapped_outputs(p))]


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


def variants(line):
    s = line.strip()
    return s, s[1:].strip(), re.sub(r"^(?:[^\s:]+:)?\d+[:\t -]+", "", s).strip()


class Output:
    def __init__(self, text):
        self.text = text
        self.lines = [v for v in map(variants, text.split("\n")) if v[0] not in ("", "+", "-") and not v[0].startswith("\\ No newline at end of file")]
        self.at = {}
        for i, line in enumerate(self.lines):
            for v in set(line):
                self.at.setdefault(v, []).append(i)

    def is_of(self, name, at):
        """Whether line `at` belongs to the file: by the diff header above it, else by the name anywhere."""
        header = next((line[0] for line in reversed(self.lines[:at]) if line[0].startswith("diff --git ")), self.text)
        names = "|".join(map(re.escape, {name, json.dumps(name)[1:-1]}))
        return re.search(rf"(?<![\w./-])(?:[ab]/)?(?:{names})(?![\w/-]|\.\w)", header)

    def position(self, at):
        """The hunk header right above line `at`, None when there is none."""
        header = HUNK.match(self.lines[at - 1][0]) if at else None
        return header and header[0]

    def run(self, hunk, i, at, step, end):
        """Indexes of the hunk lines before `end` that follow i one after the other from line `at` of the output.
        A removed line may be absent: a file that is read directly does not show it."""
        found = {i}
        while i + step != end:
            i += step
            if 0 <= at + step < len(self.lines) and hunk[i][1] in self.lines[at + step]:
                at += step
                found.add(i)
            elif hunk[i][0] != "-":
                break
        return found


def received(transcripts, home):
    outputs, rounds = [], 0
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
        if texts:
            rounds += 1
            outputs += [Output(t) for t in texts]
        elif last:
            raise Unmeasurable(f"no session record with an output for {session[1]} under {home}/sessions")
    return outputs, rounds


def path_in(header):
    """The path of a `--- a/x` or `+++ b/x` line: git ends one with a space in it with a tab, and quotes some."""
    path = header[4:].split("\t")[0]
    if path.startswith('"'):
        path = json.loads(path)
    return path[2:]


def changed_hunks(base):
    """{file: [(position, hunk)]}, a hunk being its non-blank lines in order as (sign, text)."""
    diff = subprocess.run(
        ["git", "-c", "core.quotepath=off", "diff", "--no-ext-diff", "--no-renames", "--src-prefix=a/", "--dst-prefix=b/", f"{base}...HEAD"],
        check=True, capture_output=True, text=True, errors="replace").stdout
    files, name, old, body = {}, None, None, False
    for line in diff.split("\n"):
        if line.startswith("diff --git "):
            body = False
        elif not body and line.startswith("--- "):
            old = path_in(line)
        elif not body and line.startswith("+++ "):
            name = old if line == "+++ /dev/null" else path_in(line)
        elif line.startswith("@@"):
            body = True
            files.setdefault(name, []).append((HUNK.match(line)[0], []))
        elif body and line[:1] in ("+", "-", " ") and line[1:].strip():
            files[name][-1][1].append((line[0], line[1:].strip()))
    return {f: hunks for f, hunks in files.items() if any(sign != " " for _, h in hunks for sign, _ in h)}


def line_results(files, outputs):
    """{file: [received?]} for every changed line. A line that is long and stands once in the whole
    diff (an anchor) is proven by its text: an output of `sed -n 1,99p FILE` does not name its file.
    So a new file that copies one Codex read counts as received. A short or repeated one is proven only by its place:
    - between anchors, by the longest single run of lines that starts at one of the two. Two runs are
      never added up, they could be the same lines of the output;
    - in a hunk without an anchor, by the whole hunk in an output that names the file, at the
      position of this hunk or, where no position is shown, once per equal hunk before it."""
    count = {}
    for hunks in files.values():
        for _, text in (x for _, h in hunks for x in h):
            count[text] = count.get(text, 0) + 1

    def received_lines(name, position, hunk, equal_before):
        anchors = [i for i, (_, text) in enumerate(hunk) if len(text) >= MIN_LENGTH and count[text] == 1]
        if not anchors:
            whole_runs = set()
            for out in outputs:
                starts = [at for at in out.at.get(hunk[0][1], ()) if out.is_of(name, at)]
                runs = [(at, out.run(hunk, 0, at, 1, len(hunk))) for at in starts]
                kept = {i for i, (sign, _) in enumerate(hunk) if sign != "-"} | {len(hunk) - 1}
                whole = [(at, run) for at, run in runs if kept <= run]
                unplaced = [run for at, run in whole if not out.position(at)]
                here = [run for at, run in whole if out.position(at) == position] or unplaced[equal_before:]
                whole_runs = whole_runs.union(*here)
            return whole_runs
        found, best = set(), {}
        for before, i, after in zip([-1] + anchors, anchors, anchors[1:] + [len(hunk)]):
            for out in outputs:
                for at in out.at.get(hunk[i][1], ()):
                    found.add(i)
                    for gap, step, end in ((i, 1, after), (before, -1, before)):
                        best[gap] = max(best.get(gap, set()), out.run(hunk, i, at, step, end), key=len)
        return found.union(*best.values())

    results = {}
    for name, hunks in files.items():
        results[name] = []
        for n, (position, hunk) in enumerate(hunks):
            found = received_lines(name, position, hunk, [h for _, h in hunks[:n]].count(hunk))
            results[name] += [i in found for i, (sign, _) in enumerate(hunk) if sign != " "]
    return results


def share(results):
    total = sum(len(r) for r in results.values())
    got = sum(sum(r) for r in results.values())
    return got, total, (100 * got // total if total else None)


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--base", required=True)
    ap.add_argument("--unread", action="store_true")
    ap.add_argument("transcripts", nargs="*")
    args = ap.parse_args()
    try:
        files = {f: h for f, h in changed_hunks(args.base).items() if not GENERATED.search(f)}
        if not files:
            raise Unmeasurable(f"no changed line between {args.base} and HEAD outside generated files")
        if not args.transcripts:
            raise Unmeasurable("no transcript given")
        outputs, rounds = received(args.transcripts, os.environ.get("CODEX_HOME") or os.path.expanduser("~/.codex"))
    except (Unmeasurable, OSError, subprocess.CalledProcessError) as e:
        print(f"coverage: NOT MEASURED, {e}", file=sys.stderr if args.unread else sys.stdout)
        return 2
    results = line_results(files, outputs)
    tests = {f: r for f, r in results.items() if TEST.search(f)}
    code = {f: r for f, r in results.items() if f not in tests}
    judged = code or tests
    unread = [f for f in sorted(judged) if not all(judged[f])]
    if args.unread:
        print("\n".join(unread))
        return 0
    lines, total, percent = share(judged)
    whole = f"{'code' if code else 'tests only'} {percent} % ({lines} of {total} changed lines, {len(judged)} files)"
    beside = ""
    if code:
        t_got, t_total, t_percent = share(tests)
        beside = f", tests {t_percent} % ({t_got} of {t_total})" if t_total else ", no tests changed"
    print(f"coverage: Codex received {whole}{beside}, over {rounds} round(s)")
    if percent >= MIN_SHARE:
        return 0
    print(f"NOT READ WHOLE: under {MIN_SHARE} %. Files with lines Codex did not receive:")
    print("\n".join(f"  {f}" for f in unread[:40]) + (f"\n  and {len(unread) - 40} more" if len(unread) > 40 else ""))
    return 4


if __name__ == "__main__":
    sys.exit(main())
