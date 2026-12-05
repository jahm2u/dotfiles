#!/usr/bin/env python3
"""scan.py [--json] [--stale-hours N] [--prs]

Read-only health check of every Claude session on this Mac, Orca first.

For each Orca terminal it works out what is in it (a live Claude, an exited Claude, an idle
shell) and, for each live Claude: its session id and peer name, the API route it was started
with versus the route a new shell gets now, whether its last turn died on an API error, its
context use, and, for cmux builders, whether the orchestrator its ledger points at still
exists. Also lists background daemons still holding an old route, ledgers with no live builder,
and disk headroom. Ends with the commands to run, in the order to run them.

Never changes anything.
"""
import glob, json, os, re, shutil, subprocess, sys, time

HOME = os.path.expanduser("~")
ORCA = shutil.which("orca") or "/Applications/Orca.app/Contents/Resources/bin/orca"
SKILL = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
ARGS = sys.argv[1:]
AS_JSON = "--json" in ARGS
WITH_PRS = "--prs" in ARGS
STALE_H = float(ARGS[ARGS.index("--stale-hours") + 1]) if "--stale-hours" in ARGS else 24.0
HIGH_CTX = 70.0

API_ERR = re.compile(r"API Error|Request rejected \(\d+\)|out of quota|credit balance|usage limit|overloaded_error|rate_limit_error")
WAITING = re.compile(r"Enter to select|Do you want to proceed|Esc to cancel|\(y/n\)", re.I)
PROMPT = re.compile(r"^\S+@\S+ .*[%$#]\s*$")
RESUME = re.compile(r"claude --resume ([0-9a-f-]{36})")


def run(cmd, timeout=30, cwd=None):
    try:
        return subprocess.run(cmd, capture_output=True, text=True, timeout=timeout, cwd=cwd).stdout
    except Exception:
        return ""


def orca(*a):
    out = run([ORCA, *a, "--json"])
    try:
        return json.loads(out).get("result", {})
    except Exception:
        return {}


def env_of(cmdline, key):
    m = re.search(r"(?:^|\s)%s=(\S*)" % re.escape(key), cmdline)
    return m.group(1) if m else None


def current_route():
    out = run(["zsh", "-ic", "printf 'ROUTE=%s\\n' \"${ANTHROPIC_BASE_URL:-}\""], timeout=20)
    m = re.search(r"ROUTE=(\S*)", out)
    return (m.group(1) if m else "") or "direct"


def transcript(sid):
    hits = glob.glob(f"{HOME}/.claude/projects/*/{sid}.jsonl")
    return hits[0] if hits else None


def last_turn(path):
    """(kind, model, text, context_tokens) of the last assistant entry; kind 'error' if it was a
    synthetic API error. context_tokens comes from the newest real turn's usage."""
    try:
        with open(path, "rb") as f:
            f.seek(0, 2); size = f.tell(); f.seek(max(0, size - 400_000))
            lines = f.read().decode("utf-8", "replace").splitlines()
    except Exception:
        return None
    first, tokens = None, None
    for line in reversed(lines):
        try:
            d = json.loads(line)
        except Exception:
            continue
        if d.get("type") != "assistant":
            continue
        m = d.get("message", {})
        if first is None:
            c = m.get("content") or []
            text = " ".join(x.get("text", "") for x in c if isinstance(x, dict) and x.get("type") == "text")
            kind = "error" if m.get("model") == "<synthetic>" else "ok"
            first = [kind, m.get("model", ""), text.strip().replace("\n", " ")[:160]]
        u = m.get("usage") or {}
        if m.get("model") != "<synthetic>" and u.get("input_tokens") is not None:
            tokens = sum(u.get(k) or 0 for k in ("input_tokens", "cache_read_input_tokens", "cache_creation_input_tokens"))
            break
    return (*first, tokens) if first else None


def ledger(path):
    d = {}
    try:
        for line in open(path):
            if "=" in line and not line.startswith("#"):
                k, v = line.rstrip("\n").split("=", 1)
                d[k] = v.strip("'")
    except Exception:
        pass
    return d


def main():
    now = time.time()
    route = current_route()
    listing = orca("terminal", "list", "--include-visual-layouts")
    terms = listing.get("terminals", [])
    by_handle = {t["handle"]: t for t in terms}
    # Claude overwrites the pane title; the name a person gave the tab lives in the layout
    tab_title = {}
    def walk(n, title=None):
        if isinstance(n, dict):
            if n.get("type") == "terminal" and n.get("handle"):
                tab_title[n["handle"]] = title
            for k, v in n.items():
                walk(v, n.get("title") if "tabId" in n and "panes" in n else title)
        elif isinstance(n, list):
            for v in n:
                walk(v, title)
    walk(listing.get("visualLayouts"))
    for h, t in by_handle.items():
        if tab_title.get(h):
            t["title"] = tab_title[h]

    # one ps call for every process with its environment
    procs = []
    for line in run(["ps", "-axEww", "-o", "pid=,ppid=,command="]).splitlines():
        p = line.split(None, 2)
        if len(p) == 3:
            procs.append((int(p[0]), int(p[1]), p[2]))

    claudes, daemons = [], []
    for pid, ppid, cmd in procs:
        head = cmd[:240]
        first = os.path.basename(head.split()[0]) if head.split() else ""
        is_bg = any(s in head for s in (" daemon run", "--bg-spare", "--bg-pty-host", "bg-spare ", "bg-pty-host "))
        if first == "claude" and is_bg or ("/claude/versions/" in head.split()[0] and is_bg):
            daemons.append(dict(pid=pid, route=env_of(cmd, "ANTHROPIC_BASE_URL") or "direct", what=head[:90]))
        elif first == "claude" and not is_bg and " -p " not in head[:60] and "--print" not in head[:80]:
            claudes.append((pid, cmd))

    sessions, live_handles = [], {}
    for pid, cmd in claudes:
        sj = f"{HOME}/.claude/sessions/{pid}.json"
        meta = json.load(open(sj)) if os.path.exists(sj) else {}
        h = env_of(cmd, "ORCA_TERMINAL_HANDLE")
        sid = meta.get("sessionId")
        tp = transcript(sid) if sid else None
        s = dict(
            pid=pid, handle=h, sid=sid, name=meta.get("name"), status=meta.get("status"),
            cwd=meta.get("cwd"), route=env_of(cmd, "ANTHROPIC_BASE_URL") or "direct",
            model_env=env_of(cmd, "ANTHROPIC_MODEL"), slug=env_of(cmd, "BF_SLUG"),
            ledger=env_of(cmd, "BF_LEDGER"), worker=env_of(cmd, "IPM_WORKER_SLUG"),
            idle_h=round((now * 1000 - (meta.get("statusUpdatedAt") or meta.get("updatedAt") or now * 1000)) / 3.6e6, 1),
            last=last_turn(tp) if tp else None, title=(by_handle.get(h) or {}).get("title"),
            workspace=(by_handle.get(h) or {}).get("worktreePath"), host="orca" if h else "other",
        )
        if s["last"] and s["last"][3]:
            one_m = "[1m]" in cmd[:400] or "[1m]" in (s["model_env"] or "")
            s["ctx_tokens"] = s["last"][3]
            s["ctx"] = round(100.0 * s["last"][3] / (1_000_000 if one_m or s["last"][3] > 200_000 else 200_000), 1)
        if h:
            live_handles[h] = s
        sessions.append(s)

    # terminal tails: context %, model label, waiting-for-input, API error on screen
    for s in sessions:
        if not s["handle"]:
            continue
        tail = orca("terminal", "read", "--terminal", s["handle"]).get("terminal", {}).get("tail") or []
        lines = [l.rstrip() for l in tail if l.strip()]
        lines += [l.rstrip() for l in ((by_handle.get(s["handle"]) or {}).get("preview") or "").splitlines() if l.strip()]
        s["waiting"] = bool(WAITING.search("\n".join(lines[-12:])))

    # builders: is the orchestrator their ledger points at still alive?
    ledgers_seen, roots = set(), set()
    for s in sessions:
        if s["ledger"] and os.path.exists(s["ledger"]):
            L = ledger(s["ledger"]); ledgers_seen.add(os.path.realpath(s["ledger"]))
            roots.add(os.path.dirname(os.path.realpath(s["ledger"])))
            s["orch_surface"], s["orch_peer"], s["bf_status"], s["pr"] = (
                L.get("BF_ORCH_SURFACE"), L.get("BF_ORCH_PEER"), L.get("BF_STATUS"), L.get("BF_PR"))
            o = live_handles.get(s["orch_surface"] or "")
            s["orch_alive"] = bool(o)
            if o:
                o.setdefault("builders", []).append(s["slug"])
        if s["cwd"]:
            top = run(["git", "-C", s["cwd"], "rev-parse", "--path-format=absolute", "--git-common-dir"], 5).strip()
            if top.endswith("/.git"):
                d = os.path.join(os.path.dirname(top), "_bmad/handoff/cmux")
                if os.path.isdir(d):
                    roots.add(os.path.realpath(d))

    orphan_ledgers = []
    for d in sorted(roots):
        for f in glob.glob(f"{d}/*.env"):
            if os.path.realpath(f) in ledgers_seen:
                continue
            L = ledger(f)
            if not L.get("BF_SLUG"):
                continue
            o = dict(slug=L["BF_SLUG"], ledger=f, status=L.get("BF_STATUS"), pr=L.get("BF_PR"),
                     worktree=L.get("BF_WORKTREE"), wt_exists=os.path.isdir(L.get("BF_WORKTREE") or "/nonexistent"))
            orphan_ledgers.append(o)

    if WITH_PRS:
        for s in [*sessions, *orphan_ledgers]:
            pr, wt = s.get("pr"), s.get("worktree") or s.get("cwd")
            if pr and wt and os.path.isdir(wt):
                out = run(["gh", "pr", "view", pr, "--json", "state", "-q", ".state"], 20, cwd=wt)
                s["pr_state"] = out.strip() or None

    # terminals with no live Claude
    shells = []
    for t in terms:
        if t["handle"] in live_handles:
            continue
        tail = orca("terminal", "read", "--terminal", t["handle"]).get("terminal", {})
        lines = [l.rstrip() for l in (tail.get("tail") or []) if l.strip()]
        last = lines[-1] if lines else ""
        rid = RESUME.findall("\n".join(lines[-20:]))
        age = (now * 1000 - t["lastOutputAt"]) / 3.6e6 if t.get("lastOutputAt") else None
        kind = "exited" if tail.get("status") == "exited" else (
            "exited-claude" if rid and PROMPT.match(last) else ("idle-shell" if PROMPT.match(last) else "running"))
        shells.append(dict(handle=t["handle"], title=t.get("title"), workspace=t.get("worktreePath"),
                           kind=kind, resume=rid[-1] if rid else None, age_h=round(age, 1) if age is not None else None,
                           last=last[-70:]))

    # verdicts
    for s in sessions:
        flags = []
        if s["last"] and s["last"][0] == "error" and s["status"] != "busy":
            flags.append("STALLED-API")
        elif s["last"] and s["last"][0] == "error":
            flags.append("API-ERROR")
        if s["route"] != route:
            flags.append("OFF-ROUTE")
        if s.get("waiting"):
            flags.append("WAITING")
        if s["slug"] and s.get("orch_alive") is False:
            flags.append("ORPHAN-BUILDER")
        if (s.get("ctx") or 0) >= HIGH_CTX:
            flags.append("HIGH-CTX")
        if s["status"] == "idle" and s["idle_h"] >= STALE_H:
            flags.append("IDLE-LONG")
        if s.get("pr_state") == "MERGED":
            flags.append("PR-MERGED")
        s["flags"] = flags or ["OK"]
        s["role"] = "orchestrator" if s.get("builders") or (s.get("title") or "").startswith("🎛") else ("builder" if s["slug"] else ("worker" if s["worker"] else ""))

    disk = shutil.disk_usage("/System/Volumes/Data" if os.path.exists("/System/Volumes/Data") else "/")
    report = dict(route=route, sessions=sessions, daemons=daemons, shells=shells,
                  orphan_ledgers=orphan_ledgers, disk_free_gb=round(disk.free / 1e9))
    if AS_JSON:
        print(json.dumps(report, indent=1, default=str)); return
    render(report)


def short(p, n=34):
    p = (p or "").replace(f"{HOME}/orca/workspaces/", "ws/").replace("/Volumes/Workspace/repos/01_business/", "")
    return p if len(p) <= n else "…" + p[-(n - 1):]


def render(r):
    S = f"{SKILL}/scripts"
    print(f"route a new shell gets: {r['route']}    disk free: {r['disk_free_gb']} GB\n")
    print("LIVE CLAUDE SESSIONS")
    order = sorted(r["sessions"], key=lambda s: (s["host"], s["workspace"] or s["cwd"] or "", s["role"] != "orchestrator"))
    for s in order:
        ctx = f"{s['ctx_tokens'] // 1000}k" if s.get("ctx_tokens") else "?"
        h = (s["handle"] or "-")[5:13] if s["handle"] else "(not orca)"
        role = {"orchestrator": "🎛", "builder": "🔨", "worker": "👷"}.get(s["role"], "  ")
        print(f"  {role} {h:10} {str(s['name'])[:30]:30} {s['status'] or '?':5} ctx={ctx:>4} "
              f"{short(s['workspace'] or s['cwd'], 30):30} {' '.join(s['flags'])}")
        if s["route"] != r["route"]:
            print(f"       route={s['route']}")
        if s["slug"]:
            print(f"       builder {s['slug']} → orchestrator {s.get('orch_peer')} "
                  f"({'alive' if s.get('orch_alive') else 'GONE'}) status={s.get('bf_status')} pr={s.get('pr')} {s.get('pr_state') or ''}")
        if "STALLED-API" in s["flags"] and s["last"]:
            print(f"       last turn: {s['last'][2][:110]}")
    bad_d = [d for d in r["daemons"] if d["route"] != r["route"]]
    if r["daemons"]:
        print(f"\nBACKGROUND DAEMONS/SPARES: {len(r['daemons'])} ({len(bad_d)} on an old route)")
        for d in bad_d:
            print(f"  pid {d['pid']} route={d['route']}  {d['what'][:70]}")
    print("\nTABS WITHOUT A LIVE CLAUDE")
    for t in sorted(r["shells"], key=lambda t: -(t["age_h"] or 0)):
        age = f"{t['age_h']:.0f}h" if t["age_h"] is not None and t["age_h"] < 1e5 else "old"
        print(f"  {t['handle'][5:13]} {t['kind']:13} {age:>5} {str(t['title'])[:32]:32} {short(t['workspace'], 30)}"
              + (f" resume={t['resume'][:8]}" if t["resume"] else ""))
    if r["orphan_ledgers"]:
        print("\nBUILDER LEDGERS WITH NO LIVE BUILDER")
        for o in r["orphan_ledgers"]:
            print(f"  {o['slug']:40} status={o['status']} pr={o['pr']} {o.get('pr_state') or ''} "
                  f"worktree={'yes' if o['wt_exists'] else 'gone'}")

    # actions, in order
    acts = []
    move = [s for s in r["sessions"] if s["handle"] and ({"STALLED-API", "OFF-ROUTE"} & set(s["flags"]))]
    move.sort(key=lambda s: {"orchestrator": 0, "": 1, "worker": 2, "builder": 3}[s["role"]])
    for s in move:
        acts.append(f"{S}/restart.sh {s['handle']}    # {s['name']} ({' '.join(s['flags'])})")
    for s in r["sessions"]:
        if s["handle"] and "HIGH-CTX" in s["flags"] and s not in move:
            acts.append(f"# {s['name']} at {s['ctx']:.0f}% context: have it run /handoff, then {S}/restart.sh {s['handle']} --fresh")
        if "ORPHAN-BUILDER" in s["flags"]:
            acts.append(f"# builder {s['slug']}: its orchestrator tab is gone; restart the orchestrator first, or repoint it with resume.sh")
        if "PR-MERGED" in s["flags"] and s["slug"]:
            acts.append(f"/cmux-trash-collector {s['slug']}    # PR merged")
    if bad_d:
        acts.append(f"kill {' '.join(str(d['pid']) for d in bad_d)}    # daemons/spares on an old route; Claude starts a fresh one on demand")
    dead = [t for t in r["shells"] if t["kind"] in ("exited", "exited-claude", "idle-shell")
            and (t["age_h"] is None or t["age_h"] >= STALE_H)]
    if dead:
        acts.append(f"{S}/close.sh {' '.join(t['handle'] for t in dead)}    # {len(dead)} idle/exited tabs older than {STALE_H:.0f}h")
    for o in r["orphan_ledgers"]:
        if o.get("pr_state") == "MERGED" or not o["wt_exists"]:
            acts.append(f"/cmux-trash-collector {o['slug']}    # ledger left behind ({o.get('pr_state') or 'worktree gone'})")
    if r["disk_free_gb"] < 40:
        acts.append(f"/disk-cleanup    # only {r['disk_free_gb']} GB free")
    print("\nSUGGESTED ACTIONS" + ("" if acts else ": none, everything looks healthy"))
    for a in acts:
        print("  " + a)


if __name__ == "__main__":
    main()
