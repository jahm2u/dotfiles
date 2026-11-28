#!/usr/bin/env bash
# pr-watch.test.sh: replays pr-watch-runs.fixture.json through pr-watch.sh --no-review with a stub
# gh on PATH. The fixture is byte-identical to jahm2u/BabaFlow scripts/pr-watch-runs.fixture.json;
# both tests pin its sha256, so the two watchers are held to one verdict per state (BabaFlow#4746).
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
FIXTURE="$HERE/pr-watch-runs.fixture.json"
WATCH="${PR_WATCH_SH:-$HERE/pr-watch.sh}"
FIXTURE_SHA256=5b7dd3e77ee87022f75041b49e7986e599623d847456212c2837078c7655d7be

got_sha=$(shasum -a 256 "$FIXTURE" | cut -d' ' -f1)
if [ "$got_sha" != "$FIXTURE_SHA256" ]; then
  echo "FAIL fixture sha256 $got_sha != pinned $FIXTURE_SHA256 (update both repos together)"; exit 1
fi

TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
  "pr view") [ -f "$CASE_DIR/pr.json" ] || { echo 'Post "https://api.github.com/graphql": unexpected EOF' >&2; exit 1; }; cat "$CASE_DIR/pr.json";;
  "pr checks") cat "$CASE_DIR/checks.json";;
  api*) case "$2 $3" in "repos/{owner}/{repo}/actions/runs?head_sha="*" --jq") cat "$CASE_DIR/runs.json";; *) echo "stub gh: unexpected $*" >&2; exit 9;; esac;;
  *) echo "stub gh: unexpected $*" >&2; exit 9;;
esac
GH
chmod +x "$TMP/bin/gh"

count=$(python3 - "$FIXTURE" "$TMP" <<'PY'
import json, os, sys
fx = json.load(open(sys.argv[1])); out = sys.argv[2]
def bucket(c):
    if c.get("status") != "COMPLETED": return "pending"
    k = c.get("conclusion")
    if k == "SUCCESS": return "pass"
    if k in ("SKIPPED", "NEUTRAL"): return "skipping"
    if k == "CANCELLED": return "cancel"
    return "fail"
for i, c in enumerate(fx["cases"]):
    d = os.path.join(out, f"case{i}"); os.makedirs(d)
    base = {"rollup": [], "runs": []} if c.get("withoutBase") else fx["base"]
    rollup = base["rollup"] + (fx["ciJobs"][c["jobs"]] if c["jobs"] else [])
    runs = base["runs"] + [{**fx["ciRun"], **r} for r in c["ciRuns"]]
    json.dump({"headRefOid": fx["head"], "author": {"login": "jeff"}, "mergeable": "MERGEABLE",
               "state": "OPEN", "reviews": [], "statusCheckRollup": rollup}, open(f"{d}/pr.json", "w"))
    json.dump([{"name": r["name"], "bucket": bucket(r), "workflow": r.get("workflowName", "")} for r in rollup], open(f"{d}/checks.json", "w"))
    json.dump({"total_count": len(runs), "workflow_runs": runs}, open(f"{d}/runs.json", "w"))
    open(f"{d}/name", "w").write(c["name"]); open(f"{d}/expect", "w").write(c["expect"])
print(len(fx["cases"]))
PY
)
if [ "$count" -eq 0 ]; then echo "FAIL fixture has no cases"; exit 1; fi
REQUIRED=$(python3 -c 'import json, sys; print(json.load(open(sys.argv[1]))["required"]["workflow"])' "$FIXTURE")
if [ -z "$REQUIRED" ]; then echo "FAIL fixture names no required workflow"; exit 1; fi

# The fixture cases judge CI state only: switch the local-head comparison off for them.
export PR_WATCH_LOCAL_HEAD= PR_WATCH_LOCAL_BRANCH=
pass=0 fail=0
for ((i = 0; i < count; i++)); do
  d="$TMP/case$i"; expect=$(cat "$d/expect")
  set +e; out=$(CASE_DIR=$d PATH="$TMP/bin:$PATH" bash "$WATCH" 4743 --no-review --require-workflow "$REQUIRED" 2>&1); rc=$?; set -e
  last=$(printf '%s\n' "$out" | tail -1)
  case "$expect" in
    CONVERGED) want_rc=0 want_re='^CONVERGED';;
    WAITING) want_rc=2 want_re='^WAITING';;
    CI_FAILED) want_rc=1 want_re='^NOT-CONVERGED failing checks'
  esac
  if [ "$rc" -eq "$want_rc" ] && printf '%s' "$last" | grep -Eq "$want_re"; then
    pass=$((pass + 1)); echo "ok   $(cat "$d/name") -> $expect"
  else
    fail=$((fail + 1)); echo "FAIL $(cat "$d/name") -> want $expect, got rc=$rc: $last"
  fi
done
# Guard runs alone on the head (BabaFlow#5640): the WAITING line names the required workflow, the env
# var is the same switch as the flag, and with neither the watcher requires nothing (repo-agnostic).
gd=""; for ((i = 0; i < count; i++)); do [ -f "$TMP/case$i/name" ] && grep -q 'no CI/CD Pipeline run at all' "$TMP/case$i/name" && { gd="$TMP/case$i"; break; }; done
if [ -z "$gd" ]; then echo "FAIL no guard-only fixture case"; exit 1; fi
set +e; out=$(CASE_DIR=$gd PATH="$TMP/bin:$PATH" bash "$WATCH" 4743 --no-review --require-workflow "$REQUIRED" 2>&1); rc=$?; set -e
last=$(printf '%s\n' "$out" | tail -1); count=$((count + 1))
if [ "$rc" -eq 2 ] && [ "$last" = "WAITING required workflow has not run on the head: $REQUIRED" ]; then
  pass=$((pass + 1)); echo "ok   guard runs alone, --require-workflow names the missing workflow -> WAITING"
else
  fail=$((fail + 1)); echo "FAIL guard runs alone, --require-workflow -> want WAITING naming $REQUIRED, got rc=$rc: $last"
fi
set +e; out=$(CASE_DIR=$gd PR_WATCH_REQUIRE_WORKFLOWS="Some other workflow,$REQUIRED" PATH="$TMP/bin:$PATH" bash "$WATCH" 4743 --no-review 2>&1); rc=$?; set -e
last=$(printf '%s\n' "$out" | tail -1); count=$((count + 1))
if [ "$rc" -eq 2 ] && [ "$last" = "WAITING required workflow has not run on the head: Some other workflow, $REQUIRED" ]; then
  pass=$((pass + 1)); echo "ok   guard runs alone, PR_WATCH_REQUIRE_WORKFLOWS names both missing workflows -> WAITING"
else
  fail=$((fail + 1)); echo "FAIL guard runs alone, PR_WATCH_REQUIRE_WORKFLOWS -> want WAITING naming both, got rc=$rc: $last"
fi
set +e; out=$(CASE_DIR=$gd PATH="$TMP/bin:$PATH" bash "$WATCH" 4743 --no-review 2>&1); rc=$?; set -e
last=$(printf '%s\n' "$out" | tail -1); count=$((count + 1))
if [ "$rc" -eq 0 ] && printf '%s' "$last" | grep -q '^CONVERGED'; then
  pass=$((pass + 1)); echo "ok   no required workflow configured: guard runs alone converge (default none)"
else
  fail=$((fail + 1)); echo "FAIL no required workflow configured -> want CONVERGED, got rc=$rc: $last"
fi

d="$TMP/no-checks"; mkdir -p "$d"
printf '%s' '{"headRefOid":"abc","author":{"login":"jeff"},"mergeable":"MERGEABLE","state":"OPEN","reviews":[],"statusCheckRollup":[]}' > "$d/pr.json"
printf '[]' > "$d/checks.json"; printf '{"total_count":0,"workflow_runs":[]}' > "$d/runs.json"
set +e; out=$(CASE_DIR=$d PATH="$TMP/bin:$PATH" bash "$WATCH" 4743 --no-review 2>&1); rc=$?; set -e
last=$(printf '%s\n' "$out" | tail -1); count=$((count + 1))
if [ "$rc" -eq 2 ] && [ "$last" = "WAITING no checks registered on the head yet" ]; then
  pass=$((pass + 1)); echo "ok   no check and no run registered on the head (#877) -> WAITING"
else
  fail=$((fail + 1)); echo "FAIL no check and no run registered on the head (#877) -> want WAITING, got rc=$rc: $last"
fi

# A green, finished stale head while the pushed head is local (#966, 2026-10-30) -> WAITING.
d="$TMP/stale-head"; mkdir -p "$d"
printf '%s' '{"headRefOid":"aaaa1111","headRefName":"fix/x","author":{"login":"jeff"},"mergeable":"MERGEABLE","state":"OPEN","reviews":[],"statusCheckRollup":[{"__typename":"CheckRun","name":"test","status":"COMPLETED","conclusion":"SUCCESS"}]}' > "$d/pr.json"
printf '%s' '[{"name":"test","bucket":"pass"}]' > "$d/checks.json"; printf '{"total_count":0,"workflow_runs":[]}' > "$d/runs.json"
set +e; out=$(CASE_DIR=$d PR_WATCH_LOCAL_HEAD=bbbb2222 PR_WATCH_LOCAL_BRANCH=fix/x PATH="$TMP/bin:$PATH" bash "$WATCH" 966 --no-review 2>&1); rc=$?; set -e
last=$(printf '%s\n' "$out" | tail -1); count=$((count + 1))
if [ "$rc" -eq 2 ] && printf '%s' "$last" | grep -q '^WAITING PR head aaaa1111 is not the local HEAD bbbb2222'; then
  pass=$((pass + 1)); echo "ok   PR head lags the local pushed head (#966) -> WAITING"
else
  fail=$((fail + 1)); echo "FAIL PR head lags the local pushed head (#966) -> want WAITING, got rc=$rc: $last"
fi
# Same state from another branch's checkout: no comparison, so the finished checks converge.
set +e; out=$(CASE_DIR=$d PR_WATCH_LOCAL_HEAD=bbbb2222 PR_WATCH_LOCAL_BRANCH=main PATH="$TMP/bin:$PATH" bash "$WATCH" 966 --no-review 2>&1); rc=$?; set -e
last=$(printf '%s\n' "$out" | tail -1); count=$((count + 1))
if [ "$rc" -eq 0 ] && printf '%s' "$last" | grep -q '^CONVERGED'; then
  pass=$((pass + 1)); echo "ok   other branch's checkout does not compare heads -> CONVERGED"
else
  fail=$((fail + 1)); echo "FAIL other branch's checkout -> want CONVERGED, got rc=$rc: $last"
fi
# gh pr checks empty while the rollup has finished entries: a lagging read, never a pass.
d="$TMP/empty-checks"; mkdir -p "$d"
cp "$TMP/stale-head/pr.json" "$d/pr.json"; printf '[]' > "$d/checks.json"; printf '{"total_count":0,"workflow_runs":[]}' > "$d/runs.json"
set +e; out=$(CASE_DIR=$d PATH="$TMP/bin:$PATH" bash "$WATCH" 966 --no-review 2>&1); rc=$?; set -e
last=$(printf '%s\n' "$out" | tail -1); count=$((count + 1))
if [ "$rc" -eq 2 ] && [ "$last" = "WAITING gh pr checks lists no checks for the head yet" ]; then
  pass=$((pass + 1)); echo "ok   gh pr checks empty, rollup finished -> WAITING"
else
  fail=$((fail + 1)); echo "FAIL gh pr checks empty, rollup finished -> want WAITING, got rc=$rc: $last"
fi

# gh pr view fails with an empty body (GraphQL "unexpected EOF", 2026-11-01): a transient read,
# so WAITING (rc 2, --wait retries), never a JSON traceback that ends the wait with no verdict.
d="$TMP/gh-eof"; mkdir -p "$d"
printf '[]' > "$d/checks.json"; printf '{"total_count":0,"workflow_runs":[]}' > "$d/runs.json"
set +e; out=$(CASE_DIR=$d PATH="$TMP/bin:$PATH" bash "$WATCH" 1022 --no-review 2>&1); rc=$?; set -e
last=$(printf '%s\n' "$out" | tail -1); count=$((count + 1))
if [ "$rc" -eq 2 ] && printf '%s' "$last" | grep -q '^WAITING could not read PR #1022'; then
  pass=$((pass + 1)); echo "ok   gh pr view fails with an empty body -> WAITING"
else
  fail=$((fail + 1)); echo "FAIL gh pr view fails with an empty body -> want WAITING, got rc=$rc: $last"
fi

# The reviewer's login differs by API: `gh pr view --json reviews` (GraphQL) says
# `coderady-reviewer`, REST says `coderady-reviewer[bot]`. A --reviewer given in either
# form must match the other, or the watch reports "no review yet" over a posted review
# (ajudaduda PR 1376, 2026-11-14: a CHANGES_REQUESTED review sat unseen for 50 minutes).
rv=""; for ((i = 0; i < count; i++)); do [ -f "$TMP/case$i/expect" ] && [ "$(cat "$TMP/case$i/expect")" = CONVERGED ] && { rv="$TMP/case$i"; break; }; done
if [ -z "$rv" ]; then echo "FAIL no CONVERGED fixture case to build the reviewer cases from"; exit 1; fi
rd="$TMP/reviewer"; cp -R "$rv" "$rd"
python3 - "$rd/pr.json" <<'PY'
import json, sys
p = sys.argv[1]; d = json.load(open(p))
d["reviews"] = [{"author": {"login": "coderady-reviewer"}, "commit": {"oid": d["headRefOid"]},
                 "state": "COMMENTED", "body": "`critical=0` `high=0` `medium=1` `low=2`"}]
json.dump(d, open(p, "w"))
PY
for form in 'coderady-reviewer[bot]' 'coderady-reviewer'; do
  set +e; out=$(CASE_DIR=$rd PATH="$TMP/bin:$PATH" bash "$WATCH" 1376 --reviewer "$form" 2>&1); rc=$?; set -e
  last=$(printf '%s\n' "$out" | tail -1); count=$((count + 1))
  if [ "$rc" -eq 0 ] && printf '%s' "$last" | grep -q '^CONVERGED'; then
    pass=$((pass + 1)); echo "ok   --reviewer '$form' matches the GraphQL login -> CONVERGED"
  else
    fail=$((fail + 1)); echo "FAIL --reviewer '$form' vs login coderady-reviewer -> want CONVERGED, got rc=$rc: $last"
  fi
done
# A --reviewer that matches nobody is a visible miss: the logins that did review are printed.
set +e; out=$(CASE_DIR=$rd PATH="$TMP/bin:$PATH" bash "$WATCH" 1376 --reviewer 'someone-else' 2>&1); rc=$?; set -e
last=$(printf '%s\n' "$out" | tail -1); count=$((count + 1))
if [ "$rc" -eq 2 ] && printf '%s' "$last" | grep -q '^WAITING' && printf '%s' "$out" | grep -q 'reviews seen from: coderady-reviewer'; then
  pass=$((pass + 1)); echo "ok   --reviewer matching nobody -> WAITING and names the logins seen"
else
  fail=$((fail + 1)); echo "FAIL --reviewer matching nobody -> want WAITING naming coderady-reviewer, got rc=$rc: $(printf '%s' "$out" | tail -3 | tr '\n' '|')"
fi

echo "$pass passed, $fail failed, $count cases"
[ "$fail" -eq 0 ] && [ "$pass" -eq "$count" ]
