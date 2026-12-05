#!/usr/bin/env python3
"""Count assistant turns by API-reported model for a builder worktree.

usage: model_proof.py <worktree-path> [...]
Reads every transcript under ~/.claude/projects/<dashed cwd>/ (main sessions and
subagent files). Prints counts; a worktree with zero assistant turns is reported
as NO EVIDENCE, never as a pass.
"""
import collections
import glob
import json
import os
import re
import sys


def dashed(path):
    return re.sub(r"[^A-Za-z0-9]", "-", path)


def scan(worktree):
    base = os.path.expanduser("~/.claude/projects/" + dashed(worktree))
    files = glob.glob(base + "/*.jsonl") + glob.glob(base + "/**/*.jsonl", recursive=True)
    files = sorted(set(files))
    counts = collections.Counter()
    usage = collections.Counter()
    first = last = None
    seen = set()
    for f in files:
        sub = "/subagents/" in f or os.path.basename(f).startswith("agent-")
        for line in open(f, errors="replace"):
            try:
                d = json.loads(line)
            except ValueError:
                continue
            ts = d.get("timestamp")
            if ts:
                first = min(first, ts) if first else ts
                last = max(last, ts) if last else ts
            m = d.get("message") or {}
            if d.get("type") != "assistant" or not m.get("model"):
                continue
            mid = m.get("id") or d.get("uuid")
            if mid in seen:
                continue
            seen.add(mid)
            where = "subagent" if (sub or d.get("isSidechain")) else "main"
            counts[(where, m["model"])] += 1
            u = m.get("usage") or {}
            for k in ("input_tokens", "output_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"):
                usage[(m["model"], k)] += u.get(k) or 0
    return base, files, counts, usage, first, last


for wt in sys.argv[1:]:
    base, files, counts, usage, first, last = scan(wt.rstrip("/"))
    print(f"== {os.path.basename(wt.rstrip('/'))}: {len(files)} transcript file(s) in {base}")
    if not counts:
        print("   NO EVIDENCE: zero assistant turns with a model field")
        continue
    for (where, model), n in sorted(counts.items()):
        print(f"   {where:8s} {model:40s} turns={n}")
    for model in sorted({m for m, _ in usage}):
        print("   tokens", model, {k: usage[(model, k)] for _, k in sorted(usage) if _ == model})
    print(f"   span {first} -> {last}")
