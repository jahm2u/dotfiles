#!/usr/bin/env bash
# Shared helpers for the cmux-orchestrator / cmux-builder / cmux-trash-collector skills.
# Source this file; do not execute it.
#
# Ledger: one KEY=VALUE file per builder at <primary-repo>/_bmad/handoff/cmux/<slug>.env
# plus an append-only <slug>.log. A new ledger goes under the primary repo resolved from
# git's common dir, so this works from inside any worktree of the same repo. bf_load finds an
# existing one in any known root and later calls use that ledger's dir and repo.

export CMUX_QUIET=1

bf_die() { echo "ERROR: $*" >&2; exit 1; }

# Absolute path of the PRIMARY checkout (the one that owns .git), from anywhere in the repo.
bf_cwd_root() {
  local common
  common=$(git rev-parse --git-common-dir 2>/dev/null) || return 1
  common=$(cd "$common" && pwd -P) || return 1
  dirname "$common"
}

bf_primary_root() {
  if [ -n "${_bf_pinned_dir:-}" ]; then
    dirname "$(dirname "$(dirname "$_bf_pinned_dir")")"
    return
  fi
  bf_cwd_root || bf_die "not inside a git repo"
}

bf_ledger_dir() {
  local d
  if [ -n "${_bf_pinned_dir:-}" ]; then d=$_bf_pinned_dir
  else d="$(bf_primary_root)/_bmad/handoff/cmux"; fi
  mkdir -p "$d/archive"
  echo "$d"
}

bf_ledger_file() { echo "$(bf_ledger_dir)/$1.env"; }
bf_log_file()    { echo "$(bf_ledger_dir)/$1.log"; }

bf_roots_file() { echo "${XDG_STATE_HOME:-$HOME/.local/state}/cmux-orchestrator/roots"; }

bf_known_roots() {
  local p cwd r rf; rf=$(bf_roots_file)
  { [ -n "${1:-}" ] && printf '%s\n' "$1"
    [ -f "$rf" ] && cat "$rf"
    for p in $(pgrep -f -- "cmux-builder/builder-settings.json" 2>/dev/null); do
      cwd=$(lsof -a -p "$p" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p') || continue
      case "$cwd" in */.claude/worktrees/wt-*) printf '%s\n' "${cwd%/.claude/worktrees/*}";; esac
    done
  } | while IFS= read -r r; do [ -n "$r" ] && [ -d "$r" ] || continue; (cd "$r" && pwd -P) || true; done | awk '!seen[$0]++'
}

bf_find_ledger() {
  local slug=$1 r hits="" n=0 roots
  roots=$(bf_known_roots "$(bf_cwd_root 2>/dev/null || true)")
  while IFS= read -r r; do
    [ -n "$r" ] || continue
    if [ -f "$r/_bmad/handoff/cmux/$slug.env" ] && grep -q '^BF_SLUG=' "$r/_bmad/handoff/cmux/$slug.env"; then
      hits="$hits$r/_bmad/handoff/cmux/$slug.env"$'\n'; n=$((n + 1))
    fi
  done <<< "$roots"
  if [ "$n" -eq 0 ]; then
    bf_die "no ledger for slug '$slug' in any known root: $(printf '%s' "$roots" | tr '\n' ' ')"
  elif [ "$n" -gt 1 ]; then
    bf_die "slug '$slug' has a ledger in more than one root; collect or rename one: $(printf '%s' "$hits" | tr '\n' ' ')"
  fi
  dirname "${hits%$'\n'}"
}

# Load a ledger into the current shell (exports BF_* vars).
bf_load() {
  local d; d=$(bf_find_ledger "$1") || exit 1
  _bf_pinned_dir=$d
  local f="$d/$1.env"
  # A pre-herdr ledger has no BF_MUX line, and a herdr builder's own env exports
  # BF_MUX=herdr -- without this unset, that ledger would load as herdr.
  unset BF_MUX BF_HERDR_SOCKET BF_BUILDER_TAB BF_BUILDER_AGENT
  set -a; # shellcheck disable=SC1090
  . "$f"; set +a
  bf_herdr_env
}

# Set or replace one KEY in a ledger file.
bf_set() { # slug key value
  local f; f=$(bf_ledger_file "$1")
  local key=$2 val=$3
  [ -f "$f" ] || bf_die "ledger missing: $f"
  if grep -q "^${key}=" "$f"; then
    # portable in-place replace (macOS sed needs the '' arg)
    sed -i '' "s|^${key}=.*|${key}=${val}|" "$f"
  else
    echo "${key}=${val}" >> "$f"
  fi
}

bf_now() { date -u +%Y-%m-%dT%H:%M:%SZ; }

# Append a line to the builder's log.
bf_logline() { # slug phase msg
  local f; f=$(bf_ledger_file "$1")
  [ -f "$f" ] || bf_die "ledger missing: $f"
  echo "$(bf_now)|$2|$3" >> "$(bf_log_file "$1")"
}

# Give a worktree real node_modules folders: APFS clones (cp -c, copy-on-write) of the primary's.
# Never a symlink: an `npm ci` through a link to the primary emptied or rewrote the PRIMARY's tree
# and broke every other builder, about a dozen times (jahm2u/ajuda-brain issue 400).
#   symlink in the worktree -> removed and cloned; real dir -> left alone;
#   missing in the primary, or its parent dir missing in the worktree -> skipped.
# A failed clone warns, removes the partial copy and leaves the path missing. Never returns
# non-zero; BF_NM_CLONED holds how many were cloned.
bf_clone_node_modules() { # root wt rel...
  local root=$1 wt=$2 rel src dst s
  shift 2
  BF_NM_CLONED=0
  for rel in "$@"; do
    src="$root/$rel"; dst="$wt/$rel"
    [ -d "$src" ] || continue
    [ -d "$(dirname "$dst")" ] || continue
    if [ -L "$dst" ]; then
      rm "$dst"
    elif [ -e "$dst" ]; then
      continue
    fi
    s=$(date +%s)
    rm -rf "$dst.cloning"
    # -H: when the primary's node_modules is itself a link, clone its target, not the link.
    if cp -c -R -H "$src" "$dst.cloning" && mv "$dst.cloning" "$dst"; then
      echo "cloned $rel ($(( $(date +%s) - s ))s)"
      BF_NM_CLONED=$((BF_NM_CLONED + 1))
    else
      rm -rf "$dst.cloning"
      echo "WARNING: could not clone $src into $dst; it stays missing (run npm ci there)" >&2
    fi
  done
  return 0
}

bf_shared_snapshot() { # slug worktree root...
  local slug=$1 wt=$2 out; shift 2
  out="$(bf_ledger_dir)/$slug.shared"
  _bf_shared_py snapshot "$out" "$wt" "$@"
}

bf_shared_drift() { # snapshot-file self-slug
  [ -f "$1" ] || return 0
  local -a roots=()
  local r
  while IFS= read -r r; do [ -n "$r" ] && roots+=("$r"); done < <(bf_known_roots "$(bf_cwd_root 2>/dev/null || true)")
  _bf_shared_py drift "$1" "$2" ${roots[@]+"${roots[@]}"}
}

_bf_shared_py() {
  GIT_OPTIONAL_LOCKS=0 python3 - "$@" <<'BF_PY'
import collections, glob, hashlib, json, os, subprocess, sys

SKIP = (".claude/worktrees/", "_bmad/handoff/")

def git(root, *args):
    r = subprocess.run(["git", "-C", root, *args], capture_output=True, text=True)
    return r.stdout if r.returncode == 0 else None

def unquote(p):
    if len(p) > 1 and p[0] == '"' and p[-1] == '"':
        try:
            return p[1:-1].encode("latin-1").decode("unicode_escape").encode("latin-1").decode("utf-8")
        except Exception:
            return p[1:-1]
    return p

def paths(line):
    return [unquote(p) for p in line[3:].split(" -> ")]

def status(root):
    out = git(root, "status", "--porcelain", "--untracked-files=all")
    if out is None:
        sys.exit("ERROR: git status failed in %s" % root)
    return [l for l in out.splitlines() if l and not any(p.startswith(SKIP) for p in paths(l))]

def root_state(root):
    head = (git(root, "rev-parse", "--verify", "-q", "HEAD") or "").strip()
    common = (git(root, "rev-parse", "--git-common-dir") or ".git").strip()
    excl = os.path.join(root, common, "info", "exclude")
    try:
        data = open(excl, "rb").read()
        sha = hashlib.sha256(data).hexdigest()
        lines = data.decode("utf-8", "replace").splitlines()
    except OSError:
        sha, lines = "-", []
    st = status(root)
    return {"root": root, "head": head, "exclude_sha": sha, "exclude": lines, "status": st,
            "content": {l: content_sha(root, l) for l in st}}

def content_sha(root, line):
    rel = paths(line)[-1]
    p = os.path.join(root, rel)
    h = hashlib.sha256((git(root, "ls-files", "-s", "--", rel) or "").encode())
    if os.path.islink(p):
        h.update(("link:" + os.readlink(p)).encode())
        return h.hexdigest()
    if not os.path.isfile(p):
        return h.hexdigest()
    try:
        with open(p, "rb") as f:
            for chunk in iter(lambda: f.read(1 << 20), b""):
                h.update(chunk)
    except OSError:
        return "?"
    return h.hexdigest()

def mtime(p):
    try:
        return str(os.stat(p).st_mtime_ns)
    except OSError:
        return "gone"

def nm_links(wt):
    found = []
    for dp, dns, fns in os.walk(wt):
        rel = os.path.relpath(dp, wt)
        depth = 0 if rel == "." else rel.count(os.sep) + 1
        for n in dns + fns:
            p = os.path.join(dp, n)
            if n == "node_modules" and os.path.islink(p):
                t = os.path.realpath(p)
                found.append({"link": p, "target": t, "mtime": mtime(t)})
        dns[:] = [d for d in dns if d not in (".git", "node_modules") and depth < 4]
    return found

def snapshot(out, wt, roots):
    seen, rs = set(), []
    for r in roots:
        r = os.path.realpath(r)
        if r in seen or git(r, "rev-parse", "--git-dir") is None:
            continue
        seen.add(r)
        rs.append(root_state(r))
    nms = [n for n in (nm_links(wt) if os.path.isdir(wt) else []) if any(under(n["target"], r["root"]) for r in rs)]
    snap = {"version": 1, "worktree": wt, "roots": rs, "node_modules": nms}
    tmp = out + ".tmp"
    with open(tmp, "w") as f:
        json.dump(snap, f, indent=1)
    os.replace(tmp, out)

def env_file(path):
    d = {}
    try:
        for l in open(path, encoding="utf-8", errors="replace"):
            if "=" in l:
                k, v = l.rstrip("\n").split("=", 1)
                d[k] = v.strip("'\"")
    except OSError:
        pass
    return d

def others(self_slug, known):
    res = []
    for r in known:
        for f in sorted(glob.glob(os.path.join(r, "_bmad/handoff/cmux/*.env"))):
            e = env_file(f)
            slug, wt = e.get("BF_SLUG"), e.get("BF_WORKTREE", "")
            if not slug or slug == self_slug or not wt or not os.path.isdir(wt):
                continue
            shares = {os.path.realpath(r)}
            for d in e.get("BF_ADD_DIRS", "").split() + [e.get("BF_BMAD_ROOT", "")]:
                if d:
                    shares.add(primary_of(d))
            touched = set()
            for l in (git(wt, "status", "--porcelain", "--untracked-files=all") or "").splitlines():
                touched.update(paths(l))
            for base in ("origin/main", "origin/master", "main", "master"):
                mb = (git(wt, "merge-base", "HEAD", base) or "").strip()
                if mb:
                    touched.update((git(wt, "diff", "--name-only", mb, "HEAD") or "").splitlines())
                    break
            res.append({"slug": slug, "own": os.path.realpath(r), "shares": shares, "paths": touched})
    return res

def primary_of(d):
    common = (git(d, "rev-parse", "--git-common-dir") or "").strip() if os.path.isdir(d) else ""
    if not common:
        return os.path.realpath(d)
    return os.path.dirname(os.path.realpath(os.path.join(d, common)))

def overlaps(a, b):
    return under(a, b) or under(b, a)

def under(path, root):
    return path == root or path.startswith(root.rstrip("/") + "/")

def collected_spec(root, ps, self_slug):
    arch = os.path.join(root, "_bmad/handoff/cmux/archive")
    if not os.path.isdir(arch):
        return False
    for p in ps:
        b = os.path.basename(p)
        if not (p.startswith("_bmad-output/implementation-artifacts/spec-") and b.endswith(".md")):
            continue
        for a in os.listdir(arch):
            if a != self_slug and (b == "spec-%s.md" % a or b.startswith("spec-%s-" % a)) \
               and os.path.isfile(os.path.join(arch, a, b)):
                return True
    return False

def upstream(root):
    for ref in ("@{u}", "refs/remotes/origin/HEAD"):
        sha = (git(root, "rev-parse", "--verify", "-q", ref + "^{commit}") or "").strip()
        if sha:
            return sha
    return ""

def commit_paths(root, *revs):
    out = git(root, "log", "--format=%x1e%H", "--name-only", "-m", *revs) or ""
    res, cur = collections.OrderedDict(), None
    for l in out.split("\n"):
        if l.startswith("\x1e"):
            cur = l[1:]
            res.setdefault(cur, [])
        elif l and cur:
            res[cur].append(l)
    return res

def split_commits(root, old, new):
    up = upstream(root)
    allc = commit_paths(root, new, "^" + old)
    local = commit_paths(root, new, "^" + old, "^" + up) if up else allc
    ff = set()
    for c, ps in allc.items():
        if c not in local:
            ff.update(ps)
    return local, ff

def drift(snapfile, self_slug, known):
    snap = json.load(open(snapfile))
    known = [os.path.realpath(k) for k in known if k and os.path.isdir(k)]
    known += [r["root"] for r in snap["roots"] if r["root"] not in known and os.path.isdir(r["root"])]
    oth = others(self_slug, known)
    groups = collections.OrderedDict()

    def add(group, root, text):
        groups.setdefault(group, collections.OrderedDict()).setdefault(root, []).append(text)

    def label(slugs):
        return "not attributable (%s)" % ",".join(slugs) if slugs else ""

    def shares_root(o, root):
        return any(overlaps(root, s) for s in o["shares"])

    def sharers(root):
        return [o["slug"] for o in oth if shares_root(o, root)]

    def attribute(root, ps):
        group = label([o["slug"] for o in oth if shares_root(o, root)
                       and (not overlaps(root, o["own"]) or any(p in o["paths"] for p in ps))])
        if not group and collected_spec(root, ps, self_slug):
            group = "not attributable (collector)"
        return group

    for old in snap["roots"]:
        root = old["root"]
        if not os.path.isdir(root):
            add("", root, "root gone")
            continue
        cur = root_state(root)
        ff = set()
        if cur["head"] != old["head"]:
            if old["head"] and cur["head"] and subprocess.run(
                    ["git", "-C", root, "merge-base", "--is-ancestor", old["head"], cur["head"]],
                    capture_output=True).returncode == 0:
                local, ff = split_commits(root, old["head"], cur["head"])
                if local:
                    lpaths = collections.OrderedDict()
                    for c in local:
                        for p in local[c]:
                            lpaths.setdefault(p, None)
                    by = collections.OrderedDict()
                    for p in lpaths:
                        by.setdefault(attribute(root, [p]), []).append(p)
                    for g, ps in by.items():
                        add(g, root, "HEAD +%d local commit(s): %s" % (len(local), " ".join(ps)))
                    if not by:
                        add(attribute(root, []), root, "HEAD +%d local commit(s)" % len(local))
            else:
                add("", root, "HEAD %s->%s (not a fast-forward)" % (old["head"][:9] or "-", cur["head"][:9] or "-"))
        if cur["exclude_sha"] != old["exclude_sha"]:
            o, c = collections.Counter(old["exclude"]), collections.Counter(cur["exclude"])
            texts = ["info/exclude +" + l for l in (c - o).elements()] + ["info/exclude -" + l for l in (o - c).elements()]
            for t in texts or ["info/exclude changed"]:
                add(label(sharers(root)), root, t)
        before, after = set(old["status"]), set(cur["status"])
        changes = [("+", l) for l in cur["status"] if l not in before] + [("-", l) for l in old["status"] if l not in after]
        oc = old.get("content", {})
        changes += [("~", l) for l in cur["status"] if l in before and l in oc and oc[l] != cur["content"][l]]
        for sign, line in changes:
            ps = paths(line)
            if any(p in ff for p in ps):
                group = "not attributable (fast-forward)"
            else:
                group = attribute(root, ps)
            add(group, root, "status " + sign + line)
    for nm in snap.get("node_modules", []):
        now = mtime(nm["target"])
        if now == nm["mtime"]:
            continue
        roots = [r["root"] for r in snap["roots"] if under(nm["target"], r["root"])]
        root = roots[0] if roots else (snap["roots"][0]["root"] if snap["roots"] else "?")
        add(label(sharers(root)), root, "node_modules %s mtime %s->%s" % (nm["target"], nm["mtime"], now))
    if not groups:
        return
    parts = []
    for g in ([""] if "" in groups else []) + [g for g in groups if g]:
        body = "; ".join("%s: %s" % (r, ", ".join(ts)) for r, ts in groups[g].items())
        parts.append("%s: %s" % (g, body) if g else body)
    print("shared-state: " + " // ".join(parts))

if sys.argv[1] == "snapshot":
    snapshot(sys.argv[2], sys.argv[3], sys.argv[4:])
else:
    drift(sys.argv[2], sys.argv[3], sys.argv[4:])
BF_PY
}

# --- multiplexer backend ----------------------------------------------------------------
# Two backends: cmux (the original) and herdr. The backend is decided ONCE, at spawn, from
# the orchestrator's own terminal (HERDR_ENV=1 means it is a herdr pane) and recorded in the
# ledger as BF_MUX. Ledgers written before the herdr port carry no BF_MUX and stay cmux.
# Every helper below dispatches on it, so call sites never need to know which one they drive.
#
# In herdr a "target" is a bare pane id (w1:p3) instead of cmux's --workspace/--surface flag
# string. herdr ids are scoped to one server, so the ledger also records the server socket
# (BF_HERDR_SOCKET) and bf_load exports it: a script run from ANOTHER herdr session, or from
# outside herdr entirely, still reaches the right server.
bf_mux() { echo "${BF_MUX:-cmux}"; }
bf_is_herdr() { [ "${BF_MUX:-cmux}" = herdr ]; }
bf_is_orca() { [ "${BF_MUX:-cmux}" = orca ]; }
bf_caller_is_herdr() { [ "${HERDR_ENV:-}" = 1 ] && [ -n "${HERDR_PANE_ID:-}" ]; }
bf_caller_is_orca() { [ "${TERM_PROGRAM:-}" = Orca ] && [ -n "${ORCA_TERMINAL_HANDLE:-}" ]; }
bf_herdr_env() { # point the herdr CLI at the ledger's server
  if bf_is_herdr && [ -n "${BF_HERDR_SOCKET:-}" ]; then export HERDR_SOCKET_PATH="$BF_HERDR_SOCKET"; fi
  return 0
}

# --- Orca (stablyai Orca.app) -----------------------------------------------------------
# Third backend. In Orca a "workspace" is an Orca worktree id (ORCA_WORKTREE_ID, of the form
# <repo-id>::<path>) and a "surface" is a runtime terminal handle (term_<uuid>). Builders are
# tabs created in the ORCHESTRATOR's worktree: `orca terminal create` only accepts worktrees
# Orca has registered, and the builder's .claude/worktrees/wt-<slug> is a plain git worktree
# it does not know. The tab's command cd's into the builder worktree first.
# The ledger also keeps the tab's paneKey (<tabId>:<leafId>) in BF_BUILDER_TAB: that is the key
# `orca worktree ps` reports agent state under (working / idle / ...), via Orca's Claude hook.
#
# /usr/local/bin/orca resolves the app from its own symlink and fails when it was installed as
# a copy ("Unable to determine Orca.app path"); a symlink into the app works (mini-mp, 2026-11-12).
# Calling the bundled CLI directly works either way.
bf_orca() {
  local app="${ORCA_APP:-/Applications/Orca.app}"
  ELECTRON_RUN_AS_NODE=1 "$app/Contents/MacOS/Orca" "$app/Contents/Resources/app.asar.unpacked/out/cli/index.js" "$@"
}
# Run an orca command with --json and print one python expression over its "result".
bf_orca_q() { # expr orca-args...
  local expr=$1; shift
  bf_orca "$@" --json 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)
if not d.get("ok"): sys.exit(1)
r=d["result"]
print('"$expr"')'
}

# Workspace ref of the terminal this script runs in (e.g. workspace:16, or w1 in herdr).
# Keyed on the CALLER's terminal, not the ledger: ls.sh compares it against BF_ORCH_WS.
bf_my_workspace() {
  if bf_caller_is_herdr; then echo "$HERDR_WORKSPACE_ID"; return 0; fi
  if bf_caller_is_orca; then echo "$ORCA_WORKTREE_ID"; return 0; fi
  cmux identify --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["caller"]["workspace_ref"])'
}

# The CALLER's own surface (herdr: its pane). Needed because a builder is a tab INSIDE the
# orchestrator's workspace, so a workspace ref alone no longer identifies which you mean.
bf_my_surface() {
  if bf_caller_is_herdr; then echo "$HERDR_PANE_ID"; return 0; fi
  if bf_caller_is_orca; then echo "$ORCA_TERMINAL_HANDLE"; return 0; fi
  cmux identify --json 2>/dev/null | python3 -c 'import json,sys; print(json.load(sys.stdin)["caller"]["surface_ref"])'
}

# Last N rendered lines of a target's terminal. The one read primitive every script uses.
bf_read() { # target lines
  if bf_is_orca; then
    # --screen is the rendered frame; the default stream read stacks every repaint of a TUI.
    bf_orca_q 'chr(10).join(r["terminal"]["tail"][-'"${2:-40}"':])' terminal read --terminal "$1" --screen
    return 0
  fi
  if bf_is_herdr; then
    # Read with ANSI so Claude Code's prompt SUGGESTION can be dropped: it renders dim
    # (ESC[2m ... ESC[0m) after the ❯ and is never typed, but a plain read shows it as
    # input, so every poll of a healthy builder classified STALLED and ls.sh said
    # "unsubmitted" (2026-10-04, found by a sibling session). Strip dim runs, then
    # every remaining escape, so callers see the same plain text as before.
    herdr pane read "$1" --source recent --lines "${2:-40}" --format ansi 2>/dev/null \
      | perl -pe 's/\e\[2m.*?(?=\e\[|$)//g; s/\e\[[0-9;?]*[A-Za-z]//g'
  else
    cmux read-screen $1 --lines "${2:-40}" 2>/dev/null
  fi
}

# Text currently sitting UNSUBMITTED in a prompt (empty when the prompt is clear).
# No `❯` on screen at all (mid-turn, or a dialog) also reads as empty -- the safe
# direction, since a false "still there" would loop on Enter.
bf_prompt_text() { # target-flags
  bf_read "$1" 14 \
    | sed -n 's/^[[:space:]]*❯[[:space:]]*//p' | tail -1 \
    | grep -v '^Press up to edit queued messages' || true
}

# Press one key in a target (enter, esc, 2, ...).
bf_send_key() { # target key
  if bf_is_orca; then
    # orca terminal send has no named keys: Enter is --enter, the rest are raw bytes.
    case "$2" in
      enter) bf_orca terminal send --terminal "$1" --text "" --enter --json >/dev/null 2>&1 ;;
      esc|escape) bf_orca terminal send --terminal "$1" --text $'\e' --json >/dev/null 2>&1 ;;
      *) bf_orca terminal send --terminal "$1" --text "$2" --json >/dev/null 2>&1 ;;
    esac
    return $?
  fi
  if bf_is_herdr; then herdr pane send-keys "$1" "$2" >/dev/null 2>&1
  else cmux send-key $1 "$2" >/dev/null; fi
}

# Orca delivery. `terminal send --text --enter --wait-submit` writes text + Enter and, for a
# pane Orca recognises as an agent, reports the stages it observed; `turn_started` means the
# prompt was submitted. A message sent while the builder is mid-turn is queued by Claude and
# never shows turn_started within the wait, so the fallback is the same screen check as cmux:
# a clear prompt (or Claude's "queued" hint, which bf_prompt_text drops) means delivered.
# Otherwise reissue ONCE with --retry-request: Orca dedupes on that id, so a submit that did
# land is not typed twice. Long text goes to a file, as for the other backends.
bf_orca_send_line() { # handle text
  local h="$1" text="$2" f out stages req left
  if [ "${#text}" -gt 800 ]; then
    f="${TMPDIR:-/tmp}/bf-msg-$(date +%s)-$$.md"
    printf '%s\n' "$text" > "$f"
    text="${text:0:160}... [message too long for the prompt; read it in full: $f]"
  fi
  out=$(bf_orca terminal send --terminal "$h" --text "$text" --enter --wait-submit 6 --json 2>&1) || {
    echo "WARNING: orca terminal send to $h failed: ${out:0:200}" >&2; return 1; }
  read -r stages req < <(printf '%s' "$out" | python3 -c '
import json,sys
d=json.load(sys.stdin); p=(d.get("result",{}).get("send") or {}).get("prompt") or {}
print(",".join(p.get("stages",[])) + ("|"+p.get("provider","") if p.get("provider") in ("unsupported","old-host") else ""), p.get("requestId","-"))' 2>/dev/null) || true
  case "$stages" in *turn_started*|*"|unsupported"|*"|old-host") return 0;; esac
  sleep 1
  left="$(bf_prompt_text "$h")"
  [ -z "$left" ] && return 0
  if [ -n "$req" ] && [ "$req" != - ]; then
    bf_orca terminal send --terminal "$h" --text "$text" --enter --retry-request "$req" --wait-submit 6 --json >/dev/null 2>&1 || true
    sleep 1
    left="$(bf_prompt_text "$h")"
    [ -z "$left" ] && return 0
  fi
  echo "WARNING: prompt still holds unsubmitted text on $h: $left" >&2
  return 1
}

# herdr delivery. `herdr agent prompt` writes text + Enter as one ordered submission
# (bracketed paste aware), so none of the cmux Enter-retry machinery below applies. It
# REFUSES an agent sitting at an approval/question dialog (agent_blocked) before typing
# anything -- retry for about a minute, then give up loudly; the caller's ledger log keeps
# the message either way. A pane with no recognised agent (agent_not_found) gets raw
# text + Enter, which is what a shell or a stand-in needs.
# Long text goes to a file and only its path is sent: the same rule as cmux, where a long
# `send` silently loses its middle.
bf_herdr_send_line() { # pane text
  local pane="$1" text="$2" out i f
  if [ "${#text}" -gt 800 ]; then
    f="${TMPDIR:-/tmp}/bf-msg-$(date +%s)-$$.md"
    printf '%s\n' "$text" > "$f"
    text="${text:0:160}... [message too long for the prompt; read it in full: $f]"
  fi
  for i in 1 2 3 4 5 6 7; do
    if out=$(herdr agent prompt "$pane" "$text" 2>&1); then return 0; fi
    case "$out" in
      *agent_blocked*) sleep 10 ;;
      *agent_not_found*)
        herdr pane send-text "$pane" "$text" >/dev/null 2>&1 || return 1
        sleep 0.5
        herdr pane send-keys "$pane" enter >/dev/null 2>&1
        return $? ;;
      *) echo "WARNING: herdr agent prompt $pane failed: $out" >&2; return 1 ;;
    esac
  done
  echo "WARNING: $pane stayed at a dialog for ~70s; message NOT delivered: ${text:0:120}" >&2
  return 1
}

# Type a line into a Claude prompt and SUBMIT it -- verifying the submit landed.
#
# Two steps on purpose: text first, Enter after a beat. A trailing \n inside `send`
# is treated as paste-with-newline by the TUI and does not always submit.
#
# But the Enter itself goes missing often enough to matter. On 2026-09-11 ALL THREE
# live builders in BabaFlow had been idle ~3h holding a typed-but-unsubmitted line,
# one of them the literal "[orchestrator] check round 7" that tell.sh had typed. An
# idle builder logs nothing, so nothing noticed. Hence: clear any stale fragment
# first (otherwise the new text CONCATENATES onto it), then confirm the prompt came
# back empty, re-pressing Enter up to 3 times before failing loudly.
# NOTE (2026-09-11): clearing a stale prompt is NOT actually solved here.
#
# Two separate defects, both verified, neither fixed because the fix needs bf_target to
# stop returning flags as a STRING:
#   1. `ctrl+u` does not clear a Claude TUI prompt. cmux returns OK; the text stays.
#      Repeated `backspace` DOES work -- but see 2 before writing that loop.
#   2. cmux ignores flags that arrive via SHELL VARIABLE EXPANSION. `cmux send $target ...`
#      lands on the CALLER's own surface while the byte-identical literal form lands on the
#      target. So a backspace loop written as `cmux send-key $target backspace` would erase
#      YOUR OWN prompt, not the builder's. That is why this is a comment and not code.
# CORRECTION (2026-09-12), measured -- two of the claims above are wrong:
#   * `cmux send` REPLACES the prompt contents, it does NOT concatenate. A stalled builder
#     holding `node scripts/pr-watch.js 3567 --wait` took a fresh `cmux send` and the old
#     text was gone. So stale text is not a reason to avoid tell.sh.
#   * `cmux send-key <literal-flags> enter` can return OK and submit NOTHING -- four
#     attempts in a row did nothing on a stalled surface, while tell.sh to that same
#     surface submitted first time. The literal-vs-variable rule is NOT the whole story.
# And the verification below FAILS FALSE: it reads Claude's own "Press up to edit queued
# messages" hint as unsubmitted text, so a message queued while the builder is mid-turn
# reports as a failure and is then delivered anyway. Three such warnings on 2026-09-12,
# all three delivered exactly once.
# Consequence, both directions: `tell.sh`'s "sent to ..." is an echo of intent, and its
# non-zero exit is not proof of failure. READ THE BUILDER'S SCREEN BACK -- bare prompt
# plus your text in the transcript means delivered, whatever the exit code said.
bf_send_line() { # target-flags text
  local target="$1" text="$2" i left
  if bf_is_herdr; then bf_herdr_send_line "$target" "$text"; return $?; fi
  if bf_is_orca; then bf_orca_send_line "$target" "$text"; return $?; fi
  cmux send-key $target ctrl+u >/dev/null 2>&1 || true
  cmux send $target -- "$text" >/dev/null
  sleep 0.7
  for i in 1 2 3; do
    cmux send-key $target enter >/dev/null
    sleep 1.0
    left="$(bf_prompt_text "$target")"
    [ -z "$left" ] && return 0
  done
  echo "WARNING: prompt still holds unsubmitted text after 3 Enter attempts: $left" >&2
  return 1
}

bf_say_to() { # workspace-ref text (herdr: a pane id or agent name; orca: a terminal handle)
  if bf_is_herdr || bf_is_orca; then bf_send_line "$1" "$2"; return $?; fi
  bf_send_line "--workspace $1" "$2"
}

# --- orchestrator addressing ----------------------------------------------------------
# Mirror of bf_target for the OTHER direction. Since builders-as-tabs a builder shares
# its orchestrator's workspace, so `--workspace $BF_ORCH_WS` is ambiguous and cmux can
# deliver a builder's own report into its own prompt -- observed repeatedly on
# 2026-09-12, where a converged PR sat unnoticed because its report never arrived.
# BF_ORCH_SURFACE disambiguates. Ledgers written before this carry no surface and fall
# back to the old workspace-only form, so builders spawned earlier keep working.
bf_orch_target() {
  if bf_is_herdr || bf_is_orca; then printf '%s' "${BF_ORCH_SURFACE:-}"; return 0; fi
  if [ -n "${BF_ORCH_SURFACE:-}" ]; then
    printf -- '--workspace %s --surface %s' "${BF_ORCH_WS:-}" "$BF_ORCH_SURFACE"
  else
    printf -- '--workspace %s' "${BF_ORCH_WS:-}"
  fi
}

# True if the workspace ref still exists.
bf_ws_exists() {
  if bf_is_herdr; then herdr workspace get "$1" >/dev/null 2>&1; return $?; fi
  if bf_is_orca; then bf_orca worktree show --worktree "id:$1" --json >/dev/null 2>&1; return $?; fi
  cmux list-workspaces 2>/dev/null | grep -q "^\*\? *$1 "
}

# --- builder addressing ---------------------------------------------------------------
# A builder lives EITHER as a tab (surface) inside its orchestrator's own workspace --
# the default since builders-as-tabs -- or, for --place workspace and for every ledger
# written before that, as a workspace of its own.
#
# Tab mode stores BF_BUILDER_SURFACE plus BF_BUILDER_WS, where BF_BUILDER_WS is the HOST
# workspace (the orchestrator's), NOT a workspace of the builder's own. Legacy ledgers
# carry BF_BUILDER_WS alone and no surface. bf_target emits the right cmux flags for
# either shape so no call site has to know which it is -- that is what keeps builders
# spawned before this change supervisable by the scripts after it.
bf_target() {
  if bf_is_herdr || bf_is_orca; then printf '%s' "${BF_BUILDER_SURFACE:-}"; return 0; fi
  if [ -n "${BF_BUILDER_SURFACE:-}" ]; then
    printf -- '--workspace %s --surface %s' "$BF_BUILDER_WS" "$BF_BUILDER_SURFACE"
  else
    printf -- '--workspace %s' "${BF_BUILDER_WS:-}"
  fi
}

# True if the builder is still there, whichever shape it has.
bf_builder_alive() {
  if bf_is_herdr; then
    [ -n "${BF_BUILDER_SURFACE:-}" ] && herdr pane get "$BF_BUILDER_SURFACE" >/dev/null 2>&1
    return $?
  fi
  if bf_is_orca; then
    # A closed tab's handle still answers `terminal show` for a while, with connected=false.
    [ -n "${BF_BUILDER_SURFACE:-}" ] || return 1
    [ "$(bf_orca_q 'r["terminal"].get("connected")' terminal show --terminal "$BF_BUILDER_SURFACE")" = True ]
    return $?
  fi
  if [ -n "${BF_BUILDER_SURFACE:-}" ]; then
    [ -n "${BF_BUILDER_WS:-}" ] || return 1
    cmux list-pane-surfaces --workspace "$BF_BUILDER_WS" 2>/dev/null \
      | grep -q "^\*\? *$BF_BUILDER_SURFACE "
  else
    bf_ws_exists "${BF_BUILDER_WS:-x}"
  fi
}

# The retry line off a rate-limited builder's screen ("Retry in 1830s."), for messages.
bf_rate_limit_note() {
  bf_read "$(bf_target)" 18 \
    | grep -oE '(Retry in [0-9]+s|All [0-9]+ accounts exhausted|usage limit reached[^.]*)' \
    | tr '\n' ' ' | sed 's/ $//'
}

# Human-readable location, for messages.
bf_builder_where() {
  if bf_is_orca; then echo "${BF_BUILDER_SURFACE:-unknown} (orca tab in ${BF_BUILDER_WS##*::})"; return 0; fi
  if bf_is_herdr; then echo "${BF_BUILDER_SURFACE:-unknown} (herdr${BF_BUILDER_TAB:+ tab $BF_BUILDER_TAB} in ${BF_BUILDER_WS:-?})"; return 0; fi
  if [ -n "${BF_BUILDER_SURFACE:-}" ]; then echo "$BF_BUILDER_SURFACE (tab in $BF_BUILDER_WS)"
  else echo "${BF_BUILDER_WS:-unknown}"; fi
}

# Type a line into the builder's Claude prompt, wherever it lives.
#
# KEEP IT SHORT. `cmux send` SILENTLY DROPS TEXT from a long message -- verified 2026-09-11,
# a ~1,900-char brief arrived with a large middle span missing, start and tail intact, no
# error at either end. For anything longer than a few lines, write a file and send the path.
bf_say_to_builder() { # text
  bf_send_line "$(bf_target)" "$1"
}

# What the builder is ACTUALLY doing right now, read off its screen:
#   busy        a turn is in flight
#   rate-limited killed mid-turn by a 429 / exhausted quota, with a retry timer
#   prompt      stopped on a permission dialog (approve.sh answers it)
#   unsubmitted idle, with text sitting in its prompt that was never submitted
#   idle        finished its turn, prompt clear, waiting on you
#   gone        the tab/workspace is no longer there
# The last logged phase CANNOT tell these apart -- an idle builder logs nothing,
# which is exactly how three builders sat dead for three hours after `pr-open`.
bf_builder_state() {
  local scr left
  bf_builder_alive || { echo gone; return 0; }
  if bf_is_herdr; then bf_herdr_builder_state; return 0; fi
  if bf_is_orca; then
    scr="$(bf_read "$BF_BUILDER_SURFACE" 18)"
    # Orca's Claude hook reports agent state per paneKey; trust "working" from it, and let
    # the screen heuristics below decide everything else (they also catch a 429 kill first).
    if ! printf '%s' "$scr" | grep -qE 'API Error.*429|\(429\)|accounts exhausted|usage limit reached' \
       && [ -n "${BF_BUILDER_TAB:-}" ] \
       && [ "$(bf_orca_q 'next((a.get("state","") for w in r["worktrees"] for a in (w.get("agents") or []) if a.get("paneKey")=="'"$BF_BUILDER_TAB"'"),"")' worktree ps)" = working ]; then
      echo busy; return 0
    fi
  else
    scr="$(cmux read-screen $(bf_target) --lines 18 2>/dev/null)"
  fi
  case "$scr" in
    *"Do you want to proceed"*|*"Do you want to make this edit"*) echo prompt; return 0;;
  esac
  # Checked BEFORE busy: a 429 can leave a stale spinner on screen, and "waiting out a
  # quota timer" is a different decision from "working". A builder killed mid-turn this
  # way CANNOT run report.sh, so its ledger freezes on its last phase -- 2950 sat reading
  # "pushing", which looks like progress, through 30 minutes of dead air.
  if printf '%s' "$scr" | grep -qE 'API Error.*429|\(429\)|accounts exhausted|usage limit reached'; then
    echo rate-limited; return 0
  fi
  # A turn in flight always renders a live token counter / interrupt hint.
  if printf '%s' "$scr" | grep -qE 'esc to interrupt|·[[:space:]]*↓[[:space:]]*[0-9]'; then
    echo busy; return 0
  fi
  left="$(bf_prompt_text "$(bf_target)")"
  [ -n "$left" ] && { echo unsubmitted; return 0; }
  echo idle
}

# herdr version of the above. herdr classifies the agent itself (idle/working/blocked/
# done/unknown via its Claude hook), which replaces the spinner heuristics; the screen is
# still read for the two things herdr cannot know: a 429 kill, and unsubmitted text.
# No agent in the pane any more (Claude exited back to the shell) reads as gone -- for
# every caller that means the same thing: nobody there to talk to.
bf_herdr_builder_state() {
  local st scr left
  st=$(herdr agent get "$BF_BUILDER_SURFACE" 2>/dev/null | python3 -c '
import json,sys
r=json.load(sys.stdin).get("result",{})
a=r.get("agent") or r
print(a.get("agent_status") or a.get("status") or "unknown")' 2>/dev/null) || { echo gone; return 0; }
  scr="$(bf_read "$BF_BUILDER_SURFACE" 18)"
  if printf '%s' "$scr" | grep -qE 'API Error.*429|\(429\)|accounts exhausted|usage limit reached'; then
    echo rate-limited; return 0
  fi
  case "$st" in
    working) echo busy; return 0;;
    blocked) echo prompt; return 0;;
    unknown)
      if printf '%s' "$scr" | grep -qE 'esc to interrupt|·[[:space:]]*↓[[:space:]]*[0-9]'; then echo busy; return 0; fi
      case "$scr" in *"Do you want to proceed"*|*"Do you want to make this edit"*) echo prompt; return 0;; esac;;
  esac
  left="$(bf_prompt_text "$BF_BUILDER_SURFACE")"
  [ -n "$left" ] && { echo unsubmitted; return 0; }
  echo idle
}

# --- status pills / notifications / sidebar log -----------------------------------------
# Cosmetic, never fatal. cmux: a pill on the orchestrator's sidebar row, a macOS
# notification, a line in the workspace log. herdr: a token on the orchestrator's
# workspace (display-only metadata) and a herdr notification; it has no log feed.
# orca: no status/log CLI, so the phase goes into the builder's TAB TITLE and the
# notification is a plain macOS one.
bf_pill() { # slug phase color orch-ws
  if bf_is_orca; then
    [ -n "${BF_BUILDER_SURFACE:-}" ] && bf_orca terminal rename --terminal "$BF_BUILDER_SURFACE" --title "🔨 $1 · $2" --json >/dev/null 2>&1
    return 0
  fi
  if bf_is_herdr; then
    herdr workspace report-metadata "$4" --source "bf-$1" --token "bf-$1=$2" >/dev/null 2>&1 || true
  else
    cmux set-status "bf-$1" "$2" --workspace "$4" --icon hammer --color "$3" --priority 50 >/dev/null 2>&1 || true
  fi
}
bf_pill_clear() { # slug orch-ws
  bf_is_orca && return 0
  if bf_is_herdr; then
    herdr workspace report-metadata "$2" --source "bf-$1" --clear-token "bf-$1" >/dev/null 2>&1 || true
  else
    cmux clear-status "bf-$1" --workspace "$2" >/dev/null 2>&1 || true
  fi
}
bf_notify() { # orch-ws title body
  if bf_is_orca; then
    osascript - "$2" "$3" >/dev/null 2>&1 <<'OSA' || true
on run argv
  display notification (item 2 of argv) with title (item 1 of argv)
end run
OSA
    return 0
  fi
  if bf_is_herdr; then
    herdr notification show "$2" --body "$3" --sound request >/dev/null 2>&1 || true
  else
    cmux notify --workspace "$1" --title "$2" --body "$3" >/dev/null 2>&1 || true
  fi
}
bf_wslog() { # ws level source msg
  bf_is_herdr && return 0
  bf_is_orca && return 0
  if [ -n "$2" ]; then cmux log --workspace "$1" --level "$2" --source "$3" -- "$4" >/dev/null 2>&1 || true
  else cmux log --workspace "$1" --source "$3" -- "$4" >/dev/null 2>&1 || true; fi
}

# Close what a builder occupies. Tab mode closes the TAB only -- in tab mode BF_BUILDER_WS
# is the orchestrator's own (host) workspace, so closing it would kill the orchestrator.
bf_close_builder() {
  if bf_is_orca; then
    [ -n "${BF_BUILDER_SURFACE:-}" ] && bf_orca terminal close --terminal "$BF_BUILDER_SURFACE" --tab --json >/dev/null 2>&1
    return 0
  fi
  if bf_is_herdr; then
    if [ -n "${BF_BUILDER_TAB:-}" ]; then herdr tab close "$BF_BUILDER_TAB" >/dev/null 2>&1 || true
    elif [ -n "${BF_BUILDER_WS:-}" ] && [ "${BF_BUILDER_WS}" != "${BF_ORCH_WS:-}" ]; then
      herdr workspace close "$BF_BUILDER_WS" >/dev/null 2>&1 || true
    elif [ -n "${BF_BUILDER_SURFACE:-}" ]; then herdr pane close "$BF_BUILDER_SURFACE" >/dev/null 2>&1 || true
    fi
    return 0
  fi
  if [ -n "${BF_BUILDER_SURFACE:-}" ]; then
    cmux close-surface --workspace "$BF_BUILDER_WS" --surface "$BF_BUILDER_SURFACE" >/dev/null || true
  else
    cmux close-workspace --workspace "$BF_BUILDER_WS" >/dev/null || true
  fi
}

# --- sidebar groups ("folders") -------------------------------------------------------
# Every builder of a repo lives in one collapsible sidebar group named "🔨 <repo> builders".
bf_group_name() { echo "🔨 $(basename "$(bf_primary_root)") builders"; }

# Print the workspace_group:N ref for a group name, or nothing.
bf_find_group() { # name
  cmux workspace-group list --json 2>/dev/null | jq -r --arg n "$1" '.groups[] | select(.name==$n) | .ref' | head -1
}

# Member count of a group ref (0 if the group is gone).
bf_group_members() { # group-ref
  cmux workspace-group list --json 2>/dev/null | jq -r --arg r "$1" '.groups[] | select(.ref==$r) | .member_count' | head -1
}

# Put a builder into the repo's builders group, creating the group on first use FROM the
# orchestrator's workspace. cmux gives every group its own empty anchor terminal, which is the
# folder header; the orchestrator is then the first child under it and each builder is appended
# after, so the session the human talks to is always the top item inside the folder.
# Prints the group ref.
bf_group_join() { # builder-ws orchestrator-ws
  local b=$1 o=$2 name g members
  name=$(bf_group_name); g=$(bf_find_group "$name")
  if [ -z "$g" ]; then
    cmux workspace-group create --name "$name" --from "$o" >/dev/null || return 1
    g=$(bf_find_group "$name"); [ -n "$g" ] || return 1
    cmux workspace-group pin "$g" >/dev/null 2>&1 || true
    cmux workspace-group set-icon "$g" --symbol hammer >/dev/null 2>&1 || true
    cmux workspace-group set-color "$g" --hex "#8fbcbb" >/dev/null 2>&1 || true
  else
    members=$(cmux workspace-group list --json | jq -r --arg r "$g" '.groups[] | select(.ref==$r) | .member_workspace_refs[]')
    echo "$members" | grep -qx "$o" || cmux workspace-group add --group "$g" --workspace "$o" >/dev/null || true
  fi
  cmux workspace-group add --group "$g" --workspace "$b" >/dev/null || return 1
  echo "$g"
}

# Tidy the builders group after a builder leaves. While the orchestrator is still a member the
# folder stays (it is the orchestrator's home); if only the empty header anchor is left, the
# group and that terminal go.
bf_group_drop_if_empty() { # group-ref orchestrator-ws
  [ -n "$1" ] || return 0
  local members n
  members=$(cmux workspace-group list --json 2>/dev/null | jq -r --arg r "$1" '.groups[] | select(.ref==$r) | .member_workspace_refs[]')
  [ -n "$members" ] || return 0
  if [ -n "${2:-}" ] && echo "$members" | grep -qx "$2"; then echo "group $1 kept: orchestrator $2 is in it"; return 0; fi
  n=$(echo "$members" | wc -l | tr -d ' ')
  [ "$n" -le 1 ] && cmux workspace-group delete "$1" --close-workspaces >/dev/null 2>&1 && echo "dropped empty group $1"
  return 0
}

# --- launch drift ------------------------------------------------------------------------
# A builder can be RUNNING with flags and a route other than the ones it was spawned with.
# herdr's session restore types a bare `claude --resume <id>` into a fresh shell, and that
# shell has none of the pane env spawn.sh set, so cg.sh re-applies the Kimi sticky: on
# 2026-11-20 both of baba's builders came back from a MacBook restart as k3.1-pro on /kimi,
# without --model or bypass, and nothing noticed for ~40 minutes. spawn.sh checks the route
# once at spawn; these let the watchdog check it on every poll.
bf_is_claude_model() { [[ "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" =~ claude|opus|sonnet|haiku|fable ]]; }

bf_builder_pid() { # worktree -> pid of the claude whose cwd is that worktree
  local p
  for p in $(pgrep -f -- '^claude( |$)' 2>/dev/null); do
    [ "$(lsof -a -p "$p" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')" = "$1" ] && { echo "$p"; return 0; }
  done
  return 1
}

bf_proc_tokens() { ps eww -o command= -p "$1" 2>/dev/null | tr ' ' '\n'; } # pid -> argv then env, one per line

# No tokens (the process exited between pgrep and ps) is not drift. CG_KIMI_* alone is not either:
# hive claudes on the Claude route carry CG_KIMI_PINNED, and it only bites through the model
# variables and the base URL, which are what this checks.
bf_launch_drift() { # model mode < bf_proc_tokens output -> one line per drift, nothing when it matches
  local want=$1 mode=$2 tok prev="" model="" yolo=0 pmode="" k v n=0
  local envs=""
  while IFS= read -r tok; do
    [ -n "$tok" ] && n=$((n + 1))
    case "$prev" in --model) model=$tok ;; --permission-mode) pmode=$tok ;; esac
    case "$tok" in
      --dangerously-skip-permissions) yolo=1 ;;
      --model=*) model=${tok#--model=} ;;
      --permission-mode=*) pmode=${tok#--permission-mode=} ;;
      ANTHROPIC_BASE_URL=*|ANTHROPIC_MODEL=*|ANTHROPIC_SMALL_FAST_MODEL=*|ANTHROPIC_DEFAULT_*_MODEL=*|CLAUDE_CODE_SUBAGENT_MODEL=*)
        envs="$envs$tok"$'\n' ;;
    esac
    prev=$tok
  done
  [ "$n" -gt 0 ] || return 0
  [ -n "$want" ] && [ "$model" != "$want" ] && echo "model expected $want, running ${model:-default}"
  if [ "$mode" = yolo ]; then [ "$yolo" = 1 ] || echo "bypass expected on, missing"
  elif [ -n "$mode" ] && [ "$pmode" != "$mode" ]; then echo "permission-mode expected $mode, running ${pmode:-default}"; fi
  bf_is_claude_model "${want:-opus}" || return 0
  while IFS= read -r tok; do
    [ -n "$tok" ] || continue
    k=${tok%%=*}; v=${tok#*=}
    case "$k" in
      ANTHROPIC_BASE_URL) [[ "$v" =~ /kimi/?$ ]] && echo "gateway expected a Claude pool, running $v" ;;
      *) [ -n "$v" ] && ! bf_is_claude_model "$v" && echo "env $k=$v" ;;
    esac
  done <<< "$envs"
  return 0
}
