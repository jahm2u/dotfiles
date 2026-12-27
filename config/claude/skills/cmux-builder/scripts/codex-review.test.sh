#!/usr/bin/env bash
# codex-review.test.sh: runs codex-review.sh --no-tab against a throwaway repo with a stub codex
# on PATH and HOME pointed at a temp dir (so no cg/tpcg is found), and checks the exit code and
# output per case: watchman cookies are not worktree changes, a review that did not go through
# the gateway provider is no verdict, and a real tracked change warns without deciding the exit.
# The stub writes a session record like codex does, so the coverage gate is measured for real:
# under 95 % of the changed lines, a missing record and an empty diff each have their own exit.
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
REVIEW_SH="${CODEX_REVIEW_SH:-$HERE/codex-review.sh}"
LIB="$HERE/../../cmux-orchestrator/scripts/lib.sh"
[ -f "$LIB" ] || { echo "FAIL lib.sh not found at $LIB"; exit 1; }

export CODEX_REVIEW_POLL=0.2
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
mkdir -p "$TMP/bin" "$TMP/home/.claude/skills/cmux-orchestrator/scripts"
ln -s "$LIB" "$TMP/home/.claude/skills/cmux-orchestrator/scripts/lib.sh"
mkdir -p "$TMP/home/.config/claude-gateway"; echo https://gateway.invalid > "$TMP/home/.config/claude-gateway/base"
cat > "$TMP/bin/codex" <<'CODEX'
#!/usr/bin/env bash
provider=claude-gateway
case "$FAKE_MODE" in
  cookie) : > .watchman-cookie-x;;
  other-provider) provider=openai;;
  shim) provider=teamclaude;;
  tracked-clean|tracked-finding) echo changed >> README;;
esac
SID=$(uuidgen | tr A-Z a-z)
printf 'OpenAI Codex v0.160.0\n--------\nworkdir: %s\nmodel: gpt-6-astra\nprovider: %s\napproval: never\nsession id: %s\n--------\n' "$PWD" "$provider" "$SID" >&2
printf '%s\n' "${@: -1}" > "$HOME/last-prompt"
SHOWN=$(git diff origin/main...HEAD)
case "$FAKE_MODE" in
  cut|cut-finding|empty-review|odd-review) SHOWN=$(printf '%s\n' "$SHOWN" | grep -v 'late line');;
  only-late) SHOWN=$(printf '%s\n' "$SHOWN" | grep 'late line');;
  file-only) SHOWN=$(cat v.txt);;
  named-file) SHOWN=$(echo v.txt; cat v.txt);;
  half-between) SHOWN=$(printf '%s\n' "$SHOWN" | awk '/x\+\+;/&&++k>10{next} {print}');;
  second-hunk) SHOWN=$(printf '%s\n' "$SHOWN" | awk '/^@@/{k++} k!=1{print}');;
  first-hunk) SHOWN=$(printf '%s\n' "$SHOWN" | awk '/^@@/&&++k==2{exit} {print}');;
  src-only) SHOWN=$(git diff origin/main...HEAD -- src/a.js);;
  one-of-two) SHOWN=$(git diff origin/main...HEAD -- one.js);;
  top-only) SHOWN=$(printf '%s\n' "$SHOWN" | awk '{print} /longEnough/{n=1} n&&++k==3{exit}');;
  ends-only) SHOWN=$(printf '%s\n' "$SHOWN" | awk '/x\+\+;/&&++k>2&&k<19{next} {print}');;
  long-only) SHOWN=$(printf '%s\n' "$SHOWN" | grep -v 'x++;');;
  no-tests) SHOWN=$(printf '%s\n' "$SHOWN" | grep -v 'expect line');;
esac
# The transcript shows everything, as the real one does when the record holds a cut output.
git diff origin/main...HEAD >&2
if [ "$FAKE_MODE" != no-record ]; then
  D="$HOME/.codex/sessions/2026/01/01"; mkdir -p "$D"
  SHOWN="$SHOWN" SID="$SID" python3 -c '
import json, os
print(json.dumps({"type": "session_meta", "payload": {"id": "sub", "parent_thread_id": os.environ["SID"]}}))
print(json.dumps({"type": "response_item", "payload": {"type": "custom_tool_call_output", "output": json.dumps({"output": os.environ["SHOWN"], "exit_code": 0}) if os.environ["FAKE_MODE"] == "wrapped" else os.environ["SHOWN"]}}))' > "$D/rollout-$SID.jsonl"
fi
case "$FAKE_MODE" in
  empty-review) :;;
  odd-review) echo 'Review comment: [P1] the loop skips the last item';;
  tracked-finding|cut-finding) printf 'Full review comments:\n\n- [P1] Off by one -- %s/README:1-1\n  The loop skips the last item.\n' "$PWD";;
  *) echo 'The change is small and correct; nothing to flag.';;
esac
CODEX
chmod +x "$TMP/bin/codex"
printf '#!/usr/bin/env bash\nexit 1\n' > "$TMP/bin/pgrep"; chmod +x "$TMP/bin/pgrep"

new_repo() {
  local d="$TMP/$1"
  git init -q --bare "$d/origin.git"
  git clone -q "$d/origin.git" "$d/wt" 2>/dev/null
  git -C "$d/wt" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  git -C "$d/wt" push -q origin HEAD:main 2>/dev/null
  git -C "$d/wt" fetch -q origin
  git -C "$d/wt" checkout -q -b feature
  echo hello > "$d/wt/README"
  git -C "$d/wt" add README
  git -C "$d/wt" -c user.email=t@t -c user.name=t commit -q -m change
  printf '%s' "$d/wt"
}

pass=0 fail=0 count=0
check() {
  local name=$1 mode=$2 want_rc=$3 want_re=$4 warn=$5 wt rc out
  count=$((count + 1))
  wt=$(new_repo "case$count")
  set +e
  out=$(cd "$wt" && env -u CG_ACTIVE -u CG_KEY -u CG_URL -u CG_CODEX_URL -u ANTHROPIC_BASE_URL -u ANTHROPIC_API_KEY \
        -u BF_SLUG -u BF_LEDGER -u HERDR_ENV -u TERM_PROGRAM \
        ${SHIM:+CG_ACTIVE=1 CG_KEY=fake} HOME="$TMP/home" TMPDIR="$TMP/out$count" FAKE_MODE=$mode PATH="$TMP/bin:$PATH" \
        bash "$REVIEW_SH" --no-tab --timeout 30 2>&1)
  rc=$?
  set -e
  local ok=1
  [ "$rc" -eq "$want_rc" ] || ok=0
  printf '%s\n' "$out" | grep -Eq "$want_re" || ok=0
  if [ "$warn" = yes ]; then
    printf '%s\n' "$out" | grep -q 'WARNING: codex changed the worktree' || ok=0
    printf '%s\n' "$out" | grep -q '^   M README$' || ok=0
  else
    ! printf '%s\n' "$out" | grep -q 'WARNING: codex changed the worktree' || ok=0
  fi
  if [ $ok = 1 ]; then
    pass=$((pass + 1)); echo "ok   $name -> rc=$rc"
  else
    fail=$((fail + 1)); echo "FAIL $name -> want rc=$want_rc /$want_re/ warning=$warn, got rc=$rc:"
    printf '%s\n' "$out" | tail -8 | sed 's/^/       /'
  fi
}

check "watchman cookie + clean review" cookie 0 '^== codex round 1: P0=0 P1=0 P2=0 P3=0 -> CLEAN' no
check "log names another provider" other-provider 2 'review did not reach the gateway' no
check "tracked file changed + clean review" tracked-clean 0 '^== codex round 1: .* -> CLEAN' yes
check "tracked file changed + P1 finding" tracked-finding 1 '^== codex round 1: P0=0 P1=1 P2=0 P3=0 -> 1 to address' yes
SHIM=1 check "cg.sh shim provider (teamclaude) + clean review" shim 0 '^== codex round 1: .* -> CLEAN' no

count=$((count + 1))
wt=$(new_repo "case$count"); LD="$TMP/ledgerrepo/_bmad/handoff/cmux"; mkdir -p "$LD"
printf 'BF_SLUG=cx\nBF_STATUS=review-round\n' > "$LD/cx.env"
set +e
out=$(cd "$wt" && env -u CG_ACTIVE -u CG_KEY -u CG_URL -u CG_CODEX_URL -u ANTHROPIC_BASE_URL -u ANTHROPIC_API_KEY -u HERDR_ENV -u TERM_PROGRAM \
      BF_SLUG=cx BF_LEDGER="$LD/cx.env" HOME="$TMP/home" TMPDIR="$TMP/outpin" FAKE_MODE=clean PATH="$TMP/bin:$PATH" \
      bash "$REVIEW_SH" --no-tab --timeout 30 2>&1); rc=$?
set -e
ok=1 why=""
[ "$rc" -eq 0 ] || { ok=0; why="rc=$rc"; }
[ ! -e "$wt/_bmad" ] || { ok=0; why="$why; wrote $wt/_bmad"; }
grep -q '|codex-review|round 1 started' "$LD/cx.log" 2>/dev/null || { ok=0; why="$why; no log line in BF_LEDGER's dir"; }
if [ $ok = 1 ]; then pass=$((pass + 1)); echo "ok   ledger writes pinned to BF_LEDGER's dir, none in the cwd repo"
else fail=$((fail + 1)); echo "FAIL ledger writes pinned to BF_LEDGER's dir ($why)"; printf '%s\n' "$out" | tail -4 | sed 's/^/       /'; fi

count=$((count + 1))
wt=$(new_repo "case$count")
set +e
out=$(cd "$wt" && env -u CG_ACTIVE -u CG_KEY -u CG_URL -u CG_CODEX_URL -u ANTHROPIC_BASE_URL -u ANTHROPIC_API_KEY -u HERDR_ENV -u TERM_PROGRAM \
      BF_SLUG=cy BF_LEDGER="$LD/cy.env" HOME="$TMP/home" TMPDIR="$TMP/outpin2" FAKE_MODE=clean PATH="$TMP/bin:$PATH" \
      bash "$REVIEW_SH" --no-tab --timeout 30 2>&1); rc=$?
set -e
ok=1 why=""
[ "$rc" -eq 0 ] || { ok=0; why="rc=$rc"; }
[ ! -e "$wt/_bmad" ] && [ ! -e "$LD/cy.env" ] && [ ! -e "$LD/cy.log" ] || { ok=0; why="$why; a stub ledger or log was created"; }
if [ $ok = 1 ]; then pass=$((pass + 1)); echo "ok   BF_LEDGER naming a missing file -> review runs, no stub ledger"
else fail=$((fail + 1)); echo "FAIL BF_LEDGER naming a missing file ($why)"; printf '%s\n' "$out" | tail -4 | sed 's/^/       /'; fi

mkdir -p "$TMP/home/.local/state/cmux-orchestrator" "$TMP/dup1/_bmad/handoff/cmux" "$TMP/dup2/_bmad/handoff/cmux"
printf '%s\n' "$TMP/ledgerrepo" "$TMP/dup1" "$TMP/dup2" > "$TMP/home/.local/state/cmux-orchestrator/roots"
printf 'BF_SLUG=cz\nBF_STATUS=review-round\n' > "$LD/cz.env"; printf 'BF_SLUG=cw\nBF_STATUS=review-round\n' > "$LD/cw.env"
for dd in dup1 dup2; do printf 'BF_SLUG=cd\nBF_STATUS=review-round\n' > "$TMP/$dd/_bmad/handoff/cmux/cd.env"; done
fallback() { # name slug ledger-env-or-empty check...
  local name=$1 slug=$2 led=$3 ok=1 why="" rc wt; shift 3
  count=$((count + 1)); wt=$(new_repo "case$count")
  set +e
  out=$(cd "$wt" && env -u CG_ACTIVE -u CG_KEY -u CG_URL -u CG_CODEX_URL -u ANTHROPIC_BASE_URL -u ANTHROPIC_API_KEY -u HERDR_ENV -u TERM_PROGRAM -u BF_LEDGER \
        BF_SLUG="$slug" ${led:+BF_LEDGER="$led"} HOME="$TMP/home" TMPDIR="$TMP/out$count" FAKE_MODE=clean PATH="$TMP/bin:$PATH" \
        bash "$REVIEW_SH" --no-tab --timeout 30 2>&1); rc=$?
  set -e
  [ "$rc" -eq 0 ] || { ok=0; why="rc=$rc"; }
  [ ! -e "$wt/_bmad" ] || { ok=0; why="$why; wrote $wt/_bmad"; }
  while [ $# -gt 0 ]; do
    case "$1" in
      logged:*) grep -q '|codex-review|round 1 started' "${1#logged:}" 2>/dev/null || { ok=0; why="$why; no log line in ${1#logged:}"; };;
      absent:*) [ ! -e "${1#absent:}" ] || { ok=0; why="$why; ${1#absent:} exists"; };;
    esac
    shift
  done
  if [ $ok = 1 ]; then pass=$((pass + 1)); echo "ok   $name"
  else fail=$((fail + 1)); echo "FAIL $name ($why)"; printf '%s\n' "$out" | tail -3 | sed 's/^/       /'; fi
}
fallback "BF_LEDGER unset -> ledger resolved by slug, log written there" cz "" "logged:$LD/cz.log"
fallback "BF_LEDGER names a missing file -> ledger resolved by slug" cw "$LD/gone-cw.env" "logged:$LD/cw.log" "absent:$LD/gone-cw.env"
fallback "slug in two roots -> no ledger writes in either" cd "" "absent:$TMP/dup1/_bmad/handoff/cmux/cd.log" "absent:$TMP/dup2/_bmad/handoff/cmux/cd.log"

big_repo() { # 10 code lines (early and late half), 4 test lines
  local wt; wt=$(new_repo "$1")
  for i in 1 2 3 4 5; do echo "const early$i = 'early line $i'"; done > "$wt/a.js"
  for i in 1 2 3 4 5; do echo "const late$i = 'late line $i'"; done > "$wt/b.js"
  for i in 1 2 3 4; do echo "expect(x$i) // expect line $i"; done > "$wt/a.test.js"
  git -C "$wt" add -A; git -C "$wt" -c user.email=t@t -c user.name=t commit -q -m code
  printf '%s' "$wt"
}
round() { # name worktree outdir mode want-rc want-re [args...]
  local name=$1 wt=$2 od=$3 mode=$4 want_rc=$5 want_re=$6 rc; shift 6
  count=$((count + 1))
  set +e
  out=$(cd "$wt" && env -u CG_ACTIVE -u CG_KEY -u CG_URL -u CG_CODEX_URL -u ANTHROPIC_BASE_URL -u ANTHROPIC_API_KEY -u CODEX_HOME \
        -u BF_SLUG -u BF_LEDGER -u HERDR_ENV -u TERM_PROGRAM HOME="$TMP/home" TMPDIR="$od" FAKE_MODE=$mode PATH="$TMP/bin:$PATH" \
        bash "$REVIEW_SH" --no-tab --timeout 30 "$@" 2>&1); rc=$?
  set -e
  if [ "$rc" -eq "$want_rc" ] && printf '%s\n' "$out" | tr '\n' '~' | grep -Eq -e "$want_re"; then pass=$((pass + 1)); echo "ok   $name -> rc=$rc"
  else fail=$((fail + 1)); echo "FAIL $name -> want rc=$want_rc /$want_re/, got rc=$rc:"; printf '%s\n' "$out" | tail -8 | sed 's/^/       /'; fi
}
wt=$(big_repo cov1)
round "half of the code cut, no finding -> not read whole" "$wt" "$TMP/cov1" cut 4 'code 54 % .*tests 100 % \(4 of 4\).*NOT READ WHOLE: under 95 %.*~  b.js~.*-> NOT READ WHOLE, re-run with --unread'
round "--unread round reads the rest -> clean over both rounds" "$wt" "$TMP/cov1" only-late 0 'code 100 % .*over 2 round.*-> CLEAN' --unread
count=$((count + 1))
if grep -q '^b.js$' "$TMP/home/last-prompt" && ! grep -q '^a.js$' "$TMP/home/last-prompt"; then pass=$((pass + 1)); echo "ok   --unread names only the file with missing lines"
else fail=$((fail + 1)); echo "FAIL --unread names only the file with missing lines"; sed 's/^/       /' "$TMP/home/last-prompt"; fi
round "--unread with nothing left -> refused" "$wt" "$TMP/cov1" clean 3 'nothing is unread' --unread
round "--unread without an earlier round -> refused" "$wt" "$TMP/cov2" clean 3 'needs an earlier round' --unread
round "cut and a finding -> the finding decides" "$wt" "$TMP/cov3" cut-finding 1 'NOT READ WHOLE.*-> 1 to address'
round "no session record -> no verdict, never 100 %" "$wt" "$TMP/cov4" no-record 2 'NOT MEASURED, no session record.*-> NO VERDICT'
round "tests not received -> share printed, no limit" "$wt" "$TMP/cov5" no-tests 0 'code 100 % .*tests 0 % \(0 of 4\).*-> CLEAN'
wt=$(new_repo cov6); git -C "$wt" -c user.email=t@t -c user.name=t revert --no-edit HEAD >/dev/null
round "commits whose diff is empty -> no verdict, never 100 %" "$wt" "$TMP/cov6" clean 2 'NOT MEASURED, no changed line.*-> NO VERDICT'

wt=$(new_repo cov7); for f in one two; do echo 'return sharedResult;' > "$wt/$f.js"; done
git -C "$wt" add -A; git -C "$wt" -c user.email=t@t -c user.name=t commit -q -m same
round "the same line in two files, one read -> the other is unread" "$wt" "$TMP/cov7" one-of-two 4 'NOT READ WHOLE.*~  two.js~'
wt=$(new_repo cov8); printf 'const longEnough = 1\nx++;\nx++;\n' > "$wt/s.js"
git -C "$wt" add -A; git -C "$wt" -c user.email=t@t -c user.name=t commit -q -m short
round "short lines cut -> they count" "$wt" "$TMP/cov8" long-only 4 '\(2 of 4 changed lines.*NOT READ WHOLE.*~  s.js~'

wt=$(new_repo cov9); { echo 'const longEnough = 1'; for i in $(seq 20); do echo 'x++;'; done; echo 'const theLastLine = 2'; } > "$wt/r.js"
git -C "$wt" add -A; git -C "$wt" -c user.email=t@t -c user.name=t commit -q -m repeats
round "repeated lines cut at the end -> each counts" "$wt" "$TMP/cov9" top-only 4 'NOT READ WHOLE.*~  r.js~'
round "repeated lines cut in the middle -> each counts" "$wt" "$TMP/cov10" ends-only 4 'NOT READ WHOLE.*~  r.js~'
round "ten of twenty repeated lines between two others -> not twenty" "$wt" "$TMP/cov18" half-between 4 'NOT READ WHOLE.*~  r.js~'
nl=$(new_repo cov19); printf '1.0.0' > "$nl/version"; git -C "$nl" add -A; git -C "$nl" -c user.email=t@t -c user.name=t commit -q -m v
git -C "$nl" push -q origin HEAD:main 2>/dev/null; git -C "$nl" fetch -q origin; printf '1.0.1' > "$nl/version"; git -C "$nl" -c user.email=t@t -c user.name=t commit -qam v
round "a file without a newline at its end, received -> clean" "$nl" "$TMP/cov19" clean 0 'code 100 % \(2 of 2 .*-> CLEAN'
pl=$(new_repo cov20); printf 'begin\nold\nend\n' > "$pl/v.txt"; git -C "$pl" add -A; git -C "$pl" -c user.email=t@t -c user.name=t commit -q -m v
git -C "$pl" push -q origin HEAD:main 2>/dev/null; git -C "$pl" fetch -q origin; printf 'begin\nnew\nend\n' > "$pl/v.txt"; git -C "$pl" -c user.email=t@t -c user.name=t commit -qam v
round "a file read without its diff: the name is not shown -> unread" "$pl" "$TMP/cov20" file-only 4 '\(0 of 2 '
round "the file under its name: the removed line is missing" "$pl" "$TMP/cov20" named-file 4 "\(1 of 2 "
round "its diff in a later round -> clean" "$pl" "$TMP/cov20" clean 0 'code 100 % \(2 of 2 .*-> CLEAN' --unread
sp=$(new_repo cov21); echo 'x++;' > "$sp/two words.js"; echo 'x++;' > "$sp/quo\"te.js"; git -C "$sp" add -A; git -C "$sp" -c user.email=t@t -c user.name=t commit -q -m names
round "file names with a space or a quote, received -> clean" "$sp" "$TMP/cov21" clean 0 'code 100 % .*3 files.*-> CLEAN'
round "repeated lines received -> clean" "$wt" "$TMP/cov11" clean 0 'code 100 % .*-> CLEAN'
wt=$(big_repo cov12)
round "finding in a round that was cut" "$wt" "$TMP/cov12" cut-finding 1 '-> 1 to address'
round "--unread cannot clear it" "$wt" "$TMP/cov12" only-late 1 'round 1 reported 1 finding.*code 100 % .*-> 1 of earlier rounds still open' --unread
round "a whole round clears it" "$wt" "$TMP/cov12" clean 0 'code 100 % .*over 3 round.*-> CLEAN'

wt=$(big_repo cov13)
round "finding, then" "$wt" "$TMP/cov13" cut-finding 1 '-> 1 to address'
round "a whole round that fails" "$wt" "$TMP/cov13" empty-review 2 '.'
round "a whole round whose findings cannot be read" "$wt" "$TMP/cov13" odd-review 2 "not in the"
round "--unread after all three: the finding is still open" "$wt" "$TMP/cov13" clean 1 '-> 1 of earlier rounds still open' --unread
wt=$(new_repo cov14); mkdir "$wt/src"; echo 'const sameInBoth = 1' | tee "$wt/a.js" > "$wt/src/a.js"
git -C "$wt" add -A; git -C "$wt" -c user.email=t@t -c user.name=t commit -q -m same
round "a.js is not credited with the diff of src/a.js" "$wt" "$TMP/cov14" src-only 4 'NOT READ WHOLE.*~  a.js~'
wt=$(new_repo cov16); for i in $(seq 9); do echo "same same same"; done > "$wt/h.js"
git -C "$wt" add -A; git -C "$wt" -c user.email=t@t -c user.name=t commit -q -m base; git -C "$wt" push -q origin HEAD:main 2>/dev/null; git -C "$wt" fetch -q origin
{ for i in 1 2 3 4 5 6 7 8 9; do echo "same same same"; [ $i != 1 ] && [ $i != 8 ] || echo "added in two places"; done; } > "$wt/h.js"
git -C "$wt" -c user.email=t@t -c user.name=t -c diff.context=0 commit -qam two; git -C "$wt" config diff.context 0
round "two equal hunks, one received -> one unread" "$wt" "$TMP/cov16" first-hunk 4 '\(1 of 2 changed lines.*NOT READ WHOLE.*~  h.js~'
round "the other hunk in a second round -> clean over both" "$wt" "$TMP/cov16" second-hunk 0 "code 100 % .*over 2 round.*-> CLEAN" --unread
round "two equal hunks, both received -> clean" "$wt" "$TMP/cov17" clean 0 'code 100 % .*-> CLEAN'
wt=$(big_repo cov15)
round "output wrapped in JSON is decoded" "$wt" "$TMP/cov15" wrapped 0 'code 100 % .*-> CLEAN'
count=$((count + 1))
if python3 - "$HERE" <<'PY'
import sys
sys.path.insert(0, sys.argv[1]); sys.dont_write_bytecode = True
c = __import__("codex-coverage")
cut = c.output_texts({"output": '{"output": "const first = 1;\\nconst second = 2;\\nconst thi'})
whole = c.output_texts({"output": '{"output" : "const first = 1;\\n","exit_code":0}'})
assert "const second = 2;" in cut[1].split("\n"), cut
assert whole[1] == "const first = 1;\n", whole
PY
then pass=$((pass + 1)); echo "ok   first line of a JSON result, also when the JSON is cut"
else fail=$((fail + 1)); echo "FAIL first line of a JSON result, also when the JSON is cut"; fi

echo "$pass passed, $fail failed, $count cases"
[ "$fail" -eq 0 ] && [ "$pass" -eq "$count" ]
