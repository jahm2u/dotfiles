#!/usr/bin/env bash
# pr-watch.sh <N> [--wait] [--timeout-min M] [--reviewer LOGIN] [--require-workflow NAME]...
#
# Repo-agnostic convergence check for the builder's review loop (BabaFlow keeps its own
# scripts/pr-watch.js, which imports BabaFlow's reviewer service; use that one there).
#
# A PR is CONVERGED for its CURRENT head when all three hold:
#   1. every check on the head is green (pass or skipping; none pending, none failing), and
#      every run for the head sha has finished, and the latest run of each workflow (per workflow and event) is judged (a cancelled run never outranks a non-cancelled one; BabaFlow#4764, #5621):
#      a run queued with no jobs yet is pending, a finished one with no jobs that did not
#      succeed is failing, a finished one with jobs is decided by its jobs (jahm2u/BabaFlow#4746).
#      "Performance budget" is advisory, as in BabaFlow's pr-watch.js; both share one fixture. So is
#      every job and run of the "Performance budget" workflow, whatever it concluded (BabaFlow#5640).
#      Each --require-workflow NAME (repeatable; or PR_WATCH_REQUIRE_WORKFLOWS="A,B") must have a
#      check that concluded SUCCESS on the head, or it is WAITING: guard workflows alone are not
#      green (BabaFlow#5640). Default none, so other repos are unaffected; BabaFlow's is "CI/CD Pipeline".
#   2. the newest review from the reviewer bot is ON the head commit and reports
#      critical=0 and high=0 (the fleet panel's "critical=N high=N medium=N low=N" line)
#   3. GitHub does not report the PR as CONFLICTING
# Medium/low findings do not block; they are printed so the builder dispositions them.
#
# Reviewer: newest review whose author matches --reviewer, else $PR_WATCH_REVIEWER, else any
# author ending in "-reviewer" or "[bot]" that is not the PR author.
# Output: one status block; last line is CONVERGED, NOT-CONVERGED <why> or WAITING <why>.
# --no-review (or PR_WATCH_NO_REVIEW=1): skip gate 2; CI green + no conflict converges. Jeff,
# 2026-10-19: Codex reviews locally are the review; don't wait on the GitHub review bot.
# Exit: 0 converged, 1 not converged, 2 still waiting (only without --wait, or on timeout).
set -euo pipefail
N=${1:?usage: pr-watch.sh <N> [--wait] [--timeout-min M] [--reviewer LOGIN]}; shift
WAIT=0 TIMEOUT_MIN=60 REVIEWER=${PR_WATCH_REVIEWER:-} REQUIRE_WORKFLOWS=${PR_WATCH_REQUIRE_WORKFLOWS:-}
while [ $# -gt 0 ]; do case "$1" in
  --wait) WAIT=1; shift;;
  --timeout-min) TIMEOUT_MIN=$2; shift 2;;
  --reviewer) REVIEWER=$2; shift 2;;
  --no-review) NO_REVIEW=1; shift;;
  --require-workflow) [ -n "${2:-}" ] || { echo "--require-workflow needs a workflow name" >&2; exit 64; }
    REQUIRE_WORKFLOWS="${REQUIRE_WORKFLOWS:+$REQUIRE_WORKFLOWS,}$2"; shift 2;;
  *) echo "unknown arg $1" >&2; exit 64;;
esac; done

check_once() {
  local pr checks head runs
  pr=$(gh pr view "$N" --json headRefOid,headRefName,author,mergeable,state,reviews,statusCheckRollup) && [ -n "$pr" ] \
    || { echo "WAITING could not read PR #$N (gh pr view failed or returned nothing)"; return 2; }
  checks=$(gh pr checks "$N" --json name,bucket,workflow 2>/dev/null || echo '[]')
  head=$(PR_JSON=$pr python3 -c 'import json, os; print(json.loads(os.environ["PR_JSON"])["headRefOid"])' 2>/dev/null) && [ -n "$head" ] \
    || { echo "WAITING could not read PR #$N (gh pr view returned no head sha)"; return 2; }
  runs=$(gh api "repos/{owner}/{repo}/actions/runs?head_sha=$head&per_page=100" \
    --jq '{total_count, workflow_runs: [.workflow_runs[] | {id, workflow_id, event, name, status, conclusion, run_attempt}]}') \
    || { echo "WAITING could not read the workflow runs for $head"; return 2; }
  local lhead lbranch
  lhead=${PR_WATCH_LOCAL_HEAD-$(git rev-parse HEAD 2>/dev/null || true)}
  lbranch=${PR_WATCH_LOCAL_BRANCH-$(git branch --show-current 2>/dev/null || true)}
  LOCAL_HEAD=$lhead LOCAL_BRANCH=$lbranch PR_JSON=$pr CHECKS_JSON=$checks RUNS_JSON=$runs REVIEWER=$REVIEWER REQUIRE_WORKFLOWS=$REQUIRE_WORKFLOWS NO_REVIEW=${NO_REVIEW:-${PR_WATCH_NO_REVIEW:-}} python3 - <<'PY'
import json, os, re, sys
pr = json.loads(os.environ["PR_JSON"]); checks = json.loads(os.environ["CHECKS_JSON"] or "[]")
head = pr["headRefOid"]; author = (pr.get("author") or {}).get("login", "")
want = os.environ.get("REVIEWER", "").strip().lower()
print(f"PR #{os.environ.get('N','')} head {head[:8]} state={pr.get('state')} mergeable={pr.get('mergeable')}")
if pr.get("state") != "OPEN":
    print(f"NOT-CONVERGED pr is {pr.get('state')}"); sys.exit(1)
# Right after a push GitHub can still report the previous head, whose checks are all finished;
# judging it printed CONVERGED for 842d4819d's PR while its runs sat queued (#966, 2026-10-30).
# Compare only from the PR's own branch, so a watcher run elsewhere cannot wait forever.
lh, lb = os.environ.get("LOCAL_HEAD", ""), os.environ.get("LOCAL_BRANCH", "")
if lh and lb and lb == pr.get("headRefName") and lh != head:
    print(f"WAITING PR head {head[:8]} is not the local HEAD {lh[:8]}: push not seen yet, or unpushed commits"); sys.exit(2)

ADVISORY = {"Performance budget"}
ADVISORY_WORKFLOWS = {"Performance budget"}
def is_advisory(name, workflow): return name in ADVISORY or (workflow or "") in ADVISORY_WORKFLOWS
pending = [c["name"] for c in checks if c.get("bucket") == "pending" and not is_advisory(c["name"], c.get("workflow"))]
# gh pr checks can omit runs still QUEUED behind the runner backlog (#535 merged with its gate
# unrun, 2026-10-19). The rollup lists them, so anything there without a conclusion is pending too.
for r in pr.get("statusCheckRollup") or []:
    name = r.get("name") or r.get("context") or "?"
    unfinished = (r.get("__typename") == "StatusContext" and r.get("state") in ("PENDING", "EXPECTED")) or \
                 (r.get("__typename") != "StatusContext" and r.get("status") != "COMPLETED")
    if unfinished and not is_advisory(name, r.get("workflowName")) and name not in pending: pending.append(name)
advisory = [c["name"] for c in checks if c.get("bucket") in ("fail", "cancel") and is_advisory(c["name"], c.get("workflow"))]
failing = [c["name"] for c in checks if c.get("bucket") in ("fail", "cancel") and not is_advisory(c["name"], c.get("workflow"))]
required = [w.strip() for w in os.environ.get("REQUIRE_WORKFLOWS", "").split(",") if w.strip()]
ran = {r.get("workflowName") for r in pr.get("statusCheckRollup") or [] if r.get("conclusion") == "SUCCESS"}
missing = [w for w in required if w not in ran]

runs_doc = json.loads(os.environ["RUNS_JSON"] or "{}")
all_runs = runs_doc.get("workflow_runs")
if not isinstance(all_runs, list):
    print("WAITING workflow_runs missing from the actions/runs response"); sys.exit(2)
if int(runs_doc.get("total_count") or 0) > len(all_runs):
    print(f"WAITING {runs_doc.get('total_count')} workflow runs on the head, only {len(all_runs)} read: refusing a partial list"); sys.exit(2)
latest = {}
for r in all_runs:
    k = (r.get("workflow_id"), r.get("event"))
    if k not in latest: latest[k] = r; continue
    cancelled, prev_cancelled = ((x.get("conclusion") or "").lower() == "cancelled" for x in (r, latest[k]))
    if (prev_cancelled and not cancelled) or (cancelled == prev_cancelled and int(r.get("id") or 0) > int(latest[k].get("id") or 0)): latest[k] = r
with_jobs = set()
for r in pr.get("statusCheckRollup") or []:
    m = re.search(r"/actions/runs/(\d+)(?:/|$)", r.get("detailsUrl") or "")
    if m: with_jobs.add(m.group(1))
# Every unfinished run is pending, not only the latest: a no-op run for a label the check does not
# read completes in seconds and outranks the real run still queued behind it (BabaFlow#5621).
for r in all_runs:
    name = f"{r.get('name')} (run)"
    if (r.get("status") or "").lower() != "completed" and r.get("name") not in ADVISORY_WORKFLOWS and name not in pending: pending.append(name)
for r in latest.values():
    if (r.get("status") or "").lower() == "completed" and str(r.get("id")) not in with_jobs and (r.get("conclusion") or "").lower() not in ("success", "neutral", "skipped"):
        (advisory if r.get("name") in ADVISORY_WORKFLOWS else failing).append(f"{r.get('name')} (run)")

print(f"  checks: {len(checks)} total, {len(pending)} pending, {len(failing)} failing; runs: {len(latest)} latest")
for n in failing: print(f"    failing: {n}")
for n in advisory: print(f"    advisory failing (does not block): {n}")
for n in missing: print(f"    required workflow with no green check on the head: {n}")

def is_reviewer(login):
    l = (login or "").lower()
    # GraphQL (`gh pr view`) says `name`, REST says `name[bot]`: either form of --reviewer matches both.
    if want: return l.removesuffix("[bot]") == want.removesuffix("[bot]")
    return l != author.lower() and (l.endswith("-reviewer") or l.endswith("[bot]"))
revs = [r for r in pr.get("reviews", []) if is_reviewer((r.get("author") or {}).get("login"))]
latest = revs[-1] if revs else None
counts = None
if latest:
    on = (latest.get("commit") or {}).get("oid", "")
    m = {k: re.search(rf"{k}=(\d+)", latest.get("body") or "") for k in ("critical", "high", "medium", "low")}
    if all(m.values()): counts = {k: int(v.group(1)) for k, v in m.items()}
    print(f"  review: {(latest.get('author') or {}).get('login')} on {on[:8]}"
          + (f" critical={counts['critical']} high={counts['high']} medium={counts['medium']} low={counts['low']}" if counts else " (no severity line; read the body)"))
else:
    on = ""; print("  review: none yet from the reviewer")
    seen = sorted({((r.get("author") or {}).get("login") or "?") for r in pr.get("reviews", [])})
    # A --reviewer that matches nobody while others reviewed is a miss to see, not "none yet".
    if want and seen: print(f"  reviews seen from: {', '.join(seen)} (none matches --reviewer {want})")

if failing: print("NOT-CONVERGED failing checks: " + ", ".join(failing)); sys.exit(1)
if pr.get("mergeable") == "CONFLICTING": print("NOT-CONVERGED merge conflict with the base: merge origin/main"); sys.exit(1)
if pending: print("WAITING checks pending: " + ", ".join(pending)); sys.exit(2)
if missing: print("WAITING required workflow has not run on the head: " + ", ".join(missing)); sys.exit(2)
# Zero checks right after a push means none has registered yet, not that all passed (#877, 2026-10-27).
if not checks and not (pr.get("statusCheckRollup") or []): print("WAITING no checks registered on the head yet"); sys.exit(2)
# gh pr checks returning nothing while the rollup has entries is a lagging read, never a pass.
if not checks: print("WAITING gh pr checks lists no checks for the head yet"); sys.exit(2)
if os.environ.get("NO_REVIEW"): print("CONVERGED (review bot skipped: --no-review)"); sys.exit(0)
if not latest or on != head: print("WAITING no review on the current head yet"); sys.exit(2)
if counts is None: print("NOT-CONVERGED review on head has no severity line: read it and decide"); sys.exit(1)
if counts["critical"] or counts["high"]:
    print(f"NOT-CONVERGED blocking findings: critical={counts['critical']} high={counts['high']}"); sys.exit(1)
print("CONVERGED"); sys.exit(0)
PY
}

export N
deadline=$(( $(date +%s) + TIMEOUT_MIN * 60 ))
while :; do
  set +e; out=$(check_once 2>&1); rc=$?; set -e
  if [ $rc -ne 2 ] || [ $WAIT -eq 0 ]; then echo "$out"; exit $rc; fi
  if [ "$(date +%s)" -ge "$deadline" ]; then echo "$out"; echo "(timed out after ${TIMEOUT_MIN} min)"; exit 2; fi
  sleep 30
done
