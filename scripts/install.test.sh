#!/usr/bin/env bash
# install.test.sh: install.sh's linking (create_symlink, backup_existing, execute_symlinks) against a fixture repo
# and a throwaway HOME under mktemp -d; it never touches the real HOME. Prints counts; exits 1 on any failure.
# INSTALL_SH=<file> runs the same checks against another copy of install.sh (e.g. the one before the fix).
set -u
INSTALL_SH="${INSTALL_SH:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install.sh}"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT
pass=0; fail=0
check() { # check <name> <command...>
  local name="$1"; shift
  if "$@"; then pass=$((pass+1)); else fail=$((fail+1)); echo "FAIL: $name"; fi
}
new_case() { # new_case <name>: a fixture repo $R with every linked source, and an empty home $H
  local d
  R="$ROOT/$1/repo"; H="$ROOT/$1/home"
  mkdir -p "$R/config/claude/skills/demo" "$H"
  for d in aerospace sketchybar karabiner hammerspoon raycast khal; do mkdir -p "$R/config/$d"; echo x > "$R/config/$d/conf"; done
  echo skill > "$R/config/claude/skills/demo/SKILL.md"
  echo claude > "$R/config/claude/CLAUDE.md"
  echo rtk > "$R/config/claude/RTK.md"
}
run_in() { # run_in <function> [args...]: install.sh sourced in a subshell, HOME=$H, DOTFILES_DIR=$R; sets OUT and RC
  OUT="$(HOME="$H" bash -c 'f="$1"; r="$2"; shift 2; a=("$@"); set --; source "$f" || exit 97; set +e; DOTFILES_DIR="$r"; "${a[@]}"' \
    _ "$INSTALL_SH" "$R" "$@" 2>&1)"
  RC=$?
}
real_dir() { [[ -d "$1" && ! -L "$1" ]]; }
real_file() { [[ -f "$1" && ! -L "$1" && "$(cat "$1")" == "$2" ]]; }
links_to() { [[ -L "$1" && "$(readlink "$1")" == "$2" && -e "$1" ]]; }
no_backups() { [[ -z "$(find "$R" "$H" -name '*.backup.*' -print -quit)" ]]; }
no_dangling_links() { [[ -z "$(find "$R" "$H" -type l ! -exec test -e {} \; -print -quit)" ]]; }
absent() { [[ ! -e "$1" && ! -L "$1" ]]; }
rc_is() { [[ "$RC" == "$1" ]]; }
rc_failed() { [[ "$RC" != 0 && "$RC" != 97 ]]; }
out_has() { [[ "$OUT" == *"$1"* ]]; }

# 1. The 05/12 incident: ~/.claude is itself a link to the repo's config/claude
new_case parent-link
ln -s "$R/config/claude" "$H/.claude"
run_in execute_symlinks
check "parent link: execute_symlinks succeeds"           rc_is 0
check "parent link: config/claude/skills stays a dir"    real_dir "$R/config/claude/skills"
check "parent link: skill content intact"                real_file "$R/config/claude/skills/demo/SKILL.md" skill
check "parent link: CLAUDE.md stays a file"              real_file "$R/config/claude/CLAUDE.md" claude
check "parent link: RTK.md stays a file"                 real_file "$R/config/claude/RTK.md" rtk
check "parent link: no backup made"                      no_backups
check "parent link: no link points at itself"            no_dangling_links
check "parent link: logs already in place"               out_has "Claude skills already in place"
check "parent link: other links still made"              links_to "$H/.config/aerospace" "$R/config/aerospace"

# 2. A plain install still links everything, and a rerun changes nothing
new_case plain
run_in execute_symlinks
check "plain: execute_symlinks succeeds"                 rc_is 0
check "plain: ~/.claude/skills linked"                   links_to "$H/.claude/skills" "$R/config/claude/skills"
check "plain: ~/.claude/CLAUDE.md linked"                links_to "$H/.claude/CLAUDE.md" "$R/config/claude/CLAUDE.md"
check "plain: ~/.claude/RTK.md linked"                   links_to "$H/.claude/RTK.md" "$R/config/claude/RTK.md"
check "plain: ~/.hammerspoon linked"                     links_to "$H/.hammerspoon" "$R/config/hammerspoon"
check "plain: repo skills stays a dir"                   real_dir "$R/config/claude/skills"
run_in execute_symlinks
check "plain rerun: succeeds"                            rc_is 0
check "plain rerun: links intact"                        links_to "$H/.claude/skills" "$R/config/claude/skills"
check "plain rerun: no backup made"              no_backups
check "plain rerun: no dangling link"                    no_dangling_links

# 3. An existing real config at the target is still backed up and replaced; a stale link is repointed
new_case existing
mkdir -p "$H/.config/aerospace"; echo mine > "$H/.config/aerospace/conf"
ln -s "$ROOT/nowhere" "$H/.config/khal"
run_in create_symlink "$R/config/aerospace" "$H/.config/aerospace" Aerospace
check "existing dir: linked"                             links_to "$H/.config/aerospace" "$R/config/aerospace"
check "existing dir: backed up with its content"         bash -c 'cat "$1"/.config/aerospace.backup.*/conf | grep -qx mine' _ "$H"
run_in create_symlink "$R/config/khal" "$H/.config/khal" Khal
check "stale link: repointed"                            links_to "$H/.config/khal" "$R/config/khal"

# 4. The state 05/12 left behind: the source is a self-link. Refuse, touch nothing
new_case source-loop
ln -s "$R/config/claude" "$H/.claude"
rm "$R/config/claude/CLAUDE.md"; ln -s "$R/config/claude/CLAUDE.md" "$R/config/claude/CLAUDE.md"
run_in create_symlink "$R/config/claude/CLAUDE.md" "$H/.claude/CLAUDE.md" "Claude global CLAUDE.md"
check "source loop: refused"                             rc_failed
check "source loop: says why"                            out_has "missing or a symlink loop"
check "source loop: self-link left as found"             [ "$(readlink "$R/config/claude/CLAUDE.md")" = "$R/config/claude/CLAUDE.md" ]
check "source loop: no backup made"                      no_backups

# 5. The target's parent links elsewhere in the repo: never write a link into the repo
new_case parent-elsewhere
mkdir -p "$R/config/other"; ln -s "$R/config/other" "$H/.claude"
run_in create_symlink "$R/config/claude/skills" "$H/.claude/skills" "Claude skills"
check "parent elsewhere: refused"                        rc_failed
check "parent elsewhere: nothing written in the repo"    absent "$R/config/other/skills"
check "parent elsewhere: source untouched"               real_dir "$R/config/claude/skills"

# 6. backup_existing never moves or deletes a repo file, and still backs up a plain one
new_case backup
ln -s "$R/config/claude" "$H/.claude"
run_in backup_existing "$H/.claude/RTK.md"
check "backup in repo: refused"                          rc_failed
check "backup in repo: file left in place"               real_file "$R/config/claude/RTK.md" rtk
check "backup in repo: no backup made"                   no_backups
echo old > "$H/.aerospace.toml"
run_in backup_existing "$H/.aerospace.toml"
check "backup outside repo: succeeds"                    rc_is 0
check "backup outside repo: moved aside"                 bash -c '[ ! -e "$1/.aerospace.toml" ] && grep -qx old "$1"/.aerospace.toml.backup.*' _ "$H"

# 7. resolve_path: relative links, and a missing leaf under a linked parent
new_case resolve
ln -s ../repo/config "$ROOT/resolve/home/cfg"
real_repo="$(cd -P "$R" && pwd)"
run_in resolve_path "$H/cfg/claude/skills"
check "resolve: relative parent link"                    [ "$OUT" = "$real_repo/config/claude/skills" ]
run_in resolve_path "$H/cfg/claude/not-there"
check "resolve: missing leaf under linked parent"        [ "$OUT" = "$real_repo/config/claude/not-there" ]

echo "install: $pass passed, $fail failed"
[ "$fail" = 0 ] && [ "$pass" -ge 36 ]
