#!/bin/bash
# gates.test.sh: health.sh (launch admission) and sweep.sh (what may be closed) against fixtures.
# No MBP needed. Prints PASS/FAIL per check and "ran N checks, M failed"; exit = M.
set -u
here="$(cd "$(dirname "$0")" && pwd)"
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
n=0 failed=0
check() { n=$((n + 1)); if eval "$2"; then echo "PASS $1"; else echo "FAIL $1"; failed=$((failed + 1)); fi; }

health() { printf '%s\n' "$@" > "$T/h"; out=$(MBP_HEALTH_FILE="$T/h" bash "$here/health.sh" 2>&1); rc=$?; }
ok=(free=40 swap_mb=0 load5=10 ncpu=14 claude=12 builders=5)

health "${ok[@]}"
check "H1 a quiet MBP is admitted" '[ $rc = 0 ] && grep -q ADMIT <<<"$out"'
health free=12 swap_mb=0 load5=10 ncpu=14 claude=12 builders=5
check "H2 low free memory refuses" '[ $rc = 1 ] && grep -q "free memory 12%" <<<"$out"'
health free=40 swap_mb=9000 load5=10 ncpu=14 claude=12 builders=5
check "H3 heavy swap refuses (the 2026-11-27 panic state)" '[ $rc = 1 ] && grep -q "swap in use 9000M" <<<"$out"'
health free=40 swap_mb=0 load5=47 ncpu=14 claude=12 builders=5
check "H4 load 47 on 14 cores refuses" '[ $rc = 1 ] && grep -q "5-min load 47" <<<"$out"'
health free=40 swap_mb=0 load5=10 ncpu=14 claude=12 builders=10
check "H5 builder cap refuses at the cap" '[ $rc = 1 ] && grep -q "10 builder workspaces, cap 10" <<<"$out"'
health free=40 swap_mb=0 load5=10 ncpu=14 claude=30 builders=5
check "H6 claude cap refuses" '[ $rc = 1 ] && grep -q "30 claude processes" <<<"$out"'
health free=40 load5=10 ncpu=14 claude=12 builders=5
check "H7 an unreadable number refuses, never admits" '[ $rc = 2 ] && grep -q "could not read swap" <<<"$out"'
health free=5 swap_mb=9000 load5=47 ncpu=14 claude=40 builders=12
check "H8 every reason is printed" '[ "$(grep -c "^REFUSE" <<<"$out")" = 5 ]'

# sweep fixtures: workspaces (ws slug status), ledgers (slug ws repo lbr cur dirty onr orch others),
# prs (repo head state, one line per PR, served by the fake gh below through sweep's own --jq).
F="$T/sw"; mkdir -p "$F" "$T/bin"
tab=$'\t'
cat > "$T/bin/gh" <<'GH'
#!/bin/bash
echo "$*" >> "$GH_CALLS"
[ "$1 $2" = "auth token" ] && { echo fake; exit 0; }
[ "$1 $2" = "pr list" ] || exit 1
shift 2; repo="" head="" jqx="."
while [ $# -gt 0 ]; do case "$1" in -R) repo=$2; shift 2 ;; --head) head=$2; shift 2 ;; --jq) jqx=$2; shift 2 ;; *) shift ;; esac; done
awk -F'\t' -v r="$repo" -v h="$head" '$1==r && $2==h && $3=="FAIL"{f=1} END{exit f}' "$GH_PRS" || { echo "HTTP 502" >&2; exit 1; }
awk -F'\t' -v r="$repo" -v h="$head" 'BEGIN{printf "["} $1==r && $2==h {printf "%s{\"state\":\"%s\"}", (n++ ? "," : ""), $3} END{print "]"}' "$GH_PRS" | jq -r "$jqx"
GH
chmod +x "$T/bin/gh"
sweep() { SWEEP_FIXTURE_DIR="$F" PATH="$T/bin:$PATH" GH_CALLS="$F/gh.calls" GH_PRS="$F/prs" bash "$here/sweep.sh" "$@" 2>&1; }
cat > "$F/workspaces" <<EOF
wA${tab}dup-idle${tab}idle
wA2${tab}dup-idle${tab}unknown
wB${tab}dup-idle${tab}done
wC${tab}dup-busy${tab}working
wD${tab}dup-busy${tab}idle
wE${tab}merged-clean${tab}idle
wF${tab}merged-dirty${tab}idle
wG${tab}live${tab}working
wH${tab}stray${tab}idle
wI${tab}merged-busy${tab}working
wJ${tab}reused-head${tab}idle
wK${tab}reused-wt${tab}idle
wL${tab}tx-unread${tab}idle
wM${tab}other-gh-fails${tab}idle
wN${tab}other-detached${tab}idle
wO${tab}other-done${tab}idle
wP${tab}old-mbb${tab}idle
EOF
cat > "$F/ledgers" <<EOF
dup-idle${tab}wB${tab}o/r${tab}b1${tab}b1${tab}0${tab}yes${tab}orch1${tab}-
dup-busy${tab}wD${tab}o/r${tab}b2${tab}b2${tab}0${tab}yes${tab}orch1${tab}-
merged-clean${tab}wE${tab}o/r${tab}b3${tab}b3-diag${tab}0${tab}yes${tab}orch2${tab}-
merged-dirty${tab}wF${tab}o/r${tab}b4${tab}b4${tab}3${tab}yes${tab}orch2${tab}-
merged-busy${tab}wI${tab}o/r${tab}b7${tab}b7${tab}0${tab}yes${tab}orch2${tab}-
live${tab}wG${tab}o/r${tab}b5${tab}b5${tab}2${tab}no${tab}orch3${tab}-
parked${tab}wZ${tab}o/r${tab}b6${tab}b6${tab}0${tab}yes${tab}orch3${tab}-
reused-head${tab}wJ${tab}o/r${tab}b8${tab}b8${tab}0${tab}yes${tab}orch4${tab}-
reused-wt${tab}wK${tab}o/r${tab}b9${tab}b9${tab}0${tab}yes${tab}orch4${tab}o/r:b10:x-10 o/r:b16:x-16
tx-unread${tab}wL${tab}o/r${tab}b11${tab}b11${tab}0${tab}yes${tab}orch4${tab}?
other-gh-fails${tab}wM${tab}o/r${tab}b12${tab}b12${tab}0${tab}yes${tab}orch4${tab}o/r:b13:x-13
other-detached${tab}wN${tab}o/r${tab}b14${tab}b14${tab}0${tab}yes${tab}orch4${tab}o/r:-:x-14
other-done${tab}wO${tab}o/r${tab}b15${tab}b15${tab}0${tab}yes${tab}orch4${tab}o/r:b16:x-16
old-mbb${tab}wP${tab}o/r${tab}b17${tab}b17${tab}0${tab}yes${tab}orch4
EOF
# b8 lists its merged PR FIRST, so the old ".[0].state" read it as MERGED (2a). b10 is the open PR a
# reused builder drives from a worktree no ledger owns (2b, the 2253-invite-install case).
printf 'o/r\t%s\t%s\n' b3-diag MERGED b4 MERGED b7 MERGED b5 OPEN b6 OPEN b8 MERGED b8 OPEN b9 MERGED b10 OPEN \
  b11 MERGED b12 MERGED b13 FAIL b14 MERGED b15 MERGED b16 MERGED b16 CLOSED b17 MERGED > "$F/prs"

out=$(sweep)
check "S1 dry run closes nothing" '[ ! -e "$F/applied" ]'
check "S2 idle duplicate is SAFE" 'grep -q "^SAFE    DUP wA dup-idle" <<<"$out"'
check "S3 a working duplicate is never SAFE" 'grep -q "^WORKING wC dup-busy" <<<"$out" && ! grep -q "SAFE.*wC" <<<"$out"'
check "S4 the ledger workspace itself is not a duplicate" '! grep -qE "DUP (wB|wD|wE|wG) " <<<"$out"'
check "S5 merged, clean, on remote is SAFE (current branch, not ledger branch)" 'grep -q "^SAFE    MERGED merged-clean (b3-diag)" <<<"$out"'
check "S6 merged but dirty is for a person" 'grep -q "^MERGED? merged-dirty: PR merged but dirty=3" <<<"$out"'
check "S7 merged but working is never SAFE" 'grep -q "^WORKING merged-busy" <<<"$out" && ! grep -q "SAFE.*merged-busy" <<<"$out"'
check "S8 open PR is left alone" '! grep -q " live" <<<"$out"'
check "S9 workspace with no ledger is ORPHAN, reported" 'grep -q "^ORPHAN  wH stray" <<<"$out"'
check "S10 ledger with no workspace is NOPANE, reported" 'grep -q "^NOPANE  parked" <<<"$out"'
check "S11 summary counts" 'grep -q "sweep: 4 safe to close (dry run" <<<"$out"'
check "S13 the fake gh answered every head sweep asked about (the checks below looked at real lists)" \
  '( for h in b3-diag b8 b9 b10 b16 b13; do grep -q -- "--head $h --state all" "$F/gh.calls" 2>/dev/null || exit 1; done )'
check "S14 a head with a merged PR and an open one is not SAFE" '! grep -q "SAFE.*reused-head" <<<"$out"'
check "S15 merged own PR, open PR from an unledgered worktree: WORKING, not SAFE" \
  'grep -q "^WORKING reused-wt: its PR merged but it drives open PR(s) on b10 from wt/x-10 (orch orch4)" <<<"$out" && ! grep -q "SAFE.*reused-wt" <<<"$out"'
check "S16 transcripts that could not be read: for a person, not SAFE" 'grep -q "^MERGED? tx-unread: PR merged but could not read its transcripts" <<<"$out"'
check "S17 another worktree whose PR state gh cannot read: for a person, not SAFE" 'grep -q "^MERGED? other-gh-fails: .*could not read b13 from wt/x-13" <<<"$out"'
check "S18 another worktree on a detached HEAD: for a person, not SAFE" 'grep -q "^MERGED? other-detached: .*could not read wt/x-14" <<<"$out"'
check "S19 ledgers without the others field (an old mbb): not SAFE" 'grep -q "^MERGED? old-mbb: .*could not read its transcripts" <<<"$out"'
check "S20 another worktree whose PRs are all finished does not block" 'grep -q "^SAFE    MERGED other-done (b15)" <<<"$out"'

sweep --apply >/dev/null
check "S12 --apply closes every SAFE one, not just the first (stdin not swallowed)" '[ "$(sort "$F/applied" | tr "\n" ",")" = "builder merged-clean,builder other-done,ws wA,ws wA2," ]'

# mbb ledgers, field 9 (others_of), against a fake MBP home: real git worktrees and a real transcript.
H="$(cd "$T" && pwd -P)/home"; W="$H/builders/wt"; L="$H/builders/ledger"; mkdir -p "$W" "$L"
for d in a b x x-2 y; do git init -q -b "br-$d" "$W/$d"; git -C "$W/$d" config remote.origin.url "git@github.com:o/r.git"; done
git -C "$W/x" config remote.origin.url "https://github.com/o/r.git"
printf 'WT=%s\nPANE=wa:p1\nREPO=o/r\nBRANCH=br-a\nORCH=oa\n' "$W/a" > "$L/a.env"
printf 'WT=%s\nPANE=wb:p1\nREPO=o/r\nBRANCH=br-b\nORCH=ob\n' "$W/b" > "$L/b.env"
P="$H/.claude/projects/$(printf '%s' "$W/a" | sed 's/[^A-Za-z0-9]/-/g')"; mkdir -p "$P"
printf '{"cmd":"cd %s && gh pr create"}\n{"cmd":"ls %s/"}\n{"cmd":"cat %s/README"}\n{"cmd":"cat %s-2/f"}\n' "$W/x" "$W/x" "$W/b" "$W/y" > "$P/s1.jsonl"
led=$(HOME="$H" bash "$here/remote/mbb" ledgers 2>&1)
check "M1 mbb names the unledgered worktree a builder's transcript mentions (not x-2, y, or a ledgered one)" \
  '[ "$(awk -F"\t" "\$1==\"a\"{print \$9}" <<<"$led")" = "o/r:br-x:x" ]'
check "M2 a builder with no readable transcript gets ?, never -" '[ "$(awk -F"\t" "\$1==\"b\"{print \$9}" <<<"$led")" = "?" ]'

echo "ran $n checks, $failed failed"
exit "$failed"
