#!/usr/bin/env bash
# suite-load-guard.test.sh: the hook against fixed load and process readings. Prints counts; exits 1 on any failure.
set -u
H="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/suite-load-guard.py"
pass=0; fail=0
run() { # run <load> <running> <command> -> hook stdout
  printf '%s' "$(python3 -c 'import json,sys; print(json.dumps({"tool_name":"Bash","tool_input":{"command":sys.argv[1]}}))' "$3")" \
    | SUITE_GUARD_LOAD="$1" SUITE_GUARD_RUNNING="$2" python3 "$H"
}
check() { # check <name> deny|allow <load> <running> <command>
  out=$(run "$3" "$4" "$5")
  if [ "$2" = deny ]; then [[ "$out" == *'"permissionDecision": "deny"'* ]]; else [ -z "$out" ]; fi \
    && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: $1 (wanted $2, got: ${out:0:120})"; }
}
# overloaded: every full-suite shape is refused
check "npm test, load 30"               deny  30 "" "npm test"
check "npm run test:core, load 30"      deny  30 "" "cd /x && npm run test:core"
check "rtk + env prefix"                deny  30 "" "CI=1 rtk npm test 2>&1 | tail -20"
check "test-changed"                    deny  30 "" "bash scripts/test-changed.sh"
check "bare npx mocha"                  deny  30 "" "npx mocha --reporter dot"
check "bare jest via .bin"              deny  30 "" "./node_modules/.bin/jest --coverage"
check "pnpm test"                       deny  30 "" "pnpm test"
# calm machine, nothing running: allowed
check "npm test, load 3"                allow 3  "" "npm test"
check "test-changed, load 11.9"         allow 11.9 "" "scripts/test-changed.sh"
# calm machine but a suite is already running: refused, and it names the pid
check "second suite"                    deny  3  "pid 4242 up 03:10: node node_modules/.bin/mocha" "npm test"
out=$(run 3 "pid 4242 up 03:10: node node_modules/.bin/mocha" "npm test"); [[ "$out" == *"pid 4242"* ]] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: reason names the running suite"; }
# aimed at files, or not a test at all: never refused, even overloaded
check "mocha on one file"               allow 30 "x" "npx mocha test/unit/foo.test.js"
check "jest on a dir"                   allow 30 "x" "npx jest src/widgets/"
check "npm test -- file"                allow 30 "x" "npm test -- tests/unit/check-runs-on.test.ts"
check "git status"                      allow 30 "x" "git status"
check "grep for npm test"               allow 30 "x" "grep -rn 'npm test' docs/"
check "echo mentions mocha"             allow 30 "x" "echo run mocha later"
# quoted file arguments are still files (an agent REPL single-quotes every argument)
check "test:files, single-quoted files" allow 30 "x" "cd /w && npm run test:files -- 'scripts/a.test.js' 'src/b/c.test.js' 2>&1 | grep passing"
check "mocha, double-quoted file"       allow 30 "x" "npx mocha \"test/unit/foo.test.js\""
check "jest, quoted dir"                allow 30 "x" "npx jest 'src/widgets/'"
check "--spec=quoted file"              allow 30 "x" "npx mocha --spec='test/unit/foo.test.js'"
check "files hidden in a variable"      deny  30 "" "npm run test:files -- \$T"
check "quoted variable"                 deny  30 "" "npm run test:files -- \"\$T\""
check "quoted flag only"                deny  30 "" "npm test -- '--reporter=dot'"
check "unbalanced quote fails closed"   deny  30 "" "npm run test:files -- 'scripts/a.test.js"
# which processes count as a running suite
proc() { # proc <name> yes|no <process command line>
  got=$(python3 - "$H" "$3" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("g", sys.argv[1]); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
print("yes" if m.is_suite_process(sys.argv[2]) else "no")
PY
)
  [ "$got" = "$2" ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: $1 (wanted $2, got $got)"; }
}
proc "node running mocha"            yes "node /w/node_modules/.bin/mocha --exit test"
proc "node with a flag, jest bin"    yes "/opt/homebrew/bin/node --max-old-space-size=4096 /w/node_modules/jest/bin/jest.js --ci"
proc "runner as the program"         yes "/w/node_modules/.bin/vitest run"
proc "bash wrapper script"           yes "/bin/bash /w/node_modules/.bin/mocha"
proc "shell -c that mentions it"     no  "/bin/zsh -c source /x/snapshot.sh 2>/dev/null; /w/node_modules/.bin/mocha"
proc "grep for it"                   no  "grep -rn node_modules/.bin/mocha ."
proc "jest worker"                   no  "node /w/node_modules/jest-worker/build/workers/processChild.js"
proc "an editor on a mocha file"     no  "vim /w/node_modules/mocha/README.md"
# fail open: garbage on stdin allows and exits 0
out=$(printf 'not json' | python3 "$H" 2>/dev/null); rc=$?; [ -z "$out" ] && [ "$rc" = 0 ] && pass=$((pass+1)) || { fail=$((fail+1)); echo "FAIL: bad stdin must fail open"; }
echo "suite-load-guard: $pass passed, $fail failed"
[ "$fail" = 0 ] && [ "$pass" -ge 34 ]
