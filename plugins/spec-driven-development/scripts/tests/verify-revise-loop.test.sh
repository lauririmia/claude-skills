#!/usr/bin/env bash
# Tests for plugins/spec-driven-development/scripts/verify-revise-loop.sh.
# Run from the repo root: bash plugins/spec-driven-development/scripts/tests/verify-revise-loop.test.sh

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT="$TESTS_DIR/../verify-revise-loop.sh"
# shellcheck source=test_helpers.sh
. "$TESTS_DIR/test_helpers.sh"
trap cleanup_test_root EXIT

# shellcheck source=../verify-revise-loop.sh
. "$SCRIPT"

# make_fake_bin <dir>: stub `claude` and `codex` in <dir>.
# claude logs argv (one line per call) to $SDD_LOOP_FAKE_LOG, runs
# claude.<n>.hook if present, prints claude.<n>.out and exits claude.<n>.rc
# (default 0); <n> is the call counter kept in $SDD_LOOP_FAKE_DIR/count.
make_fake_bin() {
  local dir="$1"
  mkdir -p "$dir"
  cat > "$dir/claude" <<'STUB'
#!/usr/bin/env bash
d="${SDD_LOOP_FAKE_DIR:?}"
n=$(cat "$d/count" 2>/dev/null || echo 0)
n=$((n + 1))
printf '%s' "$n" > "$d/count"
[ -n "${SDD_LOOP_FAKE_LOG:-}" ] && printf '%s\n' "$*" >> "$SDD_LOOP_FAKE_LOG"
printf 'bg=%s cron=%s\n' "${CLAUDE_CODE_DISABLE_BACKGROUND_TASKS:-}" "${CLAUDE_CODE_DISABLE_CRON:-}" >> "$d/env.log"
[ -f "$d/claude.$n.hook" ] && bash "$d/claude.$n.hook"
[ -f "$d/claude.$n.out" ] && cat "$d/claude.$n.out"
rc=0
[ -f "$d/claude.$n.rc" ] && rc=$(cat "$d/claude.$n.rc")
exit "$rc"
STUB
  cat > "$dir/codex" <<'STUB'
#!/usr/bin/env bash
exit 0
STUB
  chmod +x "$dir/claude" "$dir/codex"
}

# mk_loop_repo: echoes a git repo on branch feature/x with an initial commit on
# main, a valid plan file (docs/plan.md) and the scripts path wired in
# (plugins/spec-driven-development/scripts -> the real scripts dir).
mk_loop_repo() {
  local d
  d=$(mk_repo)
  (
    cd "$d" || exit 1
    git checkout -q -b main 2>/dev/null
    git config user.email t@example.com
    git config user.name t
    mkdir -p docs plugins/spec-driven-development
    ln -s "$TESTS_DIR/.." plugins/spec-driven-development/scripts
    cat > docs/plan.md <<'PLAN'
# Plan

## Test Commands

- **Feature tests:** `true`
- **Full suite:** `true`
PLAN
    printf 'plugins/spec-driven-development/scripts\n' > .gitignore
    git add -A
    git commit -q -m init
    git checkout -q -b feature/x
  ) >/dev/null 2>&1
  printf '%s\n' "$d"
}

# Runs parse_args in a subshell; sets A_OUT, A_ERR, A_RC, and on success
# A_VARS ("plan max timeout test_timeout").
run_parse() {
  local ef="$TEST_ROOT/parse.err"
  A_OUT=$(parse_args "$@" 2>"$ef"; echo "rc=$?")
  A_RC="${A_OUT##*rc=}"
  A_OUT="${A_OUT%rc=*}"
  A_ERR=$(cat "$ef")
  A_VARS=""
  if [ "$A_RC" -eq 0 ]; then
    parse_args "$@" 2>/dev/null
    A_VARS="$PLAN_ARG $MAX_ITER $TIMEOUT_MIN $TEST_TIMEOUT_MIN"
  fi
}

test_args_defaults() {
  run_parse plan.md
  assert_eq 0 "$A_RC" "defaults: status"
  assert_eq "plan.md 10 30 60" "$A_VARS" "defaults: values"
}

test_args_all_flags() {
  run_parse plan.md --max 5 --timeout 15 --test-timeout 90
  assert_eq 0 "$A_RC" "all flags: status"
  assert_eq "plan.md 5 15 90" "$A_VARS" "all flags: values"
  run_parse --max 100 --timeout 1440 --test-timeout 1 docs/p.md
  assert_eq "docs/p.md 100 1440 1" "$A_VARS" "flags before plan, boundary values"
}

test_args_normalizes_leading_zeros() {
  run_parse plan.md --max 010
  assert_eq "plan.md 10 30 60" "$A_VARS" "--max 010 -> 10"
  run_parse plan.md --timeout 0008 --test-timeout 09
  assert_eq "plan.md 10 8 9" "$A_VARS" "leading zeros are decimal, not octal"
}

test_args_rejects() {
  local label
  while IFS='|' read -r label args; do
    # shellcheck disable=SC2086
    run_parse $args
    assert_eq 2 "$A_RC" "reject [$label]: status 2"
    assert_true "reject [$label]: stderr non-empty" "$([ -n "$A_ERR" ]; echo $?)"
    assert_eq "" "$A_OUT" "reject [$label]: stdout empty"
  done <<'CASES'
missing value|plan.md --max
zero|plan.md --max 0
non-numeric|plan.md --max abc
five digits|plan.md --max 12345
five digits leading zeros|plan.md --max 00010
duplicate --max|plan.md --max 3 --max 4
unknown flag|plan.md --bogus
max too big|plan.md --max 101
timeout too big|plan.md --timeout 1441
test-timeout too big|plan.md --test-timeout 1441
timeout zero|plan.md --timeout 0
negative|plan.md --max -1
no plan|--max 3
two plans|a.md b.md
CASES
}

test_help_states_bypass_permissions() {
  local u
  u=$(usage)
  assert_true "usage mentions bypassPermissions" "$(printf '%s' "$u" | grep -q 'bypassPermissions'; echo $?)"
  assert_true "usage mentions trusted" "$(printf '%s' "$u" | grep -q 'trusted'; echo $?)"
  local out rc
  out=$(bash "$SCRIPT" --help 2>/dev/null); rc=$?
  assert_eq 0 "$rc" "--help exits 0"
  assert_true "--help prints usage" "$(printf '%s' "$out" | grep -q 'bypassPermissions'; echo $?)"
}

test_sourcing_runs_nothing() {
  local out
  out=$(bash -c ". '$SCRIPT'" 2>&1 </dev/null); local rc=$?
  assert_eq 0 "$rc" "sourcing: status 0"
  assert_eq "" "$out" "sourcing: no output"
}

# run_fn <dir> <fn> [args...]: runs the function in a subshell cd'd to <dir>.
# Sets C_OUT (stdout without the trailing newline), C_ERR (stderr), C_RC.
run_fn() {
  local dir="$1" ef="$TEST_ROOT/fn.err"
  shift
  C_OUT=$(cd "$dir" && "$@" 2>"$ef"; echo "rc=$?")
  C_RC="${C_OUT##*rc=}"
  C_OUT="${C_OUT%rc=*}"
  C_OUT="${C_OUT%$'\n'}"
  C_ERR=$(cat "$ef")
}

show_plan() { validate_plan_path "$1" && printf '%s|%s\n' "$PLAN_ABS" "$PLAN_REL"; }
show_state() {
  check_repo_state || return $?
  printf '%s|%s|%s|%s|%s|%s\n' "$REPO_ROOT" "$BRANCH" "$START_HEAD" "$BASE_NAME" "$BASE_COMMIT" "$(pwd -P)"
  cat "$DIRTY_FILE"
}

assert_refused() {
  local label="$1"
  assert_eq 2 "$C_RC" "$label: status 2"
  assert_true "$label: stderr non-empty" "$([ -n "$C_ERR" ]; echo $?)"
  assert_eq "" "$C_OUT" "$label: stdout empty"
}

test_plan_path_accepted() {
  local r real
  r=$(mk_loop_repo); real=$(cd "$r" && pwd -P)
  cp "$r/docs/plan.md" "$r/docs/01-a-3-PLAN.md"
  cp "$r/docs/plan.md" "$r/docs/01-a-5-PLAN-2.md"
  run_fn "$r" show_plan docs/01-a-3-PLAN.md
  assert_eq 0 "$C_RC" "plan accepted: status"
  assert_eq "$real/docs/01-a-3-PLAN.md|docs/01-a-3-PLAN.md" "$C_OUT" "plan accepted: globals"
  run_fn "$r" show_plan docs/01-a-5-PLAN-2.md
  assert_eq "$real/docs/01-a-5-PLAN-2.md|docs/01-a-5-PLAN-2.md" "$C_OUT" "PLAN-N accepted"
  run_fn "$r/docs" show_plan 01-a-3-PLAN.md
  assert_eq "$real/docs/01-a-3-PLAN.md|docs/01-a-3-PLAN.md" "$C_OUT" "relative path resolved against original cwd"
  run_fn "$r/docs" show_plan ../docs/./01-a-3-PLAN.md
  assert_eq "$real/docs/01-a-3-PLAN.md|docs/01-a-3-PLAN.md" "$C_OUT" "dot segments canonicalized"
  ln -s 01-a-3-PLAN.md "$r/docs/02-l-3-PLAN.md"
  run_fn "$r" show_plan docs/02-l-3-PLAN.md
  assert_eq "$real/docs/01-a-3-PLAN.md|docs/01-a-3-PLAN.md" "$C_OUT" "in-tree symlink resolved"
}

test_plan_path_dotdot_through_symlink() {
  local r real
  r=$(mk_loop_repo); real=$(cd "$r" && pwd -P)
  mkdir -p "$r/docs/subdir"
  cp "$r/docs/plan.md" "$r/docs/01-x-1-PLAN.md"
  cp "$r/docs/plan.md" "$r/01-x-1-PLAN.md"
  ln -s docs/subdir "$r/link"
  run_fn "$r" show_plan link/../01-x-1-PLAN.md
  if [ "$C_RC" = 0 ]; then
    assert_eq "$real/docs/01-x-1-PLAN.md|docs/01-x-1-PLAN.md" "$C_OUT" "dotdot through dir symlink resolves physically"
  else
    assert_refused "dotdot through dir symlink refused"
  fi
}

test_plan_symlink_target_trailing_newline() {
  local r real
  r=$(mk_loop_repo); real=$(cd "$r" && pwd -P)
  cp "$r/docs/plan.md" "$r/docs/01-a-1-PLAN.md"
  # The link target ends in a newline; its newline-free sibling exists.
  ln -s $'01-a-1-PLAN.md\n' "$r/docs/02-b-1-PLAN.md"
  run_fn "$r" show_plan docs/02-b-1-PLAN.md
  assert_refused "symlink target with trailing newline"
  assert_true "symlink target newline: reason" "$(printf '%s' "$C_ERR" | grep -q 'symlink target'; echo $?)"
  # An ordinary in-tree symlink still resolves.
  ln -s 01-a-1-PLAN.md "$r/docs/03-c-1-PLAN.md"
  run_fn "$r" show_plan docs/03-c-1-PLAN.md
  assert_eq 0 "$C_RC" "plain symlink after newline case: status"
  assert_eq "$real/docs/01-a-1-PLAN.md|docs/01-a-1-PLAN.md" "$C_OUT" "plain symlink after newline case: resolved"
}

test_plan_path_refused() {
  local r outside
  r=$(mk_loop_repo)
  cp "$r/docs/plan.md" "$r/docs/01-a-3-PLAN.md"
  cp "$r/docs/plan.md" "$r/docs/01-a b-1-PLAN.md"
  cp "$r/docs/plan.md" "$r/docs/01-é-1-PLAN.md"
  cp "$r/docs/plan.md" "$r/docs"'/01-a$b-1-PLAN.md'
  cp "$r/docs/plan.md" "$r/docs/01-a;b-1-PLAN.md"
  cp "$r/docs/plan.md" "$r/docs/x-PLAN.txt"
  cp "$r/docs/plan.md" "$r/docs/plain.md"
  cp "$r/docs/plan.md" "$r/docs/notes-3-PLAN.md"
  cp "$r/docs/plan.md" "$r/docs/01-3-PLAN.md"
  mkdir "$r/docs/02-d-1-PLAN.md"
  outside="$TEST_ROOT/01-outside-1-PLAN.md"
  cp "$r/docs/plan.md" "$outside"
  mkdir -p "$TEST_ROOT/o"; cp "$r/docs/plan.md" "$TEST_ROOT/o/03-e-1-PLAN.md"
  ln -s "$TEST_ROOT/o/03-e-1-PLAN.md" "$r/docs/03-e-1-PLAN.md"
  ln -s "$TEST_ROOT/o" "$r/docs/odir"
  local label arg
  while IFS='|' read -r label arg; do
    run_fn "$r" show_plan "$arg"
    assert_refused "plan refused [$label]"
  done <<'CASES'
whitespace|docs/01-a b-1-PLAN.md
unicode|docs/01-é-1-PLAN.md
dollar|docs/01-a$b-1-PLAN.md
semicolon|docs/01-a;b-1-PLAN.md
wrong extension|docs/x-PLAN.txt
wrong name|docs/plain.md
non-numeric feature-id|docs/notes-3-PLAN.md
empty slug|docs/01-3-PLAN.md
directory|docs/02-d-1-PLAN.md
missing|docs/09-m-1-PLAN.md
symlink escaping|docs/03-e-1-PLAN.md
dir symlink escaping|docs/odir/03-e-1-PLAN.md
empty|
CASES
  run_fn "$r" show_plan "$outside"
  assert_refused "plan refused [outside worktree]"
  if [ "$(id -u)" -ne 0 ]; then
    cp "$r/docs/plan.md" "$r/docs/04-u-1-PLAN.md"; chmod 000 "$r/docs/04-u-1-PLAN.md"
    run_fn "$r" show_plan docs/04-u-1-PLAN.md
    assert_refused "plan refused [unreadable]"
    chmod 644 "$r/docs/04-u-1-PLAN.md"
  fi
  run_fn "$TEST_ROOT" show_plan docs/01-a-3-PLAN.md
  assert_refused "plan refused [not in a git worktree]"
}

# origin/HEAD fixture: local branch <name> exists and origin/HEAD points at it.
set_origin_head() {
  git update-ref "refs/remotes/origin/$1" "refs/heads/$1"
  git symbolic-ref refs/remotes/origin/HEAD "refs/remotes/origin/$1"
}

test_resolve_review_base() {
  local r head
  r=$(mk_loop_repo)
  head=$(git -C "$r" rev-parse main)
  run_fn "$r" resolve_review_base
  assert_eq "0 main $head" "$C_RC $C_OUT" "base: main only"
  git -C "$r" branch -q develop main
  (cd "$r" && set_origin_head develop)
  run_fn "$r" resolve_review_base
  assert_eq "0 develop $head" "$C_RC $C_OUT" "base: origin/HEAD wins over main"
  git -C "$r" symbolic-ref -d refs/remotes/origin/HEAD
  git -C "$r" branch -q -m main master
  run_fn "$r" resolve_review_base
  assert_eq "0 master $head" "$C_RC $C_OUT" "base: master only"
  git -C "$r" branch -q -m master other
  run_fn "$r" resolve_review_base
  assert_refused "base: none"
}

test_check_repo_state_ok() {
  local r real head
  r=$(mk_loop_repo); real=$(cd "$r" && pwd -P)
  head=$(git -C "$r" rev-parse HEAD)
  mkdir -p "$r/docs/sub"
  run_fn "$r/docs/sub" show_state
  assert_eq 0 "$C_RC" "repo state: status"
  assert_eq "$real|feature/x|$head|main|$head|$real" "$(printf '%s\n' "$C_OUT" | sed -n 1p)" "repo state: globals and cd to root"
  assert_eq "" "$(printf '%s\n' "$C_OUT" | sed -n 2p)" "repo state: clean tree -> empty DIRTY_FILE"
  echo x >> "$r/docs/plan.md"; echo y > "$r/new.txt"
  run_fn "$r" show_state
  assert_eq 0 "$C_RC" "dirty tree accepted"
  assert_eq "docs/plan.md
new.txt" "$(printf '%s\n' "$C_OUT" | sed -n '2,$p')" "dirty paths listed"
}

test_check_repo_state_refused() {
  local r e
  r=$(mk_loop_repo)
  git -C "$r" checkout -q --detach
  run_fn "$r" show_state; assert_refused "repo: detached HEAD"
  git -C "$r" checkout -q main
  run_fn "$r" show_state; assert_refused "repo: branch main"
  git -C "$r" branch -q -m main master
  git -C "$r" checkout -q master
  run_fn "$r" show_state; assert_refused "repo: branch master"
  git -C "$r" checkout -q feature/x
  git -C "$r" branch -q develop master
  (cd "$r" && set_origin_head develop)
  git -C "$r" checkout -q develop
  run_fn "$r" show_state; assert_refused "repo: branch equals resolved base"
  git -C "$r" checkout -q feature/x
  git -C "$r" symbolic-ref -d refs/remotes/origin/HEAD
  git -C "$r" branch -q -m master other
  git -C "$r" branch -q -m develop other2
  run_fn "$r" show_state; assert_refused "repo: base unresolved"
  e=$(mk_repo)
  run_fn "$e" show_state; assert_refused "repo: unborn branch"
  run_fn "$TEST_ROOT" show_state; assert_refused "repo: not a git worktree"
  # unresolved merge conflict
  r=$(mk_loop_repo)
  git -C "$r" checkout -q -b conf main
  echo A >> "$r/docs/plan.md"; git -C "$r" commit -qam A
  git -C "$r" checkout -q feature/x
  echo B >> "$r/docs/plan.md"; git -C "$r" commit -qam B
  git -C "$r" merge conf >/dev/null 2>&1
  run_fn "$r" show_state; assert_refused "repo: unresolved merge conflict"
  run_fn "$r/plugins" show_state; assert_refused "repo: conflict outside the invocation subdirectory"
  r=$(mk_loop_repo)
  git -C "$r" mv docs/plan.md docs/renamed.md
  run_fn "$r" show_state
  assert_eq "docs/plan.md
docs/renamed.md" "$(printf '%s\n' "$C_OUT" | sed -n '2,$p')" "rename listed as two separate paths"
}

test_ambiguous_branch_tag() {
  local r head
  r=$(mk_loop_repo)
  head=$(git -C "$r" rev-parse refs/heads/main)
  git -C "$r" tag main refs/heads/main
  git -C "$r" checkout -q main
  run_fn "$r" show_state
  assert_refused "ambiguous: branch main with tag main is refused"
  git -C "$r" checkout -q feature/x
  run_fn "$r" show_state
  assert_eq 0 "$C_RC" "ambiguous: feature branch still accepted with tag main"
  assert_eq "feature/x" "$(printf '%s\n' "$C_OUT" | sed -n 1p | cut -d'|' -f2)" "ambiguous: branch name is not heads/-prefixed"
  git -C "$r" tag feature/x feature/x
  run_fn "$r" show_state
  assert_eq "feature/x" "$(printf '%s\n' "$C_OUT" | sed -n 1p | cut -d'|' -f2)" "ambiguous: tag named like the branch does not alter BRANCH"
  git -C "$r" branch -q develop refs/heads/main
  git -C "$r" branch -q origin/develop refs/heads/main
  (cd "$r" && set_origin_head develop)
  run_fn "$r" resolve_review_base
  assert_eq "0 develop $head" "$C_RC $C_OUT" "ambiguous: base name from origin/HEAD is not remotes/-prefixed"
}
mk_submodule_repo() {
  local r sub
  r=$(mk_loop_repo)
  sub=$(mk_repo)
  git -C "$sub" config user.email t@example.com; git -C "$sub" config user.name t
  echo s > "$sub/f"; git -C "$sub" add f; git -C "$sub" commit -qm s
  git -C "$r" -c protocol.file.allow=always submodule add -q "$sub" libs/sub >/dev/null 2>&1
  git -C "$r" commit -qm "add sub" >/dev/null 2>&1
  printf '%s\n' "$r"
}

test_submodules() {
  local r
  r=$(mk_submodule_repo)
  run_fn "$r" check_submodules_clean
  assert_eq 0 "$C_RC" "submodule clean: accepted"
  echo dirty > "$r/libs/sub/untracked"
  run_fn "$r" check_submodules_clean
  assert_eq 2 "$C_RC" "submodule dirty: status 2"
  assert_true "submodule dirty: names path" "$(printf '%s' "$C_ERR" | grep -q 'libs/sub'; echo $?)"
  rm "$r/libs/sub/untracked"
  echo more >> "$r/libs/sub/f"
  run_fn "$r" check_submodules_clean
  assert_eq 2 "$C_RC" "submodule modified tracked file: status 2"
  git -C "$r/libs/sub" checkout -q -- f
  run_fn "$r" check_submodules_clean
  assert_eq 0 "$C_RC" "submodule clean again: accepted"
  # uninitialized: a fresh clone without --recurse-submodules
  local c="$TEST_ROOT/clone.$$"
  git -c protocol.file.allow=always clone -q "$r" "$c" >/dev/null 2>&1
  run_fn "$c" check_submodules_clean
  assert_eq 0 "$C_RC" "uninitialized submodule accepted"
}

test_check_tools() {
  local bin="$TEST_ROOT/tools.bin" only rc missing
  make_fake_bin "$bin"
  ln -sf "$(command -v git)" "$bin/git"
  rc=$(PATH="$bin" check_tools >/dev/null 2>&1; echo $?)
  assert_eq 0 "$rc" "tools: all present"
  for missing in claude codex git; do
    only="$TEST_ROOT/tools.no-$missing"
    mkdir -p "$only"
    for t in claude codex git; do
      [ "$t" = "$missing" ] || ln -sf "$bin/$t" "$only/$t"
    done
    rc=$(PATH="$only" check_tools 2>"$TEST_ROOT/tools.err" >/dev/null; echo $?)
    assert_eq 2 "$rc" "tools: $missing missing -> 2"
    assert_true "tools: $missing named in stderr" "$(grep -q "$missing" "$TEST_ROOT/tools.err"; echo $?)"
  done
  mkdir -p "$TEST_ROOT/empty.scripts"
  rc=$(PATH="$bin" SDD_LOOP_SCRIPT_DIR="$TEST_ROOT/empty.scripts" check_tools >/dev/null 2>&1; echo $?)
  assert_eq 2 "$rc" "tools: run-tests.sh missing -> 2"
}

export TMPDIR="$TEST_ROOT"

test_args_defaults
test_args_all_flags
test_args_normalizes_leading_zeros
test_args_rejects
test_help_states_bypass_permissions
test_sourcing_runs_nothing
test_plan_path_accepted
test_plan_path_refused
test_plan_path_dotdot_through_symlink
test_plan_symlink_target_trailing_newline
test_resolve_review_base
test_check_repo_state_ok
test_check_repo_state_refused
test_ambiguous_branch_tag
test_submodules
test_check_tools

# drive <dir> <code>: runs <code> in a fresh bash that sources the script, from <dir>.
# Sets D_OUT, D_ERR (stdout/stderr) and D_RC.
drive() {
  local dir="$1" code="$2"
  D_OUT=$(cd "$dir" && bash -c ". \"$SCRIPT\"; $code" 2>"$TEST_ROOT/drive.err")
  D_RC=$?
  D_ERR=$(cat "$TEST_ROOT/drive.err")
}
test_lock() {
  local r lock wt
  r=$(mk_loop_repo); lock="$r/.git/sdd-verify-revise-loop.lock"
  drive "$r" 'acquire_lock /x/plan-1-PLAN.md; echo "rc=$?"; echo "$LOCK_DIR"'
  assert_eq "rc=0" "$(printf '%s\n' "$D_OUT" | sed -n 1p)" "lock: acquired"
  assert_true "lock: dir exists" "$([ -d "$lock" ]; echo $?)"
  assert_true "lock: pid file" "$([ -s "$lock/pid" ]; echo $?)"
  assert_true "lock: start file" "$([ -s "$lock/started" ]; echo $?)"
  assert_eq "/x/plan-1-PLAN.md" "$(cat "$lock/plan")" "lock: plan file"
  # second acquire: refused with contents and recovery command
  drive "$r" 'acquire_lock /y/plan-1-PLAN.md'
  assert_eq 2 "$D_RC" "lock: second acquire refused"
  assert_eq "" "$D_OUT" "lock: refusal prints nothing on stdout"
  assert_true "lock: refusal shows contents" "$(printf '%s' "$D_ERR" | grep -q '/x/plan-1-PLAN.md'; echo $?)"
  assert_true "lock: refusal shows recovery" "$(printf '%s' "$D_ERR" | grep -qF "rm -r $lock"; echo $?)"
  # lock from a linked worktree of the same repo is refused
  wt="$TEST_ROOT/wt.$$"
  git -C "$r" worktree add -q -b feature/y "$wt" main >/dev/null 2>&1
  drive "$wt" 'acquire_lock /z/plan-1-PLAN.md'
  assert_eq 2 "$D_RC" "lock: linked worktree refused"
  # stale lock without metadata still refused
  rm -r "$lock"; mkdir "$lock"
  drive "$r" 'acquire_lock /y/plan-1-PLAN.md'
  assert_eq 2 "$D_RC" "lock: stale lock without metadata refused"
  assert_true "lock: stale lock left in place" "$([ -d "$lock" ]; echo $?)"
  rm -r "$lock"
  # release leaves a lock owned by another PID, removes our own
  drive "$r" 'acquire_lock /p-1-PLAN.md; echo 999999 > "$LOCK_DIR/pid"; release_lock'
  assert_true "lock: foreign-pid lock kept" "$([ -d "$lock" ]; echo $?)"
  rm -r "$lock"
  drive "$r" 'acquire_lock /p-1-PLAN.md; release_lock'
  assert_true "lock: own lock released" "$([ ! -e "$lock" ]; echo $?)"
}
test_tmp_and_run_id() {
  local r d
  r=$(mk_loop_repo)
  drive "$r" 'setup_tmp; stat -c %a "$TMP_DIR" 2>/dev/null || stat -f %Lp "$TMP_DIR"; echo "$TMP_DIR"'
  assert_eq "700" "$(printf '%s\n' "$D_OUT" | sed -n 1p)" "tmp: mode 700"
  d=$(printf '%s\n' "$D_OUT" | sed -n 2p)
  assert_true "tmp: survives without trap (sourced helper only)" "$([ -d "$d" ]; echo $?)"
  rm -rf "$d"
  drive "$r" 'init_run_id; echo "$RUN_ID"; echo "$$"'
  assert_eq "$(printf '%s\n' "$D_OUT" | sed -n 2p)" "$(printf '%s\n' "$D_OUT" | sed -n 1p | sed 's/.*-//')" "run id: ends with pid"
  assert_true "run id: timestamp prefix" "$(printf '%s\n' "$D_OUT" | sed -n 1p | grep -Eq '^[0-9]{8}T[0-9]{6}Z-[0-9]+$'; echo $?)"
  drive "$r" 'RUN_ID=abc; REPORT_PATH=/r/report.md; emit_run'
  assert_eq "SDD-LOOP-RUN: abc /r/report.md" "$D_OUT" "emit_run: single line"
}
test_finalize() {
  local r lock tmpf code
  r=$(mk_loop_repo); lock="$r/.git/sdd-verify-revise-loop.lock"
  tmpf="$TEST_ROOT/tmpdir.path"
  # success path
  drive "$r" 'RUN_ID=rid1; acquire_lock /p-1-PLAN.md; setup_tmp; install_traps; echo "$TMP_DIR" > "'"$tmpf"'"; finalize 0 done verify'
  assert_eq 0 "$D_RC" "finalize: exit code 0"
  assert_eq "SDD-LOOP-EXIT: rid1 0" "$D_OUT" "finalize: only EXIT line on stdout"
  assert_true "finalize: tmp removed (success)" "$([ ! -e "$(cat "$tmpf")" ]; echo $?)"
  assert_true "finalize: lock released" "$([ ! -e "$lock" ]; echo $?)"
  # error path
  drive "$r" 'RUN_ID=rid2; acquire_lock /p-1-PLAN.md; setup_tmp; install_traps; echo "$TMP_DIR" > "'"$tmpf"'"; finalize 2 "bad thing" preflight 7'
  assert_eq 2 "$D_RC" "finalize error: exit code"
  assert_eq "SDD-LOOP-EXIT: rid2 2" "$D_OUT" "finalize error: EXIT line"
  assert_true "finalize error: tmp removed" "$([ ! -e "$(cat "$tmpf")" ]; echo $?)"
  assert_true "finalize error: lock released" "$([ ! -e "$lock" ]; echo $?)"
  # called twice (second call re-entered from the EXIT trap path): one EXIT line
  drive "$r" 'RUN_ID=rid3; acquire_lock /p-1-PLAN.md; setup_tmp; install_traps; trap "finalize 1 again verify" EXIT; finalize 1 first verify'
  assert_eq "SDD-LOOP-EXIT: rid3 1" "$D_OUT" "finalize twice: exactly one EXIT line"
  # re-entry guard while finalizing
  drive "$r" 'RUN_ID=rid4; acquire_lock /p-1-PLAN.md; setup_tmp; install_traps; record_stop() { finalize 1 inner verify; echo reentered-returned >&2; }; finalize 0 done verify'
  assert_eq "SDD-LOOP-EXIT: rid4 0" "$D_OUT" "finalize re-entry: one EXIT line, first code wins"
  # TERM path
  drive "$r" 'RUN_ID=rid5; acquire_lock /p-1-PLAN.md; setup_tmp; install_traps; echo "$TMP_DIR" > "'"$tmpf"'"; kill -TERM $$; sleep 1'
  assert_eq 143 "$D_RC" "finalize TERM: exit 143"
  assert_eq "SDD-LOOP-EXIT: rid5 143" "$D_OUT" "finalize TERM: EXIT line"
  assert_true "finalize TERM: tmp removed" "$([ ! -e "$(cat "$tmpf")" ]; echo $?)"
  assert_true "finalize TERM: lock released" "$([ ! -e "$lock" ]; echo $?)"
  # unexpected exit without finalize still cleans up and reports once
  drive "$r" 'RUN_ID=rid6; acquire_lock /p-1-PLAN.md; setup_tmp; install_traps; echo "$TMP_DIR" > "'"$tmpf"'"; exit 0'
  assert_eq "SDD-LOOP-EXIT: rid6 2" "$D_OUT" "unexpected exit: reported as 2"
  assert_true "unexpected exit: tmp removed" "$([ ! -e "$(cat "$tmpf")" ]; echo $?)"
  assert_true "unexpected exit: lock released" "$([ ! -e "$lock" ]; echo $?)"
  code=$D_RC
  assert_eq 2 "$code" "unexpected exit: code 2"
}
test_lock
test_lock_refusal_command_quotes_path() {
  local sbx r lock cmd
  sbx="$TEST_ROOT/quote.$$"
  r="$sbx/a b;c\$d/repo"
  mkdir -p "$r" "$sbx/a" "$sbx/b" "$sbx/a b"
  : > "$sbx/a/keep"; : > "$sbx/b/keep"; : > "$sbx/a b/keep"
  ( cd "$r" && git init -q . ) >/dev/null 2>&1
  lock="$r/.git/sdd-verify-revise-loop.lock"
  drive "$r" 'acquire_lock /x/plan-1-PLAN.md'
  drive "$r" 'acquire_lock /y/plan-1-PLAN.md'
  assert_eq 2 "$D_RC" "lock quoting: second acquire refused"
  cmd=$(printf '%s\n' "$D_ERR" | sed -n 's/.*remove it with: \(rm -r .*\)$/\1/p')
  assert_true "lock quoting: recovery command printed" "$([ -n "$cmd" ]; echo $?)"
  ( cd "$sbx" && eval "$cmd" ) >/dev/null 2>&1
  assert_true "lock quoting: command removes the lock dir" "$([ ! -e "$lock" ]; echo $?)"
  assert_true "lock quoting: siblings untouched" "$([ -f "$sbx/a/keep" ] && [ -f "$sbx/b/keep" ] && [ -f "$sbx/a b/keep" ] && [ -d "$r/.git" ]; echo $?)"
  rm -rf "$sbx"
}
test_lock_refusal_command_quotes_path
test_acquire_lock_metadata_write_failure() {
  local r lock f
  r=$(mk_loop_repo); lock="$r/.git/sdd-verify-revise-loop.lock"
  for f in pid started plan; do
    # mkdir also pre-creates "$f" as a directory, so the metadata write to it fails
    drive "$r" 'mkdir() { command mkdir "$@" && command mkdir "$1/'"$f"'"; }; acquire_lock /x/plan-1-PLAN.md; rc=$?; echo "rc=$rc lock=[$LOCK_DIR]"; exit $rc'
    assert_eq 2 "$D_RC" "lock write failure ($f): status 2"
    assert_eq "rc=2 lock=[]" "$D_OUT" "lock write failure ($f): LOCK_DIR cleared"
    assert_true "lock write failure ($f): reason on stderr" "$([ -n "$D_ERR" ]; echo $?)"
    assert_true "lock write failure ($f): lock dir removed" "$([ ! -e "$lock" ]; echo $?)"
  done
}
test_acquire_lock_metadata_write_failure

test_tmp_and_run_id
test_finalize

# ---- Task 5: the report ----------------------------------------------------
RNAME='x-1-PLAN-VERIFY.md'
# rrun <dir> <code>: eval <code> in a subshell from <dir> with the report globals
# set (REPO_ROOT, REPORT_NAME, REPORT_PATH). Sets R2_OUT, R2_ERR, R2_RC.
rrun() {
  local dir="$1" code="$2"
  R2_OUT=$( ( cd "$dir" || exit 99
    REPO_ROOT=$(pwd -P); REPORT_NAME="$RNAME"; REPORT_PATH="$REPO_ROOT/$REPORT_NAME"
    eval "$code" ) 2>"$TEST_ROOT/rrun.err" )
  R2_RC=$?
  R2_ERR=$(cat "$TEST_ROOT/rrun.err")
}
HDR='PLAN_REL=docs/plan.md; MAX_ITER=3; TIMEOUT_MIN=4; TEST_TIMEOUT_MIN=5; BRANCH=feature/x; START_HEAD=abc123; DIRTY_FILE="$REPO_ROOT/dirty.lst"; RUN_ID=r1;'

test_report_set_path() {
  local r rp
  r=$(mk_loop_repo); rp=$(cd "$r" && pwd -P)
  mkdir -p "$r/docs"
  # next free file-id of the feature, next to the plan (the plan's own id is not reused)
  rrun "$r" 'PLAN_REL=docs/02-foo-4-PLAN.md; set_report_path "$REPO_ROOT/$PLAN_REL"; echo "$REPORT_NAME|$REPORT_PATH"'
  assert_eq "docs/02-foo-5-PLAN-VERIFY.md|$rp/docs/02-foo-5-PLAN-VERIFY.md" "$R2_OUT" "report path: plan id + 1, in the plan's directory"
  # the highest id among the feature's files wins; other features are ignored
  : > "$r/docs/02-foo-7-SPEC.md"; : > "$r/docs/03-foo-9-SPEC.md"; : > "$r/docs/02-foobar-12-SPEC.md"
  rrun "$r" 'PLAN_REL=docs/02-foo-4-PLAN.md; set_report_path "$REPO_ROOT/$PLAN_REL"; echo "$REPORT_NAME"'
  assert_eq "docs/02-foo-8-PLAN-VERIFY.md" "$R2_OUT" "report path: highest id of the feature + 1"
  # a report this plan already has (its Plan line) is reused, so runs append to it
  printf '# x\n\n- Plan: `docs/02-foo-4-PLAN.md`\n' > "$r/docs/02-foo-8-PLAN-VERIFY.md"
  rrun "$r" 'PLAN_REL=docs/02-foo-4-PLAN.md; set_report_path "$REPO_ROOT/$PLAN_REL"; echo "$REPORT_NAME"'
  assert_eq "docs/02-foo-8-PLAN-VERIFY.md" "$R2_OUT" "report path: existing report of the plan reused"
  # a report of another plan is not reused
  rrun "$r" 'PLAN_REL=docs/02-foo-6-PLAN.md; set_report_path "$REPO_ROOT/$PLAN_REL"; echo "$REPORT_NAME"'
  assert_eq "docs/02-foo-9-PLAN-VERIFY.md" "$R2_OUT" "report path: another plan's report not reused"
  # an issue plan keeps its -N
  rrun "$r" 'PLAN_REL=docs/02-foo-4-PLAN-2.md; set_report_path "$REPO_ROOT/$PLAN_REL"; echo "$REPORT_NAME"'
  assert_eq "docs/02-foo-9-PLAN-2-VERIFY.md" "$R2_OUT" "report path: PLAN-N plan"
}
test_report_path_check() {
  local r
  r=$(mk_loop_repo)
  rrun "$r" 'report_path_check'
  assert_eq 0 "$R2_RC" "path check: missing report ok"
  rrun "$r" 'echo a > "$REPORT_PATH"; report_path_check'
  assert_eq 0 "$R2_RC" "path check: regular file ok"
  # tracked and not ignored: allowed (the report is a normal versioned file)
  r=$(mk_loop_repo)
  rrun "$r" 'echo a > "$REPORT_NAME"; git add "$REPORT_NAME"; git commit -q -m t; report_path_check'
  assert_eq 0 "$R2_RC" "path check: tracked report allowed"
  # symlink
  r=$(mk_loop_repo)
  rrun "$r" 'echo a > t.txt; ln -s t.txt "$REPORT_NAME"; report_path_check'
  assert_eq 2 "$R2_RC" "path check: symlink refused"
  assert_true "path check: symlink reason" "$(printf '%s' "$R2_ERR" | grep -q 'symlink'; echo $?)"
  # directory
  r=$(mk_loop_repo)
  rrun "$r" 'mkdir "$REPORT_NAME"; report_path_check'
  assert_eq 2 "$R2_RC" "path check: directory refused"
  assert_true "path check: directory reason" "$(printf '%s' "$R2_ERR" | grep -q 'regular file'; echo $?)"
  # hardlink
  r=$(mk_loop_repo)
  rrun "$r" 'echo a > "$REPORT_NAME"; ln "$REPORT_NAME" other.lnk; report_path_check'
  assert_eq 2 "$R2_RC" "path check: hard link refused"
  assert_true "path check: hard link reason" "$(printf '%s' "$R2_ERR" | grep -q 'link count'; echo $?)"
}
test_report_write() {
  local r before
  r=$(mk_loop_repo)
  # inode swap between two writes
  rrun "$r" 'RUN_ID=r; report_write one; echo z > n.tmp; mv n.tmp "$REPORT_NAME"; report_write two; echo notreached'
  assert_eq 2 "$R2_RC" "write: inode swap exits 2"
  assert_eq "SDD-LOOP-EXIT: r 2" "$R2_OUT" "write: inode swap, only EXIT line"
  assert_true "write: inode swap reason" "$(printf '%s' "$R2_ERR" | grep -q 'changed'; echo $?)"
  assert_eq "z" "$(cat "$r/$RNAME")" "write: swapped file untouched"
  # plain appends keep order, text taken verbatim
  r=$(mk_loop_repo)
  rrun "$r" 'report_write "first line"; report_write "second line"; cat "$REPORT_PATH"'
  assert_eq "first line
second line" "$R2_OUT" "write: appends in order"
  # unwritable report -> status 2 and a reason on stderr
  if [ "$(id -u)" != 0 ]; then
    r=$(mk_loop_repo)
    : > "$r/$RNAME"; chmod 444 "$r/$RNAME"
    rrun "$r" 'RUN_ID=r; report_write hi; echo notreached'
    assert_eq 2 "$R2_RC" "write: unwritable report exits 2"
    assert_eq "SDD-LOOP-EXIT: r 2" "$R2_OUT" "write: unwritable, only EXIT line"
    assert_true "write: unwritable reason on stderr" "$(printf '%s' "$R2_ERR" | grep -qi 'report'; echo $?)"
    chmod 644 "$r/$RNAME"
  fi
  # append-only across runs
  r=$(mk_loop_repo)
  printf 'a.txt\n' > "$r/dirty.lst"
  rrun "$r" "$HDR"' report_run_header; cp "$REPORT_PATH" first.copy'
  before=$(wc -c < "$r/first.copy" | tr -d ' ')
  rrun "$r" "$HDR"' RUN_ID=r2; report_run_header'
  assert_eq 2 "$(grep -c '^## Run ' "$r/$RNAME")" "append: two Run sections"
  assert_eq "$(cat "$r/first.copy")" "$(head -c "$before" "$r/$RNAME")" "append: first run untouched"
}
test_md_inline() {
  rrun . 'md_inline plain'
  assert_eq '`plain`' "$R2_OUT" "md_inline: plain"
  rrun . 'md_inline "# x"'
  assert_eq '`# x`' "$R2_OUT" "md_inline: heading text is inline code"
  rrun . 'md_inline "$(printf "\n## y")"'
  assert_eq '`## y`' "$R2_OUT" "md_inline: newline stripped"
  rrun . 'md_inline "$(printf "a\001b\033[0m")"'
  assert_eq '`ab[0m`' "$R2_OUT" "md_inline: control chars stripped"
  rrun . 'md_inline "a\`b"'
  assert_eq '`` a`b ``' "$R2_OUT" "md_inline: backtick uses a longer fence"
  rrun . 'md_inline ""'
  assert_eq '` `' "$R2_OUT" "md_inline: empty"
}
test_diag_excerpt() {
  local f n
  f="$TEST_ROOT/diag.txt"
  rrun . 'i=1; while [ $i -le 100 ]; do echo "line $i"; i=$((i+1)); done > "'"$f"'"; diag_excerpt "'"$f"'"'
  assert_eq 20 "$(printf '%s\n' "$R2_OUT" | wc -l | tr -d ' ')" "diag: at most 20 lines"
  assert_eq "    line 1" "$(printf '%s\n' "$R2_OUT" | sed -n 1p)" "diag: indented by 4 spaces"
  rrun . 'i=0; while [ $i -lt 5000 ]; do printf x; i=$((i+1)); done > "'"$f"'"; diag_excerpt "'"$f"'" | wc -c'
  n=$(printf '%s' "$R2_OUT" | tr -d ' ')
  assert_true "diag: at most 2 KB" "$([ "$n" -le 2048 ]; echo $?)"
  assert_true "diag: not empty" "$([ "$n" -gt 100 ]; echo $?)"
  printf 'a\001b\rc\033[31md\n' > "$f"
  rrun . 'diag_excerpt "'"$f"'"'
  assert_eq "    abc[31md" "$R2_OUT" "diag: control chars stripped"
  printf '# not a heading\n' > "$f"
  rrun . 'diag_excerpt "'"$f"'"'
  assert_eq "    # not a heading" "$R2_OUT" "diag: heading text stays inside the indented block"
  rrun . 'diag_excerpt /nonexistent/file; echo rc=$?'
  assert_eq "rc=0" "$R2_OUT" "diag: missing file prints nothing"
}
test_report_header_iteration_stop() {
  local r rep f
  r=$(mk_loop_repo); rep="$r/$RNAME"
  printf 'a.txt\nb c.txt\n' > "$r/dirty.lst"
  rrun "$r" "$HDR"' report_run_header'
  assert_true "header: run heading" "$(grep -q '^## Run r1$' "$rep"; echo $?)"
  assert_true "header: plan" "$(grep -qF 'docs/plan.md' "$rep"; echo $?)"
  assert_true "header: options" "$(grep -qF -e '--max 3' -e '--timeout 4' "$rep"; echo $?)"
  assert_true "header: test-timeout" "$(grep -qF -e '--test-timeout 5' "$rep"; echo $?)"
  assert_true "header: branch" "$(grep -qF 'feature/x' "$rep"; echo $?)"
  assert_true "header: start HEAD" "$(grep -qF 'abc123' "$rep"; echo $?)"
  assert_true "header: dirty path 1" "$(grep -qF 'a.txt' "$rep"; echo $?)"
  assert_true "header: dirty path with space" "$(grep -qF 'b c.txt' "$rep"; echo $?)"
  # no dirty paths
  r=$(mk_loop_repo); rep="$r/$RNAME"; : > "$r/dirty.lst"
  rrun "$r" "$HDR"' report_run_header'
  assert_true "header: no dirty paths says none" "$(grep -qx '  - none' "$rep"; echo $?)"
  # iteration with heading-injection attempts in titles
  f="$r/blocking.lst"
  printf 'P1\tk1\t# x\nP2\tk2\tfirst\n## y\n' > "$f"
  printf 'P3\tk3\tnice to have\n' > "$r/p3.lst"
  printf 'src/a.sh\nsrc/b.sh\n' > "$r/changed.lst"
  rrun "$r" "$HDR"' report_iteration 1 sess-uuid REVISE REVISE "'"$f"'" "'"$r"'/p3.lst" "fixed 1 / not real 0 / total 1" "'"$r"'/changed.lst" "VERDICT: PASS (/run/dir)"'
  assert_eq 0 "$R2_RC" "iteration: ok"
  assert_true "iteration: heading" "$(grep -q '^### Iteration 1$' "$rep"; echo $?)"
  assert_true "iteration: session id" "$(grep -qF 'sess-uuid' "$rep"; echo $?)"
  assert_true "iteration: blocking key" "$(grep -qF 'k1' "$rep"; echo $?)"
  assert_true "iteration: p3 listed" "$(grep -qF 'nice to have' "$rep"; echo $?)"
  assert_true "iteration: changed path" "$(grep -qF 'src/b.sh' "$rep"; echo $?)"
  assert_true "iteration: revise result" "$(grep -qF 'fixed 1 / not real 0 / total 1' "$rep"; echo $?)"
  assert_true "iteration: test result" "$(grep -qF 'VERDICT: PASS' "$rep"; echo $?)"
  assert_eq 2 "$(grep -c '^#' "$rep")" "iteration: no injected headings (only Run + Iteration)"
  # stop: failure, with unverified note, changed paths and diagnostics
  printf 'oops\nsecond\n' > "$r/err.txt"
  printf 'src/c.sh\n' > "$r/unv.lst"
  rrun "$r" "$HDR"' UNVERIFIED_REVISE_K=2; UNVERIFIED_CHANGED_FILE="'"$r"'/unv.lst"; report_stop "tests failed" tests 1 7 "'"$r"'/err.txt"'
  assert_eq 0 "$R2_RC" "stop: ok"
  assert_true "stop: heading" "$(grep -q '^### Stop: ' "$rep"; echo $?)"
  assert_true "stop: reason" "$(grep -qF 'tests failed' "$rep"; echo $?)"
  assert_true "stop: phase" "$(grep -qF 'tests' "$rep"; echo $?)"
  assert_true "stop: child status" "$(grep -qF '7' "$rep"; echo $?)"
  assert_true "stop: diagnostics indented" "$(grep -qx '    oops' "$rep"; echo $?)"
  assert_true "stop: unverified note" "$(grep -qF 'remaining issues = last verified findings (iteration 2); changes since revise 2 started are unverified' "$rep"; echo $?)"
  assert_true "stop: unverified paths" "$(grep -qF 'src/c.sh' "$rep"; echo $?)"
  # stop: heading injection via the reason
  rrun "$r" "$HDR"' report_stop "$(printf "x\n## evil")" verify 1'
  assert_eq 0 "$(grep -c '^## evil' "$rep")" "stop: reason cannot start a heading"
  # stop: success lists manual checks, no unverified note
  r=$(mk_loop_repo); rep="$r/$RNAME"
  printf 'check the UI\n' > "$r/manual.lst"
  rrun "$r" "$HDR"' MANUAL_CHECKS_FILE="'"$r"'/manual.lst"; report_stop "clean verify" verify 0'
  assert_true "stop success: manual checks" "$(grep -qF 'check the UI' "$rep"; echo $?)"
  assert_false "stop success: no unverified note" "$(grep -qF 'are unverified' "$rep"; echo $?)"
}
test_record_stop_via_finalize() {
  local r rep
  r=$(mk_loop_repo); rep="$r/$RNAME"; : > "$r/dirty.lst"
  rrun "$r" 'RUN_ID=r9; finalize 2 "early stop" preflight'
  assert_eq "SDD-LOOP-EXIT: r9 2" "$R2_OUT" "record_stop: finalize before header, one EXIT line"
  assert_true "record_stop: nothing written before the run header" "$([ ! -e "$rep" ]; echo $?)"
  rrun "$r" "$HDR"' report_run_header; finalize 1 "max iterations reached" verify 3'
  assert_eq 1 "$R2_RC" "record_stop: exit code kept"
  assert_true "record_stop: stop section written" "$(grep -q '^### Stop: ' "$rep"; echo $?)"
  assert_true "record_stop: reason in report" "$(grep -qF 'max iterations reached' "$rep"; echo $?)"
}
test_install_traps_no_hup() {
  assert_false "install_traps: no HUP trap" "$(declare -f install_traps | grep -q 'HUP'; echo $?)"
  assert_false "no LOCK_PID variable" "$(grep -q 'LOCK_PID' "$SCRIPT"; echo $?)"
}
test_report_set_path
test_report_path_check
test_report_write
test_md_inline
test_diag_excerpt
test_report_header_iteration_stop
test_record_stop_via_finalize
test_install_traps_no_hup

# ---- Test commands, manual checks, runner call (Task 6) ----------------------

# mkplan <name> <text...>: writes <text> (printf %b-free, literal) into $TEST_ROOT/plans/<name>.
mkplan() {
  mkdir -p "$TEST_ROOT/plans"
  printf '%s' "$2" > "$TEST_ROOT/plans/$1"
  printf '%s\n' "$TEST_ROOT/plans/$1"
}
# xtc <plan>: runs extract_test_commands; sets X_RC, X_ERR, X_FEATURE (file content), X_FULL.
xtc() {
  local ef="$TEST_ROOT/xtc.err" vf="$TEST_ROOT/xtc.vars"
  TMP_DIR=$(mktemp -d "$TEST_ROOT/xtmp.XXXXXX")
  ( extract_test_commands "$1" 2>"$ef"; rc=$?
    { printf '%s\n' "$rc"; printf '%s\n' "${FEATURE_CMDS_FILE:-}"; printf '%s' "${FULL_CMD:-}"; } > "$vf"
    exit "$rc" ) >/dev/null 2>&1
  X_RC=$(sed -n 1p "$vf")
  X_ERR=$(cat "$ef")
  local ff; ff=$(sed -n 2p "$vf")
  X_FEATURE=""; [ -n "$ff" ] && [ -f "$ff" ] && X_FEATURE=$(cat "$ff")
  X_FULL=$(sed -n '3,$p' "$vf")
}
GOODPLAN='# P

## Test Commands

- **Feature tests:** `bash a.sh`, `bash b.sh`
- **Full suite:** `bash all.sh`

## Other
'
test_extract_real_plan() {
  local real="$TESTS_DIR/../../../../docs/01-test-runner-script-3-PLAN.md"
  xtc "$real"
  assert_eq 0 "$X_RC" "real plan: parses"
  assert_eq "bash plugins/spec-driven-development/scripts/tests/run-tests.test.sh && bash plugins/spec-driven-development/scripts/tests/skill-text.test.sh" "$X_FEATURE" "real plan: feature command (one segment)"
  case "$X_FULL" in
    'for t in plugins/*/scripts/tests/test_*.sh'*'|| exit 1; done') assert_eq 0 0 "real plan: full command" ;;
    *) assert_eq "for-loop" "$X_FULL" "real plan: full command" ;;
  esac
}
test_extract_ok_variants() {
  local p
  xtc "$(mkplan good.md "$GOODPLAN")"
  assert_eq 0 "$X_RC" "good: status"
  assert_eq "bash a.sh
bash b.sh" "$X_FEATURE" "good: two feature segments"
  assert_eq "bash all.sh" "$X_FULL" "good: full"
  # CRLF
  p=$(mkplan crlf.md "$(printf '## Test Commands\r\n\r\n- **Feature tests:** `x one`\r\n- **Full suite:** `y two`\r\n')")
  xtc "$p"
  assert_eq 0 "$X_RC" "crlf: status"
  assert_eq "x one" "$X_FEATURE" "crlf: no CR in feature"
  assert_eq "y two" "$X_FULL" "crlf: no CR in full"
  # no trailing newline, section last
  p=$(mkplan nonl.md "$(printf '## Test Commands\n- **Feature tests:** `x`\n- **Full suite:** `y`')")
  xtc "$p"
  assert_eq 0 "$X_RC" "no trailing newline: status"
  assert_eq "y" "$X_FULL" "no trailing newline: full"
  # trailing prose after the Full segment is not a segment
  p=$(mkplan prose.md "$(printf '## Test Commands\n- **Feature tests:** `x`\n- **Full suite:** `y` (all of it, confirmed)\n')")
  xtc "$p"
  assert_eq "y" "$X_FULL" "prose after segment ignored"
  # shell metacharacters stay byte for byte and are not expanded
  p=$(mkplan meta.md "$(printf '%s\n' '## Test Commands' '- **Feature tests:** `a | b && c "d" '"'"'e'"'"' $HOME` `echo $(id)`' '- **Full suite:** `true`')")
  xtc "$p"
  assert_eq 0 "$X_RC" "meta: status"
  assert_eq 'a | b && c "d" '"'"'e'"'"' $HOME
echo $(id)' "$X_FEATURE" "meta: feature commands byte for byte"
}
test_extract_label_separator() {
  local T; T=$(printf '\t')
  xtc "$(mkplan ls1.md "## Test Commands
- **Feature tests:** \`x\`
- **Full suite:** \`y\`
- **Full suite:**${T}\`echo two\`
")"; assert_eq 2 "$X_RC" "duplicate Full suite with TAB separator"
  xtc "$(mkplan ls2.md "## Test Commands
- **Feature tests:** \`x\`
- **Feature tests:**${T}\`x2\`
- **Full suite:** \`y\`
")"; assert_eq 2 "$X_RC" "duplicate Feature tests with TAB separator"
  xtc "$(mkplan ls3.md "## Test Commands
- **Feature tests:** \`x\`
- **Full suite:** \`y\`
- **Full suite:**\`y2\`
")"; assert_eq 2 "$X_RC" "duplicate Full suite, label directly followed by a backtick"
  xtc "$(mkplan ls4.md "## Test Commands
- **Feature tests:**\`x\`
- **Full suite:** \`y\`
")"; assert_eq 2 "$X_RC" "sole Feature tests label without a space is rejected"
  xtc "$(mkplan ls5.md "## Test Commands
- **Feature tests:** \`x\`
- **Full suite:**${T}\`y\`
")"; assert_eq 2 "$X_RC" "sole Full suite label with TAB is rejected"
}
test_extract_rejects_incomplete_annotation() {
  _ann_plan() { mkplan "ann$1.md" "## Test Commands
- **Feature tests:** $2
- **Full suite:** \`y\`
"; }
  xtc "$(_ann_plan 1 '`npm test` (unit tests)')"
  assert_eq 0 "$X_RC" "annotation: one complete note accepted"
  assert_eq "npm test" "$X_FEATURE" "annotation: command kept"
  xtc "$(_ann_plan 2 '`a`, `b` (both unit)')"
  assert_eq 0 "$X_RC" "annotation: note after second command accepted"
  assert_eq "a
b" "$X_FEATURE" "annotation: both commands kept"
  xtc "$(_ann_plan 3 '`npm test` (unit tests) && npm run integration')"
  assert_eq 2 "$X_RC" "annotation: note followed by && other rejected"
  xtc "$(_ann_plan 4 '`npm test` (unclosed')"
  assert_eq 2 "$X_RC" "annotation: unclosed note rejected"
  xtc "$(_ann_plan 5 '`a`, `b` (note) trailing')"
  assert_eq 2 "$X_RC" "annotation: text after note on second command rejected"
  xtc "$(_ann_plan 6 '`a` (one) (two)')"
  assert_eq 2 "$X_RC" "annotation: two parenthesized groups rejected (exactly one note)"
  xtc "$(_ann_plan 11 '`a` (note) && b (x)')"
  assert_eq 2 "$X_RC" "annotation: note && other (x) rejected"
  xtc "$(_ann_plan 12 '`a` (note) ; b (x)')"
  assert_eq 2 "$X_RC" "annotation: note ; other (x) rejected"
  xtc "$(_ann_plan 7 '`a` (note) ; b')"
  assert_eq 2 "$X_RC" "annotation: note followed by ; other rejected"
  xtc "$(_ann_plan 8 '`a` note)')"
  assert_eq 2 "$X_RC" "annotation: no opening paren rejected"
  xtc "$(_ann_plan 10 '`a` (note).')"
  assert_eq 0 "$X_RC" "annotation: note with a final period accepted"
  xtc "$(_ann_plan 9 '`a` (note) `b`')"
  assert_eq 2 "$X_RC" "annotation: note between commands rejected"
}
test_extract_malformed() {
  local base='- **Feature tests:** `x`
- **Full suite:** `y`
'
  xtc "$(mkplan m1.md "# P
$base")"; assert_eq 2 "$X_RC" "no section"
  xtc "$(mkplan m2.md "## Test Commands
$base
## Test Commands
$base")"; assert_eq 2 "$X_RC" "duplicated section"
  xtc "$(mkplan m3.md "## Test Commands
- **Feature tests:** \`x\`
- **Feature tests:** \`x2\`
- **Full suite:** \`y\`
")"; assert_eq 2 "$X_RC" "duplicate Feature entry"
  xtc "$(mkplan m4.md "## Test Commands
- **Feature tests:** \`x\`
- **Full suite:** \`y\`
- **Full suite:** \`y2\`
")"; assert_eq 2 "$X_RC" "duplicate Full entry"
  xtc "$(mkplan m5.md "## Test Commands
- **Full suite:** \`y\`
")"; assert_eq 2 "$X_RC" "missing Feature entry"
  xtc "$(mkplan m6.md "## Test Commands
- **Feature tests:** \`x\`
")"; assert_eq 2 "$X_RC" "missing Full entry"
  xtc "$(mkplan m7.md "## Test Commands
- **Feature tests:** \`x\`
  \`more\`
- **Full suite:** \`y\`
")"; assert_eq 2 "$X_RC" "continuation under Feature"
  xtc "$(mkplan m8.md "## Test Commands
- **Feature tests:** \`x\`
- **Full suite:** \`y\`
    \`z\`
")"; assert_eq 2 "$X_RC" "continuation under Full"
  xtc "$(mkplan m9.md "## Test Commands
- **Feature tests:** \`x\`
- **Full suite:** \`y\` \`z\`
")"; assert_eq 2 "$X_RC" "Full with two segments"
  xtc "$(mkplan m10.md "## Test Commands
- **Feature tests:** none
- **Full suite:** \`y\`
")"; assert_eq 2 "$X_RC" "Feature with no segment"
  xtc "$(mkplan m11.md "## Test Commands
- **Feature tests:** \`x\`
- **Full suite:** none
")"; assert_eq 2 "$X_RC" "Full with no segment"
  xtc "$(mkplan m12.md "## Test Commands
- **Feature tests:** \`x\` \`  \`
- **Full suite:** \`y\`
")"; assert_eq 2 "$X_RC" "blank Feature command"
  xtc "$(mkplan m13.md "## Test Commands
- **Feature tests:** \`x\`
- **Full suite:** \`<full suite command>\`
")"; assert_eq 2 "$X_RC" "placeholder Full"
  xtc "$(mkplan m14.md "## Test Commands
- **Feature tests:** \`<cmd>\`
- **Full suite:** \`y\`
")"; assert_eq 2 "$X_RC" "placeholder Feature"
  xtc "$(mkplan m15.md "## Test Commands
- **Feature tests:** \`TO CONFIRM\`
- **Full suite:** \`y\`
")"; assert_eq 2 "$X_RC" "TO CONFIRM Feature"
  xtc "$(mkplan m16.md "## Test Commands
- **Feature tests:** \`x\`
- **Full suite:** \`TO CONFIRM\`
")"; assert_eq 2 "$X_RC" "TO CONFIRM Full"
  xtc "$(mkplan m17.md "## Test Commands
- **Feature tests:** \`x
- **Full suite:** \`y\`
")"; assert_eq 2 "$X_RC" "unbalanced backtick"
  # a redirect is not a placeholder
  xtc "$(mkplan m18.md "## Test Commands
- **Feature tests:** \`cat < in > out\`
- **Full suite:** \`y\`
")"; assert_eq 0 "$X_RC" "redirects are not placeholders"
  # R24: trailing text, junk between segments and column-0 continuation lines
  xtc "$(mkplan r24a.md "## Test Commands
- **Feature tests:** \`echo one\` \\
\`echo two\`
- **Full suite:** \`y\`
")"; assert_eq 2 "$X_RC" "r24: trailing backslash + column-0 command line"
  assert_eq "" "$X_FEATURE" "r24: nothing extracted from continued entry"
  xtc "$(mkplan r24b.md "## Test Commands
- **Feature tests:** \`x\` trailing junk
- **Full suite:** \`y\`
")"; assert_eq 2 "$X_RC" "r24: junk after last Feature segment"
  xtc "$(mkplan r24c.md "## Test Commands
- **Feature tests:** \`x\`
- **Full suite:** \`y\` \\
")"; assert_eq 2 "$X_RC" "r24: trailing backslash after Full segment"
  xtc "$(mkplan r24d.md "## Test Commands
- **Feature tests:** \`x\` junk \`y\`
- **Full suite:** \`z\`
")"; assert_eq 2 "$X_RC" "r24: junk between segments"
  xtc "$(mkplan r24e.md "## Test Commands
- **Feature tests:** \`x\`
column zero text
- **Full suite:** \`y\`
")"; assert_eq 2 "$X_RC" "r24: column-0 continuation line"
  xtc "$(mkplan r24f.md "## Test Commands
- **Feature tests:** \`x\`, \`y\` ,  \`z\`

Some prose after a blank line.
- **Full suite:** \`w\`
")"; assert_eq 0 "$X_RC" "r24: comma separated segments and prose after blank line pass"
  assert_eq "x
y
z" "$X_FEATURE" "r24: comma separated segments extracted"
  xtc "$TEST_ROOT/plans/m1.md"
  assert_true "invalid: error names the problem" "$(printf '%s' "$X_ERR" | grep -q 'Test Commands'; echo $?)"
}
test_extract_manual_checks() {
  local p out
  p=$(mkplan mc1.md '# P

## Manual verification (extra)

Check A.
- Check B

## Next

Not this.
')
  out=$(extract_manual_checks "$p")
  assert_true "manual: includes check A" "$(printf '%s\n' "$out" | grep -qx 'Check A.'; echo $?)"
  assert_true "manual: includes check B" "$(printf '%s\n' "$out" | grep -qx -- '- Check B'; echo $?)"
  assert_false "manual: stops at next heading" "$(printf '%s\n' "$out" | grep -q 'Not this'; echo $?)"
  assert_false "manual: heading line excluded" "$(printf '%s\n' "$out" | grep -q 'Manual verification'; echo $?)"
  p=$(mkplan mc2.md "$(printf '## Manual verification\r\nCheck C\r\n')")
  out=$(extract_manual_checks "$p")
  assert_eq "Check C" "$(printf '%s\n' "$out" | grep -v '^$')" "manual: CRLF stripped, last section, no trailing newline issue"
  p=$(mkplan mc3.md '## Manual verification
last line without newline')
  out=$(extract_manual_checks "$p")
  assert_true "manual: no trailing newline" "$(printf '%s\n' "$out" | grep -qx 'last line without newline'; echo $?)"
  p=$(mkplan mc4.md '## Other
text
')
  assert_eq "no manual verification section in the plan" "$(extract_manual_checks "$p")" "manual: absent section"
  p=$(mkplan mc5.md '## Manuals
text
')
  assert_eq "no manual verification section in the plan" "$(extract_manual_checks "$p")" "manual: similar heading is not matched"
  assert_true "manual: real plan" "$(extract_manual_checks "$TESTS_DIR/../../../../docs/01-test-runner-script-3-PLAN.md" | grep -q 'throwaway repo'; echo $?)"
  p=$(mkplan mc6.md '# P

```markdown
## Manual verification
Fake check.
```

## Manual verification

Real check.
')
  out=$(extract_manual_checks "$p")
  assert_true "manual: fenced example before real section ignored (real kept)" "$(printf '%s\n' "$out" | grep -qx 'Real check.'; echo $?)"
  assert_false "manual: fenced example heading content not returned" "$(printf '%s\n' "$out" | grep -q 'Fake check'; echo $?)"
  p=$(mkplan mc7.md '## Manual verification

Check X.

```
## not a heading
Check Y.
```

Check Z.

## Next

Not this.
')
  out=$(extract_manual_checks "$p")
  assert_true "manual: fenced heading keeps fenced line" "$(printf '%s\n' "$out" | grep -qx '## not a heading'; echo $?)"
  assert_true "manual: fenced heading keeps line after fence" "$(printf '%s\n' "$out" | grep -qx 'Check Z.'; echo $?)"
  assert_false "manual: fenced heading still stops at real next" "$(printf '%s\n' "$out" | grep -q 'Not this'; echo $?)"
  p=$(mkplan mc8.md '## Manual verification

~~~
## not a heading
~~~

Check W.

## Next
x
')
  out=$(extract_manual_checks "$p")
  assert_true "manual: tilde fence keeps fenced line" "$(printf '%s\n' "$out" | grep -qx '## not a heading'; echo $?)"
  assert_true "manual: tilde fence keeps later line" "$(printf '%s\n' "$out" | grep -qx 'Check W.'; echo $?)"
}
test_write_commands_file() {
  local out="$TEST_ROOT/cmds.txt"
  FEATURE_CMDS_FILE="$TEST_ROOT/fc.txt"
  printf '%s\n' 'a | b && c "d" '"'"'e'"'"' $HOME' 'second' > "$FEATURE_CMDS_FILE"
  FULL_CMD='make all; echo "$X"'
  write_commands_file "$out"
  assert_eq 'feature: a | b && c "d" '"'"'e'"'"' $HOME
feature: second
full: make all; echo "$X"' "$(cat "$out")" "commands file: feature then full, byte for byte"
}
test_write_commands_file_fails_closed() {
  local out="$TEST_ROOT/cmds-fc.txt" rc src
  FULL_CMD='make all'
  rm -f "$out"; ACCEPTED_FEATURE_FILE="$TEST_ROOT/no-such-feature-file"
  write_commands_file "$out" 2>"$TEST_ROOT/wcf.err"; rc=$?
  assert_eq 2 "$rc" "commands file: missing Feature source returns 2"
  assert_true "commands file: missing source explains on stderr" "$([ -s "$TEST_ROOT/wcf.err" ]; echo $?)"
  assert_true "commands file: missing source leaves no usable file" "$([ ! -s "$out" ]; echo $?)"
  # a directory is unreadable as a file even for root
  src="$TEST_ROOT/feature-dir"; mkdir -p "$src"
  rm -f "$out"; ACCEPTED_FEATURE_FILE="$src"
  write_commands_file "$out" 2>/dev/null; rc=$?
  assert_eq 2 "$rc" "commands file: directory Feature source returns 2"
  assert_true "commands file: directory source leaves no usable file" "$([ ! -s "$out" ]; echo $?)"
  ACCEPTED_FEATURE_FILE=""
}
test_extract_write_failure_fails_closed() {
  local p rc
  p=$(mkplan wf.md "$GOODPLAN")
  TMP_DIR=$(mktemp -d "$TEST_ROOT/xtmp.XXXXXX")
  # the Feature file becomes /dev/full, so every write to it fails
  ( mktemp() { printf '/dev/full\n'; }
    extract_test_commands "$p" 2>"$TEST_ROOT/xwf.err" >/dev/null )
  rc=$?
  assert_eq 2 "$rc" "extract: failed Feature write returns 2"
  assert_true "extract: failed write explains on stderr" "$([ -s "$TEST_ROOT/xwf.err" ]; echo $?)"
}

# fake runner: prints $FAKE_RUNNER_OUT (a file), exits $FAKE_RUNNER_RC.
mk_fake_runner() {
  local dir="$1"
  mkdir -p "$dir"
  cat > "$dir/run-tests.sh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$1" > "${FAKE_RUNNER_ARG1:-/dev/null}" 2>/dev/null
cp "${@: -1}" "${FAKE_RUNNER_SAW:-/dev/null}" 2>/dev/null
cat "$FAKE_RUNNER_OUT"
exit "${FAKE_RUNNER_RC:-0}"
STUB
}
gate() { # gate <rc> <stdout-text>
  local d="$TEST_ROOT/fake-runner"
  mk_fake_runner "$d"
  printf '%s' "$2" > "$TEST_ROOT/fake.out"
  export FAKE_RUNNER_OUT="$TEST_ROOT/fake.out" FAKE_RUNNER_RC="$1" FAKE_RUNNER_SAW="$TEST_ROOT/fake.saw" FAKE_RUNNER_ARG1="$TEST_ROOT/fake.arg1"
  SDD_LOOP_SCRIPT_DIR="$d"
  TMP_DIR=$(mktemp -d "$TEST_ROOT/gtmp.XXXXXX")
  FEATURE_CMDS_FILE="$TEST_ROOT/fc.txt"; printf 'ft\n' > "$FEATURE_CMDS_FILE"
  FULL_CMD='fullcmd'
  run_tests_gate "$3"
}
test_run_tests_gate() {
  local saved="$SDD_LOOP_SCRIPT_DIR"
  gate 0 'RUN: /x/run1
PHASE A: PASS (1/1 commands passed)
VERDICT: PASS
' it1
  assert_eq PASS "$T_VERDICT" "gate: PASS"
  assert_eq /x/run1 "$T_RUNDIR" "gate: run dir"
  assert_eq 'feature: ft
full: fullcmd' "$(cat "$TEST_ROOT/fake.saw")" "gate: runner got the commands file"
  assert_eq "--skip-full" "$(cat "$TEST_ROOT/fake.arg1")" "gate: runner told to skip the full suite"
  gate 1 'RUN: /x/run2
VERDICT: FAIL
| VERDICT: PASS
' it2
  assert_eq FAIL "$T_VERDICT" "gate: FAIL (prefixed excerpt line ignored)"
  gate 3 'ERROR: boom
VERDICT: ERROR
' it3
  assert_eq ERROR "$T_VERDICT" "gate: ERROR"
  gate 0 'VERDICT: PASS
VERDICT: PASS
' it4
  assert_eq ERROR "$T_VERDICT" "gate: two VERDICT lines"
  gate 0 'VERDICT: PASS
VERDICT: FAIL
' it4b
  assert_eq ERROR "$T_VERDICT" "gate: conflicting VERDICT lines"
  gate 2 'VERDICT: PASS
' it5
  assert_eq ERROR "$T_VERDICT" "gate: exit 2"
  gate 0 'RUN: /x/run6
no verdict here
' it6
  assert_eq ERROR "$T_VERDICT" "gate: missing verdict"
  gate 0 'VERDICT: FAIL
' it7
  assert_eq ERROR "$T_VERDICT" "gate: verdict disagrees with exit code"
  gate 1 'VERDICT: PASS
' it8
  assert_eq ERROR "$T_VERDICT" "gate: exit 1 with PASS"
  gate 0 'prefix VERDICT: PASS
' it9
  assert_eq ERROR "$T_VERDICT" "gate: prefixed verdict is not a verdict"
  gate 0 'VERDICT: PASS' 'we/ird label'
  assert_eq PASS "$T_VERDICT" "gate: odd label sanitized, no trailing newline"
  SDD_LOOP_SCRIPT_DIR="$saved"
}
test_run_tests_gate_real_runner() {
  local d p
  d=$(mk_repo)
  TMP_DIR=$(mktemp -d "$TEST_ROOT/rtmp.XXXXXX")
  FEATURE_CMDS_FILE="$d/fc.txt"; printf 'true\nfalse\n' > "$FEATURE_CMDS_FILE"
  FULL_CMD='true'
  ( cd "$d" && TMPDIR="$TEST_ROOT" run_tests_gate real; printf '%s %s' "$T_VERDICT" "$T_RUNDIR" > "$d/res" )
  case "$(cat "$d/res")" in
    'FAIL '/*) assert_eq 0 0 "real runner: FAIL with a run dir" ;;
    *) assert_eq "FAIL /dir" "$(cat "$d/res")" "real runner: FAIL with a run dir" ;;
  esac
  printf 'true\n' > "$FEATURE_CMDS_FILE"
  ( cd "$d" && TMPDIR="$TEST_ROOT" run_tests_gate real2; printf '%s' "$T_VERDICT" > "$d/res" )
  assert_eq PASS "$(cat "$d/res")" "real runner: PASS"
}
# ---- change manifest ----
mk_mrepo() {
  local d
  d=$(mk_repo)
  git -C "$d" config user.email t@example.com
  git -C "$d" config user.name T
  git -C "$d" config commit.gpgsign false
  printf 'one\n' > "$d/a.txt"
  printf 'two\n' > "$d/b.txt"
  git -C "$d" add a.txt b.txt
  git -C "$d" commit -q -m init
  printf '%s\n' "$d"
}
mf() { ( cd "$1" && write_manifest "$2" ); }
# manifest_case <desc> <setup> <change>: the change must alter the manifest.
manifest_case() {
  local desc="$1" setup="$2" change="$3" d
  d=$(mk_mrepo)
  ( cd "$d" && eval "$setup" ) >/dev/null 2>&1
  mf "$d" "$TEST_ROOT/m1"; assert_eq 0 "$?" "manifest $desc: first write"
  ( cd "$d" && eval "$change" ) >/dev/null 2>&1
  mf "$d" "$TEST_ROOT/m2"; assert_eq 0 "$?" "manifest $desc: second write"
  if cmp -s "$TEST_ROOT/m1" "$TEST_ROOT/m2"; then
    assert_eq differ same "manifest $desc changes the manifest"
  else
    assert_eq 0 0 "manifest $desc changes the manifest"
  fi
}
test_manifest_basic() {
  local d
  d=$(mk_mrepo)
  mf "$d" "$TEST_ROOT/m1"; mf "$d" "$TEST_ROOT/m2"
  assert_true "identical state: same manifest" "$(cmp -s "$TEST_ROOT/m1" "$TEST_ROOT/m2"; echo $?)"
  printf 'x\n' > "$d/u.txt"
  mf "$d" "$TEST_ROOT/m1"; mf "$d" "$TEST_ROOT/m2"
  assert_true "identical dirty state: same manifest" "$(cmp -s "$TEST_ROOT/m1" "$TEST_ROOT/m2"; echo $?)"
  mkdir "$d/sub"
  ( cd "$d/sub" && write_manifest "$TEST_ROOT/m3" )
  rm "$d/u.txt"; rmdir "$d/sub"
  printf 'x\n' > "$d/u.txt"
  mf "$d" "$TEST_ROOT/m1"
  assert_true "manifest from a subdirectory equals root manifest" "$(cmp -s "$TEST_ROOT/m1" "$TEST_ROOT/m3"; echo $?)"
  manifest_case "edit" "" "echo more >> a.txt"
  manifest_case "mode change" "" "chmod +x a.txt"
  manifest_case "new untracked file" "" "echo n > new.txt"
  manifest_case "deletion" "" "rm a.txt"
  manifest_case "staging" "echo more >> a.txt" "git add a.txt"
  manifest_case "rename" "" "git mv a.txt c.txt"
  manifest_case "new commit" "" "git commit -q --allow-empty -m x"
  manifest_case "symlink retarget" "ln -s t1 l; git add l; git commit -q -m l" "rm l; ln -s t2 l"
  manifest_case "symlink target trailing newline" "ln -s t1 l; git add l; git commit -q -m l" "rm l; ln -s \$'t1\\n' l"
  manifest_case "untracked content edit" "echo n > new.txt" "echo m > new.txt"
}
test_manifest_filenames() {
  local d long hexlong
  d=$(mk_mrepo)
  printf 'x\n' > "$d/a b.txt"
  printf 'x\n' > "$d/$(printf 't\tab')"
  printf 'x\n' > "$d/$(printf 'nl\nx')"
  mf "$d" "$TEST_ROOT/m1"
  assert_eq 0 "$?" "special filenames: manifest ok"
  assert_eq 0 "$(grep -c -v '^[A-Z] ' "$TEST_ROOT/m1")" "special filenames: one line per record"
  long=$(printf 'a%.0s' $(seq 1 100))
  printf 'x\n' > "$d/$long"
  mf "$d" "$TEST_ROOT/m1"
  hexlong=$(printf '61%.0s' $(seq 1 100))
  assert_eq 0 "$(grep -c '\*' "$TEST_ROOT/m1")" "repeated blocks not collapsed"
  grep -q "$hexlong" "$TEST_ROOT/m1"
  assert_true "full repeated hex present" "$?"
}
test_manifest_bad_types() {
  local d rc
  d=$(mk_mrepo)
  # git does not list untracked FIFOs/sockets, so replace a tracked file.
  rm "$d/a.txt"; mkfifo "$d/a.txt"
  mf "$d" "$TEST_ROOT/m1" 2>/dev/null; rc=$?
  assert_eq 2 "$rc" "FIFO -> 2"
  rm "$d/a.txt"; git -C "$d" checkout -q a.txt
  if command -v python3 >/dev/null 2>&1; then
    rm "$d/a.txt"
    python3 -c 'import socket,sys; s=socket.socket(socket.AF_UNIX); s.bind(sys.argv[1])' "$d/a.txt" 2>/dev/null
    if [ -S "$d/a.txt" ]; then
      mf "$d" "$TEST_ROOT/m1" 2>/dev/null; rc=$?
      assert_eq 2 "$rc" "socket -> 2"
    fi
    rm -f "$d/a.txt"; git -C "$d" checkout -q a.txt
  fi
  mf "$d" "$TEST_ROOT/m1" 2>/dev/null; rc=$?
  assert_eq 0 "$rc" "clean again -> 0"
  # dirty submodule
  local s
  s=$(mk_mrepo)
  git -C "$d" -c protocol.file.allow=always submodule add -q "$s" subm >/dev/null 2>&1
  git -C "$d" commit -q -m sub
  mf "$d" "$TEST_ROOT/m1" 2>/dev/null; rc=$?
  assert_eq 0 "$rc" "clean submodule -> 0"
  echo dirt >> "$d/subm/a.txt"
  mf "$d" "$TEST_ROOT/m1" 2>/dev/null; rc=$?
  assert_eq 2 "$rc" "dirty submodule -> 2"
}
test_manifest_tracked_file_replaced_by_dir() {
  local d rc hp hc
  d=$(mk_mrepo)
  mkdir -p "$d/src"; printf 'p\n' > "$d/src/parser"
  git -C "$d" add src/parser; git -C "$d" commit -q -m parser
  mf "$d" "$TEST_ROOT/m1"
  rm "$d/src/parser"; mkdir "$d/src/parser"; printf 'x\n' > "$d/src/parser/index.js"
  mf "$d" "$TEST_ROOT/m2" 2>/dev/null; rc=$?
  assert_eq 0 "$rc" "file replaced by dir: manifest ok"
  hp=$(_vrl_hex "src/parser"); hc=$(_vrl_hex "src/parser/index.js")
  grep -qx "W $hp -" "$TEST_ROOT/m2"
  assert_true "file replaced by dir: deletion recorded" "$?"
  grep -q "^W $hc f " "$TEST_ROOT/m2"
  assert_true "file replaced by dir: child recorded as file" "$?"
  cmp -s "$TEST_ROOT/m1" "$TEST_ROOT/m2"
  assert_eq 1 "$?" "file replaced by dir: manifest differs from before"
}
test_manifest_changed_paths() {
  local d head out
  d=$(mk_mrepo)
  mf "$d" "$TEST_ROOT/m1"
  head=$(git -C "$d" rev-parse HEAD)
  echo more >> "$d/a.txt"
  echo n > "$d/n.txt"
  git -C "$d" add n.txt
  git -C "$d" commit -q -m n
  echo u > "$d/u.txt"
  mf "$d" "$TEST_ROOT/m2"
  out=$(cd "$d" && manifest_changed_paths "$TEST_ROOT/m1" "$TEST_ROOT/m2" "$head" | tr '\0' '\n')
  assert_eq "a.txt
n.txt
u.txt" "$out" "changed paths: edits, new commit and untracked"
  mf "$d" "$TEST_ROOT/m3"
  out=$(cd "$d" && manifest_changed_paths "$TEST_ROOT/m2" "$TEST_ROOT/m3" "$(git rev-parse HEAD)" | tr '\0' '\n')
  assert_eq "" "$out" "changed paths: none"
  mf "$d" "$TEST_ROOT/m1"
  printf 'x\n' > "$d/$(printf 'nl\nx')"
  mf "$d" "$TEST_ROOT/m2"
  ( cd "$d" && manifest_changed_paths "$TEST_ROOT/m1" "$TEST_ROOT/m2" "$(git rev-parse HEAD)" > "$TEST_ROOT/cp" )
  printf 'nl\nx\0' > "$TEST_ROOT/cp.exp"
  assert_true "changed paths: newline filename decoded" "$(cmp -s "$TEST_ROOT/cp" "$TEST_ROOT/cp.exp"; echo $?)"
}
# transition_case <setup> <change> -> sets TR_RC
transition_case() {
  local d
  d=$(mk_mrepo)
  ( cd "$d" && eval "$1" ) >/dev/null 2>&1
  mf "$d" "$TEST_ROOT/m1"
  ( cd "$d" && eval "$2" ) >/dev/null 2>&1
  mf "$d" "$TEST_ROOT/m2"
  manifest_verify_transition "$TEST_ROOT/m1" "$TEST_ROOT/m2"
  TR_RC=$?
}
test_manifest_transition() {
  transition_case "echo n > new.txt" ":"
  assert_eq 0 "$TR_RC" "transition: unchanged"
  transition_case "echo n > new.txt" "git add -N new.txt"
  assert_eq 0 "$TR_RC" "transition: git add -N accepted"
  transition_case "echo n > new.txt; echo m > two.txt" "git add -N new.txt two.txt"
  assert_eq 0 "$TR_RC" "transition: several -N accepted"
  transition_case "echo n > aaaaaaaaa; echo m > aaaaaaaab" "git add -N aaaaaaaaa aaaaaaaab"
  assert_eq 0 "$TR_RC" "transition: -N of digit-only-hex names accepted"
  transition_case "echo n > aaaaaaaaa; echo m > aaaaaaaab" "git add -N aaaaaaaaa aaaaaaaab; echo more >> aaaaaaaab"
  assert_eq 1 "$TR_RC" "transition: content change to digit-only-hex name rejected"
  transition_case ": > empty.txt" "git add -N empty.txt"
  assert_eq 0 "$TR_RC" "transition: -N of an empty file accepted"
  transition_case ": > empty.txt" "git add empty.txt"
  assert_eq 1 "$TR_RC" "transition: git add of an empty file rejected"
  transition_case "echo n > new.txt" "git add new.txt"
  assert_eq 1 "$TR_RC" "transition: git add rejected"
  transition_case "echo n > new.txt" "git add -N new.txt; echo more >> new.txt"
  assert_eq 1 "$TR_RC" "transition: content change after -N rejected"
  transition_case "echo n > new.txt" "git add -N new.txt; echo more >> a.txt"
  assert_eq 1 "$TR_RC" "transition: -N plus another edit rejected"
  transition_case "" "echo more >> a.txt"
  assert_eq 1 "$TR_RC" "transition: edit rejected"
  transition_case "echo n > new.txt" "git add -N new.txt; git commit -q --allow-empty -m x"
  assert_eq 1 "$TR_RC" "transition: HEAD change rejected"
  transition_case "echo n > new.txt" "git add -N new.txt; chmod +x new.txt"
  assert_eq 1 "$TR_RC" "transition: mode change after -N rejected"
  transition_case "ln -s a.txt link" "git add -N link"
  assert_eq 0 "$TR_RC" "transition: -N of an untracked symlink accepted"
  transition_case "ln -s a.txt link" "git add -N link; ln -sfn other link"
  assert_eq 1 "$TR_RC" "transition: symlink retargeted after -N rejected"
  transition_case "ln -s a.txt link" "git add -N link; rm link; echo x > link"
  assert_eq 1 "$TR_RC" "transition: symlink replaced by file after -N rejected"
  transition_case "echo n > new.txt" "git add -N new.txt; rm new.txt; ln -s a.txt new.txt"
  assert_eq 1 "$TR_RC" "transition: file replaced by symlink after -N rejected"
  # a tracked file moved without staging, then registered by verify's git add -N, is
  # not a content change (status must not collapse the pair into one rename entry)
  transition_case "mv a.txt moved.txt" "git add -N moved.txt"
  assert_eq 0 "$TR_RC" "transition: unstaged move then -N accepted"
  transition_case "git config status.renames true; mv a.txt moved.txt" "git add -N moved.txt"
  assert_eq 0 "$TR_RC" "transition: unstaged move then -N accepted (status.renames=true)"
  transition_case "git config status.renames true; mv a.txt moved.txt" "git add -N moved.txt; echo x >> moved.txt"
  assert_eq 1 "$TR_RC" "transition: content change after moved -N rejected"
}
# A tooling failure in the comparison pipeline must fail closed: with grep shadowed by
# a stub that exits 2 and writes nothing, a pair that really differs is rejected.
test_manifest_transition_tool_failure() {
  local d sd oldpath rc
  d=$(mk_mrepo)
  mf "$d" "$TEST_ROOT/m1"
  echo more >> "$d/a.txt"
  mf "$d" "$TEST_ROOT/m2"
  sd="$TEST_ROOT/grepstub"
  mkdir -p "$sd"
  printf '#!/bin/sh\nexit 2\n' > "$sd/grep"
  chmod +x "$sd/grep"
  oldpath="$PATH"
  PATH="$sd:$PATH"
  manifest_verify_transition "$TEST_ROOT/m1" "$TEST_ROOT/m2"
  rc=$?
  PATH="$oldpath"
  assert_eq 1 "$rc" "transition: grep failure on a changed pair rejected"
  transition_case "echo n > new.txt" "git add -N new.txt"
  assert_eq 0 "$TR_RC" "transition: legitimate -N still accepted with real grep"
}
# R32: Markdown code fences are skipped for section and entry recognition.
test_extract_ignores_fenced_examples() {
  local bt='`' fence
  for fence in "$bt$bt$bt" '~~~' "$bt$bt$bt$bt" "  $bt$bt$bt"; do
    # (1) fenced example plus a real section: accepted, real commands used
    xtc "$(mkplan fe1.md "# P
Example of the format:
${fence}markdown
## Test Commands
- **Feature tests:** \`fake-f\`
- **Full suite:** \`fake-u\`
${fence}

## Test Commands
- **Feature tests:** \`real-f\`
- **Full suite:** \`real-u\`
")"
    assert_eq 0 "$X_RC" "fence '$fence': example + real section accepted"
    assert_eq "real-f" "$X_FEATURE" "fence '$fence': real Feature command used"
    assert_eq "real-u" "$X_FULL" "fence '$fence': real Full command used"
    # (2) fenced example as the only section: treated as missing
    xtc "$(mkplan fe2.md "# P
${fence}
## Test Commands
- **Feature tests:** \`fake-f\`
- **Full suite:** \`fake-u\`
${fence}
")"
    assert_eq 2 "$X_RC" "fence '$fence': fenced-only section rejected"
    case "$X_ERR" in *"no ## Test Commands section"*) assert_eq ok ok "fence '$fence': reported as missing" ;; *) assert_eq "no ## Test Commands section" "$X_ERR" "fence '$fence': reported as missing" ;; esac
  done
  # entries inside a fence within the real section are ignored; a shorter or
  # other-char line does not close the fence
  xtc "$(mkplan fe3.md "## Test Commands
- **Feature tests:** \`real-f\`
~~~
- **Feature tests:** \`fake-f\`
$bt$bt$bt
- **Full suite:** \`fake-u\`
~~~
- **Full suite:** \`real-u\`
")"
  assert_eq 0 "$X_RC" "fence: entries inside a fence in the real section ignored"
  assert_eq "real-f" "$X_FEATURE" "fence: in-section Feature from outside the fence"
  assert_eq "real-u" "$X_FULL" "fence: in-section Full from outside the fence"
}
# extract_test_commands resets its outputs at entry; the gate's runner reads /dev/null.
test_extract_resets_outputs() {
  local d
  d=$(mk_repo)
  FEATURE_CMDS_FILE=stale; FULL_CMD=stale
  extract_test_commands "$d/missing.md" 2>/dev/null
  assert_eq "" "$FEATURE_CMDS_FILE" "extract: stale FEATURE_CMDS_FILE reset on failure"
  assert_eq "" "$FULL_CMD" "extract: stale FULL_CMD reset on failure"
}
# ---- Task 8: child wrapper and postconditions ----------------------------------
# gone <pid>: true once <pid> no longer exists (polls up to 3 s for reaping).
gone() {
  local n=0
  while kill -0 "$1" 2>/dev/null; do
    [ "$n" -lt 30 ] || return 1
    sleep 0.1
    n=$((n + 1))
  done
  return 0
}
test_run_child_exit_codes() {
  local o e
  TMP_DIR=$(mktemp -d "$TEST_ROOT/ctmp.XXXXXX")
  o="$TMP_DIR/o"; e="$TMP_DIR/e"
  run_child 10 "$o" "$e" bash -c 'echo out-line; echo err-line >&2; exit 0'
  assert_eq 0 "$CHILD_RC" "run_child: exit 0 captured"
  assert_eq 0 "$CHILD_TIMED_OUT" "run_child: no timeout"
  assert_eq out-line "$(cat "$o")" "run_child: stdout to its own file"
  assert_eq err-line "$(cat "$e")" "run_child: stderr to its own file"
  run_child 10 "$o" "$e" bash -c 'read -r x; echo "got[$x]"; exit 7'
  assert_eq 7 "$CHILD_RC" "run_child: non-zero exit captured"
  assert_eq 'got[]' "$(cat "$o")" "run_child: stdin is /dev/null"
  case "$-" in *m*) assert_eq off on "run_child: job control restored" ;; *) assert_eq 0 0 "run_child: job control restored" ;; esac
}
test_run_child_timeout() {
  local o e start gc
  TMP_DIR=$(mktemp -d "$TEST_ROOT/ctmp.XXXXXX")
  o="$TMP_DIR/o"; e="$TMP_DIR/e"; gc="$TMP_DIR/gc.pid"
  start=$SECONDS
  run_child 1 "$o" "$e" bash -c 'sleep 30 & echo $! > "$1"; sleep 30' _ "$gc"
  assert_eq 1 "$CHILD_TIMED_OUT" "timeout: recorded"
  assert_true "timeout: returned quickly" "$([ $((SECONDS - start)) -lt 8 ]; echo $?)"
  assert_true "timeout: grandchild killed" "$(gone "$(cat "$gc")"; echo $?)"
  # A child ignoring TERM is KILLed after the grace period.
  start=$SECONDS
  SDD_LOOP_KILL_GRACE=1 run_child 1 "$o" "$e" bash -c 'trap "" TERM; echo $$ > "$1"; sleep 30' _ "$gc"
  assert_eq 1 "$CHILD_TIMED_OUT" "TERM-ignoring child: timeout recorded"
  assert_true "TERM-ignoring child: KILLed after grace" "$([ $((SECONDS - start)) -lt 8 ]; echo $?)"
  assert_true "TERM-ignoring child: gone" "$(gone "$(cat "$gc")"; echo $?)"
  # A recorded timeout wins over valid-looking output and a 0 exit.
  run_child 1 "$o" "$e" bash -c 'echo "SDD-LOOP-VERDICT: PASS"; trap "exit 0" TERM; sleep 30 & wait'
  assert_eq 1 "$CHILD_TIMED_OUT" "timeout wins: recorded"
  assert_eq 0 "$CHILD_RC" "timeout wins: child exited 0 on TERM"
}
test_run_child_sweep() {
  local o e gc start
  TMP_DIR=$(mktemp -d "$TEST_ROOT/ctmp.XXXXXX")
  o="$TMP_DIR/o"; e="$TMP_DIR/e"; gc="$TMP_DIR/gc.pid"
  start=$SECONDS
  run_child 30 "$o" "$e" bash -c 'sleep 30 & echo $! > "$1"; exit 0' _ "$gc"
  assert_eq 0 "$CHILD_RC" "sweep: child exit 0"
  assert_eq 0 "$CHILD_TIMED_OUT" "sweep: no timeout"
  assert_true "sweep: leftover descendant killed" "$(gone "$(cat "$gc")"; echo $?)"
  SDD_LOOP_KILL_GRACE=1 run_child 30 "$o" "$e" bash -c 'bash -c "trap \"\" TERM; echo \$\$ > \"\$1\"; sleep 30" _ "$1" & sleep 0.5; exit 3' _ "$gc"
  assert_eq 3 "$CHILD_RC" "sweep: child exit 3"
  assert_true "sweep: TERM-ignoring descendant KILLed" "$(gone "$(cat "$gc")"; echo $?)"
  assert_true "sweep: watcher did not delay the return" "$([ $((SECONDS - start)) -lt 10 ]; echo $?)"
}
# Known limitation (spec): a runner stopped before its trap runs is KILLed and
# its test command, in the runner's separate process group, survives.
test_run_child_runner_limitation() {
  local d cmds pidf p
  d=$(mk_repo)
  TMP_DIR=$(mktemp -d "$TEST_ROOT/ctmp.XXXXXX")
  pidf="$TMP_DIR/cmd.pid"
  cmds="$TMP_DIR/cmds"
  printf 'feature: echo $$ > %s; kill -STOP $PPID; sleep 30\nfull: true\n' "$pidf" > "$cmds"
  ( cd "$d" && SDD_LOOP_KILL_GRACE=1 TMPDIR="$TEST_ROOT" run_child 2 "$TMP_DIR/o" "$TMP_DIR/e" \
      bash "$SDD_LOOP_SCRIPT_DIR/run-tests.sh" "$cmds"; printf '%s' "$CHILD_TIMED_OUT" > "$TMP_DIR/res" )
  assert_eq 1 "$(cat "$TMP_DIR/res")" "limitation: stopped runner timed out"
  p=$(cat "$pidf" 2>/dev/null)
  if [ -n "$p" ] && kill -0 "$p" 2>/dev/null; then
    assert_eq 0 0 "limitation: orphaned test command survives (documented)"
    kill -KILL -- "-$p" 2>/dev/null; pkill -KILL -P "$p" 2>/dev/null; kill -KILL "$p" 2>/dev/null
  else
    assert_eq alive gone "limitation: orphaned test command survives (documented)"
  fi
}
test_run_tests_gate_timeout() {
  local d saved="$SDD_LOOP_SCRIPT_DIR" start
  d="$TEST_ROOT/slow-runner"; mkdir -p "$d"
  printf '#!/usr/bin/env bash\necho "VERDICT: PASS"\nsleep 30\n' > "$d/run-tests.sh"
  SDD_LOOP_SCRIPT_DIR="$d"
  TMP_DIR=$(mktemp -d "$TEST_ROOT/gtmp.XXXXXX")
  FEATURE_CMDS_FILE="$TEST_ROOT/fc.txt"; printf 'ft\n' > "$FEATURE_CMDS_FILE"
  FULL_CMD='fullcmd'
  start=$SECONDS
  TEST_TIMEOUT_MIN=1 SDD_LOOP_TIME_UNIT=1 run_tests_gate slow
  assert_eq ERROR "$T_VERDICT" "gate timeout: ERROR"
  assert_eq 1 "$T_TIMED_OUT" "gate timeout: T_TIMED_OUT"
  assert_true "gate timeout: honors --test-timeout" "$([ $((SECONDS - start)) -lt 8 ]; echo $?)"
  SDD_LOOP_SCRIPT_DIR="$saved"
}

# pc_env: the run state check_postconditions needs, built in the current repo.
pc_env() {
  check_repo_state >/dev/null 2>&1 || return 1
  PLAN_ABS="$REPO_ROOT/docs/plan.md"; PLAN_REL=docs/plan.md
  setup_tmp || return 1
  extract_test_commands "$PLAN_ABS" || return 1
  ACCEPTED_FEATURE_FILE="$TMP_DIR/accepted"
  cp "$FEATURE_CMDS_FILE" "$ACCEPTED_FEATURE_FILE"
  set_report_path "$PLAN_ABS"
  report_write "# report" || return 1
  PRE_CHILD_MANIFEST="$TMP_DIR/pre.manifest"
  write_manifest "$PRE_CHILD_MANIFEST"
}
# pc_case <kind> <setup> <change>: sets PC_RC, PC_PHASE and PC_ACCEPTED.
pc_case() {
  local d
  rm -f "$TEST_ROOT/pcres" "$TEST_ROOT/pcacc"
  d=$(mk_loop_repo)
  ( cd "$d" && eval "$2" ) >/dev/null 2>&1
  (
    cd "$d" || exit 1
    pc_env || { printf 'setup-failed -' > "$TEST_ROOT/pcres"; exit 1; }
    eval "$3" >/dev/null 2>&1
    check_postconditions "$1" 2>/dev/null
    printf '%s %s' "$?" "${POST_PHASE:--}" > "$TEST_ROOT/pcres"
    printf '%s' "$POST_REASON" > "$TEST_ROOT/pcreason"
    cat "$ACCEPTED_FEATURE_FILE" > "$TEST_ROOT/pcacc" 2>/dev/null
  )
  PC_RC=$(cut -d' ' -f1 "$TEST_ROOT/pcres")
  PC_PHASE=$(cut -d' ' -f2 "$TEST_ROOT/pcres")
  PC_ACCEPTED=$(cat "$TEST_ROOT/pcacc" 2>/dev/null)
  PC_REASON=$(cat "$TEST_ROOT/pcreason" 2>/dev/null)
}
TWO_FEATURES='printf "# Plan\n\n## Test Commands\n\n- **Feature tests:** \`true\`, \`echo a\`\n- **Full suite:** \`true\`\n" > docs/plan.md; git commit -q -am two'
test_postconditions() {
  local k
  for k in verify revise runner; do
    pc_case "$k" "" ":"
    assert_eq "0 -" "$PC_RC $PC_PHASE" "postcondition $k: unchanged repo passes"
  done
  pc_case revise "" "git checkout -q -b other"
  assert_eq "2 revise" "$PC_RC $PC_PHASE" "postcondition: branch switched -> 2 revise"
  pc_case runner "" "git checkout -q --detach"
  assert_eq "2 tests" "$PC_RC $PC_PHASE" "postcondition: detached HEAD -> 2 tests"
  pc_case revise "" "printf '\nx\n' >> docs/plan.md; git commit -q -am more"
  assert_eq "0 -" "$PC_RC $PC_PHASE" "postcondition: new commit on the branch allowed"
  pc_case revise "" 'git update-ref refs/heads/main "$(git commit-tree -p main -m moved "main^{tree}")"'
  assert_eq "2 revise" "$PC_RC $PC_PHASE" "postcondition: base branch moved -> 2 revise"
  pc_case revise "" 'git symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/feature/x'
  assert_eq "2 revise" "$PC_RC $PC_PHASE" "postcondition: origin/HEAD now names another base -> 2 revise"
  pc_case revise "" "sed 's/^- \*\*Full suite:\*\* .*/- **Full suite:** \`true 2\`/' docs/plan.md > p && mv p docs/plan.md"
  assert_eq "2 commands" "$PC_RC $PC_PHASE" "postcondition: Full suite changed -> 2 commands"
  pc_case revise "" "sed 's/^- \*\*Full suite:\*\* .*/- **Full suite:**/' docs/plan.md > p && mv p docs/plan.md"
  assert_eq "2 commands" "$PC_RC $PC_PHASE" "postcondition: invalid test commands -> 2 commands"
  pc_case revise "$TWO_FEATURES" "sed 's/^- \*\*Feature tests:\*\* .*/- **Feature tests:** \`true\`/' docs/plan.md > p && mv p docs/plan.md"
  assert_eq "2 commands" "$PC_RC $PC_PHASE" "postcondition: Feature command removed after revise -> 2"
  pc_case revise "" "sed 's/^- \*\*Feature tests:\*\* .*/- **Feature tests:** \`false\`/' docs/plan.md > p && mv p docs/plan.md"
  assert_eq "2 commands" "$PC_RC $PC_PHASE" "postcondition: Feature command replaced after revise -> 2"
  case "$PC_REASON" in *"(missing: true)"*) assert_eq ok ok "postcondition: stop reason names the missing command";; *) assert_eq "reason with (missing: true)" "$PC_REASON" "postcondition: stop reason names the missing command";; esac
  pc_case revise "" "sed 's/^- \*\*Feature tests:\*\* .*/- **Feature tests:** \`true \\&\\& echo new\`/' docs/plan.md > p && mv p docs/plan.md"
  assert_eq "2 commands" "$PC_RC $PC_PHASE" "postcondition: Feature command extended with && after revise -> 2"
  case "$PC_REASON" in *"(missing: true)"*"separate backtick segments"*) assert_eq ok ok "postcondition: && extension reason names missing command and the fix";; *) assert_eq "reason" "$PC_REASON" "postcondition: && extension reason names missing command and the fix";; esac
  pc_case revise "" "sed 's/^- \*\*Feature tests:\*\* .*/- **Feature tests:** \`true\`, \`echo new\`/' docs/plan.md > p && mv p docs/plan.md"
  assert_eq "0 -" "$PC_RC $PC_PHASE" "postcondition: Feature command added after revise allowed"
  assert_eq "true
echo new" "$PC_ACCEPTED" "postcondition: added Feature command becomes the accepted set"
  pc_case verify "" "sed 's/^- \*\*Feature tests:\*\* .*/- **Feature tests:** \`true\`, \`echo new\`/' docs/plan.md > p && mv p docs/plan.md"
  assert_eq "2 commands" "$PC_RC $PC_PHASE" "postcondition: Feature changed after verify -> 2"
  pc_case runner "" "sed 's/^- \*\*Feature tests:\*\* .*/- **Feature tests:** \`true\`, \`echo new\`/' docs/plan.md > p && mv p docs/plan.md"
  assert_eq "2 commands" "$PC_RC $PC_PHASE" "postcondition: Feature changed after runner -> 2"
  pc_case verify "" "echo x > new.txt"
  assert_eq "2 verify" "$PC_RC $PC_PHASE" "postcondition: manifest changed by verify -> 2"
  pc_case verify "echo n > u.txt" "git add -N u.txt"
  assert_eq "0 -" "$PC_RC $PC_PHASE" "postcondition: verify's git add -N allowed"
  pc_case revise "" "echo x > new.txt"
  assert_eq "0 -" "$PC_RC $PC_PHASE" "postcondition: revise may change the manifest"
  pc_case runner "" 'cp docs/plan-VERIFY.md r.tmp && mv r.tmp docs/plan-VERIFY.md'
  assert_eq "2 report" "$PC_RC $PC_PHASE" "postcondition: report replaced -> 2"
  pc_case revise "" "rm docs/plan.md"
  assert_eq "2 revise" "$PC_RC $PC_PHASE" "postcondition: plan deleted -> 2 revise"
  pc_case bogus "" ":"
  assert_eq 2 "$PC_RC" "postcondition: unknown kind -> 2"
  # The accepted Feature set must exist: a missing one fails closed.
  pc_case revise "" 'rm -f "$ACCEPTED_FEATURE_FILE"'
  assert_eq "2 commands" "$PC_RC $PC_PHASE" "postcondition: missing accepted Feature file after revise -> 2 commands"
  pc_case revise "" 'ACCEPTED_FEATURE_FILE='
  assert_eq "2 commands" "$PC_RC $PC_PHASE" "postcondition: unset accepted Feature file after revise -> 2 commands"
  pc_case verify "" 'rm -f "$ACCEPTED_FEATURE_FILE"'
  assert_eq "2 commands" "$PC_RC $PC_PHASE" "postcondition: missing accepted Feature file after verify -> 2 commands"
}
# SDD_LOOP_TIME_UNIT is validated before arithmetic (invalid -> default 60 s).
test_run_tests_gate_time_unit() {
  local saved="$SDD_LOOP_SCRIPT_DIR"
  rm -f "$TEST_ROOT/pwn"
  gate 0 'VERDICT: PASS
' tu1 >/dev/null 2>&1
  TEST_TIMEOUT_MIN=1 SDD_LOOP_TIME_UNIT=x run_tests_gate tu2
  assert_eq "PASS 0" "$T_VERDICT $T_TIMED_OUT" "time unit: non-numeric falls back to 60 s"
  TEST_TIMEOUT_MIN=1 SDD_LOOP_TIME_UNIT='a[$(touch "$TEST_ROOT/pwn")]' run_tests_gate tu3
  assert_eq "PASS 0" "$T_VERDICT $T_TIMED_OUT" "time unit: expression falls back to 60 s"
  assert_false "time unit: never evaluated" "$([ -e "$TEST_ROOT/pwn" ]; echo $?)"
  SDD_LOOP_SCRIPT_DIR="$saved"
}

test_run_child_exit_codes
test_run_child_timeout
test_run_child_sweep
test_run_child_runner_limitation
test_run_tests_gate_timeout
test_postconditions
test_run_tests_gate_time_unit

test_manifest_basic
test_manifest_filenames
test_manifest_bad_types
test_manifest_tracked_file_replaced_by_dir
test_manifest_changed_paths
test_manifest_transition
test_manifest_transition_tool_failure
test_extract_resets_outputs
test_extract_ignores_fenced_examples
test_extract_real_plan
test_extract_ok_variants
test_extract_malformed
test_extract_rejects_incomplete_annotation
test_extract_label_separator
test_extract_manual_checks
test_write_commands_file
test_write_commands_file_fails_closed
test_extract_write_failure_fails_closed
test_run_tests_gate
test_run_tests_gate_real_runner

# --- Task 9: protocol validation, decision, repetition ---

# vv <text>: write <text> (printf %b) to a file and run validate_verify_response.
# Sets VV_RC, VV_ERR; issues land in $TEST_ROOT/vv.issues.
vv() {
  printf '%b' "$1" > "$TEST_ROOT/vv.out"
  VV_ERR=$(validate_verify_response "$TEST_ROOT/vv.out" "$TEST_ROOT/vv.issues" 2>&1 >/dev/null)
  validate_verify_response "$TEST_ROOT/vv.out" "$TEST_ROOT/vv.issues" >/dev/null 2>&1
  VV_RC=$?
}

test_gen_uuid() {
  local u fb
  u=$(gen_uuid)
  assert_eq "0" "$?" "gen_uuid: status"
  case "$u" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f]-[0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) u=ok ;;
    *) u=bad ;;
  esac
  assert_eq "ok" "$u" "gen_uuid: format"
  fb="$TEST_ROOT/uufake"
  mkdir -p "$fb"
  printf '#!/bin/sh\nexit 1\n' > "$fb/uuidgen"
  chmod +x "$fb/uuidgen"
  u=$(PATH="$fb:$PATH" SDD_LOOP_UUID_PROC="$TEST_ROOT/nonexistent" gen_uuid)
  assert_eq "0" "$?" "gen_uuid: od fallback status"
  case "$u" in
    ????????-????-4???-[89ab]???-????????????) u=ok ;;
    *) u="bad:$u" ;;
  esac
  assert_eq "ok" "$u" "gen_uuid: od fallback has v4 and variant bits"
  printf '#!/bin/sh\nexit 1\n' > "$fb/od"
  chmod +x "$fb/od"
  PATH="$fb:$PATH" SDD_LOOP_UUID_PROC="$TEST_ROOT/nonexistent" gen_uuid >/dev/null 2>&1
  assert_eq "2" "$?" "gen_uuid: all sources failing returns 2"
}

test_validate_verify_accept() {
  BASE_NAME=main BASE_COMMIT=abc123
  vv 'report text\nSDD-LOOP-BASE: main abc123\nSDD-LOOP-ISSUE: 1 P1 src/a.sh bad thing\nSDD-LOOP-ISSUE: 2 DOD item%201 second one\nSDD-LOOP-VERDICT: REVISE\n'
  assert_eq "0" "$VV_RC" "verify: REVISE accepted"
  assert_eq "REVISE" "$V_VERDICT" "verify: verdict"
  assert_eq "main" "$V_BASE_NAME" "verify: base name"
  assert_eq "abc123" "$V_BASE_COMMIT" "verify: base commit"
  assert_eq "1 P1 src/a.sh bad thing
2 DOD item%201 second one" "$(cat "$TEST_ROOT/vv.issues")" "verify: issues file"
  vv 'ok\nSDD-LOOP-BASE: main abc123\nSDD-LOOP-VERDICT: PASS\n'
  assert_eq "0 PASS" "$VV_RC $V_VERDICT" "verify: PASS without issues"
  assert_eq "" "$(cat "$TEST_ROOT/vv.issues")" "verify: PASS issues file empty"
  vv 'x\nSDD-LOOP-BASE: main abc123\nSDD-LOOP-ISSUE: 1 P3 a nit\nSDD-LOOP-VERDICT: REVISE\n'
  assert_eq "0 REVISE" "$VV_RC $V_VERDICT" "verify: REVISE with P3 only accepted"
  vv 'x\nSDD-LOOP-BASE: main abc123\nSDD-LOOP-VERDICT: PASS'
  assert_eq "0" "$VV_RC" "verify: no trailing newline"
  vv 'x\r\nSDD-LOOP-BASE: main abc123\r\nSDD-LOOP-ISSUE: 1 P2 k t\r\nSDD-LOOP-VERDICT: REVISE\r\n\r\n'
  assert_eq "0 REVISE" "$VV_RC $V_VERDICT" "verify: CRLF marker lines and trailing blank lines"
  assert_eq "1 P2 k t" "$(cat "$TEST_ROOT/vv.issues")" "verify: CR stripped from title"
  vv 'x\n  quoted: SDD-LOOP-ISSUE: 9 X y\nSDD-LOOP-BASE: main abc123\nSDD-LOOP-VERDICT: PASS\n'
  assert_eq "0" "$VV_RC" "verify: marker not at line start is prose"
  vv 'SDD-LOOP-VERDICT: ERROR base not found\n'
  assert_eq "0 ERROR|base not found|" "$VV_RC $V_VERDICT|$V_REASON|$V_BASE_NAME" "verify: ERROR without BASE accepted"
  vv 'SDD-LOOP-BASE: main abc123\nSDD-LOOP-VERDICT: ERROR codex down\n'
  assert_eq "0 ERROR|codex down|main" "$VV_RC $V_VERDICT|$V_REASON|$V_BASE_NAME" "verify: ERROR with BASE accepted"
}

test_validate_verify_reject() {
  BASE_NAME=main BASE_COMMIT=abc123
  local b='SDD-LOOP-BASE: main abc123\n'
  vv "x\nSDD-LOOP-VERDICT: PASS\n"
  assert_eq "2" "$VV_RC" "verify: PASS without BASE rejected"
  vv "${b}${b}SDD-LOOP-VERDICT: PASS\n"
  assert_eq "2" "$VV_RC" "verify: BASE twice rejected"
  vv "SDD-LOOP-ISSUE: 1 P1 k t\n${b}SDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: BASE after issues rejected"
  vv "SDD-LOOP-BASE: other abc123\nSDD-LOOP-VERDICT: PASS\n"
  assert_eq "2" "$VV_RC" "verify: BASE name mismatch rejected"
  vv "SDD-LOOP-BASE: main def456\nSDD-LOOP-VERDICT: PASS\n"
  assert_eq "2" "$VV_RC" "verify: BASE commit mismatch rejected"
  vv "SDD-LOOP-BASE: main\nSDD-LOOP-VERDICT: PASS\n"
  assert_eq "2" "$VV_RC" "verify: BASE missing commit rejected"
  vv "SDD-LOOP-BASE: main abc123 extra\nSDD-LOOP-VERDICT: PASS\n"
  assert_eq "2" "$VV_RC" "verify: BASE extra token rejected"
  vv "${b}SDD-LOOP-NOTE: x\nSDD-LOOP-VERDICT: PASS\n"
  assert_eq "2" "$VV_RC" "verify: stray SDD-LOOP-NOTE rejected"
  vv "${b}prose\nSDD-LOOP-ISSUE: 7 P1 k quoted in prose\nmore prose\nSDD-LOOP-VERDICT: PASS\n"
  assert_eq "2" "$VV_RC" "verify: quoted ISSUE with bad ordinal mid-prose rejected"
  vv "${b}SDD-LOOP-ISSUE: 1 P1 k t\nSDD-LOOP-ISSUE: 3 P1 k t\nSDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: ordinal gap rejected"
  vv "${b}SDD-LOOP-ISSUE: 1 P1 k t\nSDD-LOOP-ISSUE: 1 P1 k t\nSDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: duplicate ordinal rejected"
  vv "${b}SDD-LOOP-ISSUE: 2 P1 k t\nSDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: ordinals not starting at 1 rejected"
  vv "${b}SDD-LOOP-ISSUE: 01 P1 k t\nSDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: leading-zero ordinal rejected"
  vv "${b}SDD-LOOP-ISSUE: 1 P4 k t\nSDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: bad TYPE rejected"
  vv "${b}SDD-LOOP-ISSUE: 1 p1 k t\nSDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: lowercase TYPE rejected"
  vv "${b}SDD-LOOP-ISSUE: 1 P1 a:b t\nSDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: unencoded KEY byte rejected"
  vv "${b}SDD-LOOP-ISSUE: 1 P1 a%zzb t\nSDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: bad percent escape rejected"
  vv "${b}SDD-LOOP-ISSUE: 1 P1 a%2 t\nSDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: truncated percent escape rejected"
  vv "${b}SDD-LOOP-ISSUE: 1 P1 k\nSDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: empty title rejected"
  vv "${b}SDD-LOOP-ISSUE: 1 P1 k \nSDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: blank title rejected"
  vv "${b}SDD-LOOP-ISSUE: 10000 P1 k t\nSDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: 5-digit ordinal rejected"
  vv "${b}SDD-LOOP-ISSUE: 1  P1 k t\nSDD-LOOP-VERDICT: REVISE\n"
  assert_eq "2" "$VV_RC" "verify: double space rejected"
  vv "${b}SDD-LOOP-VERDICT: PASS\ntrailing prose\n"
  assert_eq "2" "$VV_RC" "verify: verdict not last rejected"
  vv "${b}SDD-LOOP-VERDICT: PASS\nSDD-LOOP-VERDICT: PASS\n"
  assert_eq "2" "$VV_RC" "verify: verdict twice rejected"
  vv "${b}prose\n"
  assert_eq "2" "$VV_RC" "verify: no verdict rejected"
  vv "${b}SDD-LOOP-VERDICT: MAYBE\n"
  assert_eq "2" "$VV_RC" "verify: unknown verdict rejected"
  vv "${b}SDD-LOOP-VERDICT:PASS\n"
  assert_eq "2" "$VV_RC" "verify: verdict without space rejected"
  vv ""
  assert_eq "2" "$VV_RC" "verify: empty response rejected"
  vv "${b}SDD-LOOP-DISPOSITION: 1 FIXED x\nSDD-LOOP-VERDICT: PASS\n"
  assert_eq "2" "$VV_RC" "verify: revise marker rejected"
  case "$VV_ERR" in *rror*|*SDD-LOOP*|*protocol*) vv=ok ;; *) vv="no msg: $VV_ERR" ;; esac
  assert_eq "ok" "$vv" "verify: rejection explains on stderr"
}

test_key_decode() {
  assert_eq "a/b.c-d_e" "$(key_decode 'a/b.c-d_e')" "key_decode: plain"
  assert_eq "a/b" "$(key_decode 'a%2Fb')" "key_decode: %2F"
  assert_eq "100%" "$(key_decode '100%25')" "key_decode: %25"
  assert_eq "%41" "$(key_decode '%2541')" "key_decode: encoded percent is not decoded twice"
  assert_eq "a b:c" "$(key_decode 'a%20b%3ac')" "key_decode: space and colon, lowercase hex"
  assert_eq "ünï" "$(key_decode '%C3%BCn%C3%AF')" "key_decode: utf-8 bytes"
}

test_decide_blocking() {
  local f="$TEST_ROOT/dec.issues"
  BASE_NAME=main BASE_COMMIT=abc123
  V_VERDICT=REVISE
  printf '1 P1 a t\n2 P3 b t\n3 DOD x%%20y t\n4 PLAN plan t\n5 P0 c t\n6 P2 d t\n' > "$f"
  decide_blocking "$f"
  assert_eq "0" "$?" "decide: REVISE with blocking"
  assert_eq "1 P1 a t
3 DOD x%20y t
4 PLAN plan t
5 P0 c t
6 P2 d t" "$(cat "$BLOCKING_FILE")" "decide: blocking lines exclude P3"
  printf '1 P3 b t\n' > "$f"
  decide_blocking "$f"
  assert_eq "0" "$?" "decide: REVISE with P3 only"
  assert_eq "" "$(cat "$BLOCKING_FILE")" "decide: P3 only has no blocking"
  : > "$f"
  decide_blocking "$f" 2>/dev/null
  assert_eq "2" "$?" "decide: REVISE with no issues is a protocol error"
  V_VERDICT=PASS
  printf '1 P1 a t\n' > "$f"
  decide_blocking "$f" 2>/dev/null
  assert_eq "2" "$?" "decide: PASS with blocking is a protocol error"
  printf '1 P3 a t\n' > "$f"
  decide_blocking "$f"
  assert_eq "0" "$?" "decide: PASS with P3 only"
  : > "$f"
  decide_blocking "$f"
  assert_eq "0" "$?" "decide: PASS with no issues"
  assert_eq "" "$(cat "$BLOCKING_FILE")" "decide: PASS blocking empty"
}

test_repetition() {
  local f="$TEST_ROOT/rep.issues" s r
  TMP_DIR="$TEST_ROOT/rep.tmp"
  rm -rf "$TMP_DIR"
  mkdir -p "$TMP_DIR"
  printf '1 P1 b t1\n2 P3 z nit\n3 DOD a t2\n4 P1 b dup\n' > "$f"
  s=$(blocking_key_set "$f")
  assert_eq "DOD a t2
P1 b dup
P1 b t1" "$s" "key set: blocking only, sorted, with title words"
  printf '%s\n' "$s" > "$TMP_DIR/keyset.1"
  printf 'P1 b\nP2 c\n' > "$TMP_DIR/keyset.2"
  printf 'P0 q\n' > "$TMP_DIR/keyset.3"
  printf 'P2 c\nP1 z\n' > "$TEST_ROOT/cur.set"
  r=$(repeat_of "$TEST_ROOT/cur.set" 4)
  assert_eq "none" "$r" "repeat_of: no match"
  printf 'P0 q\n' > "$TEST_ROOT/cur.set"
  assert_eq "3" "$(repeat_of "$TEST_ROOT/cur.set" 4)" "repeat_of: k-1 is a repeat"
  printf 'DOD a t2\nP1 b dup\nP1 b t1\n' > "$TEST_ROOT/cur.set"
  assert_eq "1" "$(repeat_of "$TEST_ROOT/cur.set" 4)" "repeat_of: j<k-1 is oscillation"
  assert_eq "none" "$(repeat_of "$TEST_ROOT/cur.set" 1)" "repeat_of: first iteration"
  assert_eq "1" "$(repeat_of "$TEST_ROOT/cur.set" 2)" "repeat_of: k=2 compares with 1"
  printf 'P1 bb\n' > "$TEST_ROOT/cur.set"
  assert_eq "none" "$(repeat_of "$TEST_ROOT/cur.set" 4)" "repeat_of: prefix is not equal"
  : > "$f"
  assert_eq "" "$(blocking_key_set "$f")" "key set: empty"
  # R20: keys differing only in %XX hex case compare equal.
  local fu="$TEST_ROOT/rep.upper" fl="$TEST_ROOT/rep.lower" fm="$TEST_ROOT/rep.mixed"
  printf '1 P1 src/caf%%C3%%A9.ts t\n' > "$fu"
  printf '1 P1 src/caf%%c3%%a9.ts t\n' > "$fl"
  printf '1 P1 src/caf%%c3%%A9.ts t\n' > "$fm"
  assert_eq "$(blocking_key_set "$fu")" "$(blocking_key_set "$fl")" "key set: escape hex case is canonical"
  assert_eq "P1 src/caf%C3%A9.ts" "$(blocking_key_set "$fm")" "key set: mixed-case escape collapses"
  printf '%s\n' "$(blocking_key_set "$fu")" > "$TMP_DIR/keyset.1"
  blocking_key_set "$fl" > "$TEST_ROOT/cur.set"
  assert_eq "1" "$(repeat_of "$TEST_ROOT/cur.set" 2)" "repeat_of: keys differing only in hex case repeat"
  printf '1 P1 src/abc.ts t\n' > "$fu"
  assert_eq "P1 src/abc.ts" "$(blocking_key_set "$fu")" "key set: non-escape lowercase letters untouched"
}

# Repetition needs the same finding, not only the same severity and file (the
# titles below are real verify output).
test_repetition_titles() {
  local a="$TEST_ROOT/rt.a" y=.github/workflows/build-image.yaml
  TMP_DIR="$TEST_ROOT/rt.tmp"
  rm -rf "$TMP_DIR"
  mkdir -p "$TMP_DIR"
  printf '1 P1 %s OBSIDIAN_SYNC_IMAGE can be overridden by an Infisical secret before image verification\n2 P2 %s Commas in VAULT_DIR parent path break docker run --mount parsing\n' "$y" "$y" > "$a"
  blocking_key_set "$a" > "$TMP_DIR/keyset.1"
  printf '1 P1 %s Verify compares container image to config digest, fails on containerd image store\n2 P2 %s Prepare accepts PUID=0 so the service can run as root\n' "$y" "$y" > "$a"
  blocking_key_set "$a" > "$TMP_DIR/keyset.2"
  assert_eq "none" "$(repeat_of "$TMP_DIR/keyset.2" 2)" "repeat_of: other findings in the same file are not a repeat"
  printf '1 P2 %s PUID 0 is accepted so the service can run as root\n2 P1 %s Verify compares container image ID to build config digest and fails on containerd image store\n' "$y" "$y" > "$a"
  blocking_key_set "$a" > "$TMP_DIR/keyset.3"
  assert_eq "2" "$(repeat_of "$TMP_DIR/keyset.3" 3)" "repeat_of: reworded findings repeat"
  printf '1 P2 %s PUID 0 is accepted so the service can run as root\n2 P1 %s Start step rereads mutable config.env\n' "$y" "$y" > "$a"
  blocking_key_set "$a" > "$TMP_DIR/keyset.4"
  assert_eq "none" "$(repeat_of "$TMP_DIR/keyset.4" 4)" "repeat_of: a partly new set is not a repeat"
}

# The claude calls must stay single-turn: nothing in the background, nothing scheduled.
test_claude_calls_single_turn() {
  local d="$TEST_ROOT/single"
  assert_eq "2" "$(grep -c '"${_VRL_CLAUDE\[@\]}"' "$SCRIPT")" "both claude calls go through _VRL_CLAUDE"
  mkdir -p "$d"
  make_fake_bin "$d/bin"
  ( PATH="$d/bin:$PATH" SDD_LOOP_FAKE_DIR="$d" SDD_LOOP_FAKE_LOG="$d/argv.log" "${_VRL_CLAUDE[@]}" -p x )
  assert_eq "bg=1 cron=1
--disallowedTools ScheduleWakeup,CronCreate,Monitor -p x" "$(cat "$d/env.log" "$d/argv.log" 2>/dev/null)" \
    "claude runs without background tasks or self-scheduling"
}

# vr <text>: validate_revise_response against $TEST_ROOT/vr.blocking.
vr() {
  printf '%b' "$1" > "$TEST_ROOT/vr.out"
  VR_ERR=$(validate_revise_response "$TEST_ROOT/vr.out" "$TEST_ROOT/vr.blocking" 2>&1 >/dev/null)
  validate_revise_response "$TEST_ROOT/vr.out" "$TEST_ROOT/vr.blocking" >/dev/null 2>&1
  VR_RC=$?
}

test_validate_revise() {
  printf '1 P1 a t\n3 DOD x t\n4 P2 y t\n' > "$TEST_ROOT/vr.blocking"
  vr 'did things\nSDD-LOOP-DISPOSITION: 1 FIXED fixed it\nSDD-LOOP-DISPOSITION: 4 NOT_REAL not a bug here\nSDD-LOOP-DISPOSITION: 3 FIXED done\nSDD-LOOP-REVISED: 2 1 3\n'
  assert_eq "0" "$VR_RC" "revise: accepted"
  assert_eq "2 1 3" "$R_FIXED $R_NOT_REAL $R_TOTAL" "revise: counts"
  assert_eq "1 FIXED fixed it
3 FIXED done
4 NOT_REAL not a bug here" "$(LC_ALL=C sort -n "$R_DISP_FILE")" "revise: dispositions file"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\r\nSDD-LOOP-DISPOSITION: 3 FIXED b\r\nSDD-LOOP-DISPOSITION: 4 FIXED c\r\nSDD-LOOP-REVISED: 3 0 3\r\n\r\n'
  assert_eq "0" "$VR_RC" "revise: CRLF accepted"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\nSDD-LOOP-DISPOSITION: 3 FIXED b\nSDD-LOOP-DISPOSITION: 4 FIXED c\nSDD-LOOP-REVISED: 3 0 3'
  assert_eq "0" "$VR_RC" "revise: no trailing newline"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\nSDD-LOOP-DISPOSITION: 3 FIXED b\nSDD-LOOP-DISPOSITION: 4 FIXED c\nSDD-LOOP-REVISED: 2 1 3\n'
  assert_eq "2" "$VR_RC" "revise: FIXED count mismatch rejected"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\nSDD-LOOP-DISPOSITION: 3 NOT_REAL b\nSDD-LOOP-DISPOSITION: 4 NOT_REAL c\nSDD-LOOP-REVISED: 1 1 3\n'
  assert_eq "2" "$VR_RC" "revise: NOT_REAL count mismatch rejected"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\nSDD-LOOP-DISPOSITION: 3 FIXED b\nSDD-LOOP-DISPOSITION: 4 FIXED c\nSDD-LOOP-REVISED: 3 0 4\n'
  assert_eq "2" "$VR_RC" "revise: total mismatch rejected"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\nSDD-LOOP-DISPOSITION: 3 FIXED b\nSDD-LOOP-REVISED: 2 0 2\n'
  assert_eq "2" "$VR_RC" "revise: missing disposition rejected"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\nSDD-LOOP-DISPOSITION: 3 FIXED b\nSDD-LOOP-DISPOSITION: 4 FIXED c\nSDD-LOOP-DISPOSITION: 2 FIXED d\nSDD-LOOP-REVISED: 4 0 3\n'
  assert_eq "2" "$VR_RC" "revise: disposition for non-blocking ordinal rejected"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\nSDD-LOOP-DISPOSITION: 1 FIXED a\nSDD-LOOP-DISPOSITION: 3 FIXED b\nSDD-LOOP-DISPOSITION: 4 FIXED c\nSDD-LOOP-REVISED: 3 0 3\n'
  assert_eq "2" "$VR_RC" "revise: duplicate disposition rejected"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED\nSDD-LOOP-DISPOSITION: 3 FIXED b\nSDD-LOOP-DISPOSITION: 4 FIXED c\nSDD-LOOP-REVISED: 3 0 3\n'
  assert_eq "2" "$VR_RC" "revise: empty reason rejected"
  vr 'SDD-LOOP-DISPOSITION: 1 DONE a\nSDD-LOOP-DISPOSITION: 3 FIXED b\nSDD-LOOP-DISPOSITION: 4 FIXED c\nSDD-LOOP-REVISED: 2 0 3\n'
  assert_eq "2" "$VR_RC" "revise: unknown disposition kind rejected"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\nSDD-LOOP-DISPOSITION: 3 FIXED b\nSDD-LOOP-DISPOSITION: 4 FIXED c\nSDD-LOOP-REVISED: 3 0 3\nprose\n'
  assert_eq "2" "$VR_RC" "revise: REVISED not last rejected"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\nSDD-LOOP-DISPOSITION: 3 FIXED b\nSDD-LOOP-DISPOSITION: 4 FIXED c\nSDD-LOOP-REVISED: 3 0 3\nSDD-LOOP-REVISED: 3 0 3\n'
  assert_eq "2" "$VR_RC" "revise: REVISED twice rejected"
  vr 'SDD-LOOP-REVISED: 3 0 3\nSDD-LOOP-DISPOSITION: 1 FIXED a\n'
  assert_eq "2" "$VR_RC" "revise: disposition after REVISED rejected"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\n'
  assert_eq "2" "$VR_RC" "revise: no REVISED rejected"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\nSDD-LOOP-DISPOSITION: 3 FIXED b\nSDD-LOOP-DISPOSITION: 4 FIXED c\nSDD-LOOP-REVISED: 3 0 03\n'
  assert_eq "2" "$VR_RC" "revise: leading-zero count rejected"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\nSDD-LOOP-DISPOSITION: 3 FIXED b\nSDD-LOOP-DISPOSITION: 4 FIXED c\nSDD-LOOP-REVISED: 3 0 10000\n'
  assert_eq "2" "$VR_RC" "revise: 5-digit count rejected"
  vr 'SDD-LOOP-DISPOSITION: 1 FIXED a\nSDD-LOOP-NOTE: x\nSDD-LOOP-REVISED: 1 0 3\n'
  assert_eq "2" "$VR_RC" "revise: stray SDD-LOOP line rejected"
  vr 'SDD-LOOP-DISPOSITION: x FIXED a\nSDD-LOOP-REVISED: 0 0 3\n'
  assert_eq "2" "$VR_RC" "revise: non-numeric ordinal rejected"
  vr 'SDD-LOOP-VERDICT: PASS\nSDD-LOOP-REVISED: 0 0 0\n'
  assert_eq "2" "$VR_RC" "revise: verify marker rejected"
  vr 'blah\nSDD-LOOP-REVISED: ERROR cannot build\n'
  assert_eq "2" "$VR_RC" "revise: REVISED ERROR returns 2"
  assert_eq "cannot build" "$R_REASON" "revise: ERROR reason"
  case "$VR_ERR" in *"cannot build"*) vr=ok ;; *) vr="no reason: $VR_ERR" ;; esac
  assert_eq "ok" "$vr" "revise: ERROR reason on stderr"
  vr 'SDD-LOOP-REVISED: 0 0 3\n'
  assert_eq "2" "$VR_RC" "revise: zero dispositions with blocking rejected"
  : > "$TEST_ROOT/vr.blocking"
  vr 'SDD-LOOP-REVISED: 0 0 0\n'
  assert_eq "0" "$VR_RC" "revise: empty blocking with 0 0 0 accepted"
}

test_gen_uuid
test_validate_verify_accept
test_validate_verify_reject
test_key_decode
test_decide_blocking
test_repetition
test_repetition_titles
test_claude_calls_single_turn
test_validate_revise


# ---- Task 10: iteration engine and main (end to end, fake claude) ---------------

# e2e_setup [feature-segments]: a loop repo with docs/01-x-3-PLAN.md committed.
# Sets E_REPO, E_FAKE (stub state dir), E_BIN, E_PLAN, E_BASE, E_REPORT_FILE.
e2e_setup() {
  local feat="${1:-\`true\`}"
  E_REPO=$(mk_loop_repo)
  E_FAKE=$(mktemp -d "$TEST_ROOT/fake.XXXXXX")
  E_BIN="$E_FAKE/bin"
  make_fake_bin "$E_BIN"
  E_PLAN=docs/01-x-3-PLAN.md
  printf '# Plan\n\n## Test Commands\n\n- **Feature tests:** %s\n- **Full suite:** `true`\n\n## Manual verification\n\n- look at the output\n' "$feat" > "$E_REPO/$E_PLAN"
  ( cd "$E_REPO" && git add -A && git commit -q -m plan ) >/dev/null 2>&1
  E_BASE="main $(git -C "$E_REPO" rev-parse main)"
  E_REPORT_FILE="$E_REPO/docs/01-x-4-PLAN-VERIFY.md"
}
# fake_out <n> <printf-%b text> [rc]: what claude call <n> prints and its exit code.
fake_out() {
  printf '%b' "$2" > "$E_FAKE/claude.$1.out"
  [ -z "${3:-}" ] || printf '%s' "$3" > "$E_FAKE/claude.$1.rc"
}
# fake_hook <n> <bash code>: run by claude call <n> (from the repo root) before it prints.
fake_hook() { printf '%s\n' "$2" > "$E_FAKE/claude.$1.hook"; }
# v_pass / v_revise <issue lines>: verify responses.
v_pass() { printf 'review text\nSDD-LOOP-BASE: %s\nSDD-LOOP-VERDICT: PASS\n' "$E_BASE"; }
v_revise() { printf 'review text\nSDD-LOOP-BASE: %s\n%b\nSDD-LOOP-VERDICT: REVISE\n' "$E_BASE" "$1"; }
# e2e_run [args...]: runs the script on E_PLAN. Sets E_OUT, E_ERR, E_RC, E_CALLS,
# E_REPORT (report text), E_LOG (argv log). E_UNIT sets SDD_LOOP_TIME_UNIT.
e2e_run() {
  E_OUT=$(cd "$E_REPO" && PATH="$E_BIN:$PATH" SDD_LOOP_FAKE_DIR="$E_FAKE" \
    SDD_LOOP_FAKE_LOG="$E_FAKE/argv.log" SDD_LOOP_KILL_GRACE=1 \
    SDD_LOOP_TIME_UNIT="${E_UNIT:-}" CLAUDECODE=1 \
    bash "$SCRIPT" "$E_PLAN" "$@" 2>"$E_FAKE/stderr")
  E_RC=$?
  E_ERR=$(cat "$E_FAKE/stderr")
  E_CALLS=$(cat "$E_FAKE/count" 2>/dev/null || echo 0)
  E_REPORT=$(cat "$E_REPORT_FILE" 2>/dev/null)
  E_LOG=$(cat "$E_FAKE/argv.log" 2>/dev/null)
}
# e2e_has <label> <fixed string>: assert the report contains the string.
e2e_has() { assert_true "$1" "$(printf '%s\n' "$E_REPORT" | grep -qF -- "$2"; echo $?)"; }
# e2e_stop <label> <reason>: assert the stop record names the reason.
e2e_stop() { e2e_has "$1: stop record" "### Stop: \`$2\`"; }
# e2e_protocol <label>: exactly one RUN and one EXIT line on stdout, EXIT code matches.
e2e_protocol() {
  local runid
  assert_eq 2 "$(printf '%s\n' "$E_OUT" | grep -c .)" "$1: stdout has exactly two lines"
  assert_true "$1: RUN line" "$(printf '%s\n' "$E_OUT" | sed -n 1p | grep -qE "^SDD-LOOP-RUN: [^ ]+ .*docs/01-x-4-PLAN-VERIFY\.md$"; echo $?)"
  runid=$(printf '%s\n' "$E_OUT" | sed -n 1p | cut -d' ' -f2)
  assert_eq "SDD-LOOP-EXIT: $runid $E_RC" "$(printf '%s\n' "$E_OUT" | sed -n 2p)" "$1: EXIT line"
  e2e_has "$1: run section" "## Run $runid"
}

test_e2e_pass_first_iteration() {
  local pd sid
  e2e_setup
  fake_out 1 "$(v_pass)"
  fake_hook 1 '[ -z "${CLAUDECODE+x}" ] && touch "$SDD_LOOP_FAKE_DIR/no-claudecode"; [ -t 0 ] || touch "$SDD_LOOP_FAKE_DIR/stdin-not-tty"'
  e2e_run
  assert_eq 0 "$E_RC" "e2e pass: exit 0"
  assert_eq 1 "$E_CALLS" "e2e pass: one claude call"
  e2e_protocol "e2e pass"
  e2e_has "e2e pass: iteration section" "### Iteration 1"
  e2e_has "e2e pass: test result" "VERDICT: PASS"
  e2e_has "e2e pass: manual checks listed" "look at the output"
  assert_true "e2e pass: CLAUDECODE unset for claude" "$([ -e "$E_FAKE/no-claudecode" ]; echo $?)"
  pd=$(cd "$TESTS_DIR/../.." && pwd -P)
  sid=$(printf '%s\n' "$E_LOG" | sed -n 1p | sed 's/^--disallowedTools ScheduleWakeup,CronCreate,Monitor -p --session-id \([^ ]*\) .*/\1/')
  assert_true "e2e pass: session id is a uuid" "$(_vrl_uuid_ok "$sid"; echo $?)"
  assert_eq "--disallowedTools ScheduleWakeup,CronCreate,Monitor -p --session-id $sid --plugin-dir $pd --permission-mode bypassPermissions --output-format text /sdd:verify $E_PLAN --loop" \
    "$(printf '%s\n' "$E_LOG" | sed -n 1p)" "e2e pass: exact verify command line"
  e2e_has "e2e pass: session id in report" "$sid"
  assert_true "e2e pass: lock released" "$([ ! -e "$E_REPO/.git/sdd-verify-revise-loop.lock" ]; echo $?)"
}

test_e2e_revise_then_pass() {
  local pd sid
  e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug\nSDD-LOOP-ISSUE: 2 P3 src/b.sh a nit')"
  fake_hook 2 'echo fixed > fix.txt'
  fake_out 2 'fixed it\nSDD-LOOP-DISPOSITION: 1 FIXED repaired the bug\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 3 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "e2e revise->pass: exit 0"
  assert_eq 3 "$E_CALLS" "e2e revise->pass: verify, revise, verify"
  e2e_protocol "e2e revise->pass"
  e2e_has "e2e revise->pass: iteration 1" "### Iteration 1"
  e2e_has "e2e revise->pass: iteration 2" "### Iteration 2"
  e2e_has "e2e revise->pass: changed path" "fix.txt"
  e2e_has "e2e revise->pass: P3 listed" "a nit"
  pd=$(cd "$TESTS_DIR/../.." && pwd -P)
  sid=$(printf '%s\n' "$E_LOG" | sed -n 1p | sed 's/^--disallowedTools ScheduleWakeup,CronCreate,Monitor -p --session-id \([^ ]*\) .*/\1/')
  assert_eq "--disallowedTools ScheduleWakeup,CronCreate,Monitor -p --resume $sid --plugin-dir $pd --permission-mode bypassPermissions --output-format text /sdd:revise --loop" \
    "$(printf '%s\n' "$E_LOG" | sed -n 2p)" "e2e revise->pass: exact revise command line, same uuid"
  assert_false "e2e revise->pass: second verify has a new session id" \
    "$(printf '%s\n' "$E_LOG" | sed -n 3p | grep -qF -- "$sid"; echo $?)"
}

test_e2e_max_iterations() {
  e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  e2e_run --max 1
  assert_eq 1 "$E_RC" "e2e max: exit 1"
  assert_eq 1 "$E_CALLS" "e2e max: no revise call"
  e2e_stop "e2e max" "max iterations"
  e2e_protocol "e2e max"
}

test_e2e_repetition() {
  e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_hook 2 'echo one > fix.txt'
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 3 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh still a bug')"
  e2e_run
  assert_eq 1 "$E_RC" "e2e repeat: exit 1"
  assert_eq 3 "$E_CALLS" "e2e repeat: stops before the second revise"
  e2e_stop "e2e repeat" "suspected repetition (same blocking findings as iteration 1)"
  # oscillation: {a} {b} {a}
  e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_hook 2 'echo one > fix.txt'
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 3 "$(v_revise 'SDD-LOOP-ISSUE: 1 P2 src/b.sh b bug')"
  fake_hook 4 'echo two > fix.txt'
  fake_out 4 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 5 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug again')"
  e2e_run
  assert_eq 1 "$E_RC" "e2e oscillation: exit 1"
  assert_eq 5 "$E_CALLS" "e2e oscillation: five calls"
  e2e_stop "e2e oscillation" "suspected repetition (same blocking findings as iteration 1)"
}

# All blocking issues NOT_REAL: one more verify gets the dismissed list (second opinion).
NR1='SDD-LOOP-DISPOSITION: 1 NOT_REAL works as designed\nSDD-LOOP-REVISED: 0 1 1\n'
BUG1='SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug'

test_e2e_second_opinion_pass() {
  local cmd3
  e2e_setup
  fake_out 1 "$(v_revise "$BUG1"'\nSDD-LOOP-ISSUE: 2 DOD tests-pass dod item')"
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 NOT_REAL works as designed\nSDD-LOOP-DISPOSITION: 2 NOT_REAL already covered\nSDD-LOOP-REVISED: 0 2 2\n'
  fake_hook 3 "cat \"\$(printf '%s\\n' \"\$(tail -n 1 \"\$SDD_LOOP_FAKE_LOG\")\" | sed \"s/.*--dismissed '\\(.*\\)'\$/\\1/\")\" > \"\$SDD_LOOP_FAKE_DIR/dismissed.seen\""
  fake_out 3 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "e2e second opinion: exit 0"
  assert_eq 3 "$E_CALLS" "e2e second opinion: verify, revise, verify"
  cmd3=$(printf '%s\n' "$E_LOG" | sed -n 3p)
  assert_true "e2e second opinion: verify gets the dismissed list" \
    "$(printf '%s\n' "$cmd3" | grep -qE -- "/sdd:verify $E_PLAN --loop --dismissed '[^']*dismissed\.lst'\$"; echo $?)"
  assert_true "e2e second opinion: list content" \
    "$(grep -qF 'P1 src/a.sh a bug: works as designed' "$E_FAKE/dismissed.seen"; echo $?)"
  e2e_has "e2e second opinion: distinct result" "PASS with dismissed issues"
  e2e_has "e2e second opinion: reason 1" "works as designed"
  e2e_has "e2e second opinion: reason 2" "already covered"
  e2e_protocol "e2e second opinion"
}

test_e2e_second_opinion_reraised() {
  e2e_setup
  fake_out 1 "$(v_revise "$BUG1")"
  fake_out 2 "$NR1"
  fake_out 3 "$(v_revise "$BUG1")"
  e2e_run
  assert_eq 1 "$E_RC" "e2e reraised: exit 1"
  assert_eq 3 "$E_CALLS" "e2e reraised: no cycle"
  e2e_stop "e2e reraised" "suspected repetition (same blocking findings as iteration 1)"
  e2e_has "e2e reraised: dismissed still listed" "works as designed"
}

test_e2e_second_opinion_only_once() {
  e2e_setup
  fake_out 1 "$(v_revise "$BUG1")"
  fake_out 2 "$NR1"
  fake_out 3 "$(v_revise 'SDD-LOOP-ISSUE: 1 P2 src/b.sh another problem')"
  fake_out 4 'SDD-LOOP-DISPOSITION: 1 NOT_REAL guarded upstream\nSDD-LOOP-REVISED: 0 1 1\n'
  e2e_run
  assert_eq 1 "$E_RC" "e2e only once: exit 1"
  assert_eq 4 "$E_CALLS" "e2e only once: no third verify"
  e2e_stop "e2e only once" "no confirmed defects"
  e2e_has "e2e only once: label" "dismissed by investigation, pending developer decision"
  e2e_has "e2e only once: reason" "guarded upstream"
}

# A new finding in the second opinion is fixed; later verifies keep receiving the list.
test_e2e_second_opinion_new_finding() {
  e2e_setup
  fake_out 1 "$(v_revise "$BUG1")"
  fake_out 2 "$NR1"
  fake_out 3 "$(v_revise 'SDD-LOOP-ISSUE: 1 P2 src/b.sh another problem')"
  fake_hook 4 'echo fixed > fix.txt'
  fake_out 4 'SDD-LOOP-DISPOSITION: 1 FIXED repaired\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 5 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "e2e new finding: exit 0"
  assert_eq 5 "$E_CALLS" "e2e new finding: five calls"
  assert_true "e2e new finding: last verify gets the list" \
    "$(printf '%s\n' "$E_LOG" | sed -n 5p | grep -qF -- '--loop --dismissed '; echo $?)"
  e2e_has "e2e new finding: distinct result" "PASS with dismissed issues"
}

test_e2e_second_opinion_gate_fail() {
  e2e_setup '`false`'
  fake_out 1 "$(v_revise "$BUG1")"
  fake_out 2 "$NR1"
  fake_out 3 "$(v_pass)"
  fake_out 4 'SDD-LOOP-DISPOSITION: 1 NOT_REAL flaky\nSDD-LOOP-REVISED: 0 1 1\n'
  e2e_run
  assert_eq 1 "$E_RC" "e2e second opinion gate fail: exit 1"
  assert_eq 4 "$E_CALLS" "e2e second opinion gate fail: verify, revise, verify, revise"
  e2e_stop "e2e second opinion gate fail" "no confirmed defects"
  e2e_has "e2e second opinion gate fail: runner verdict" "VERDICT: FAIL"
  e2e_has "e2e second opinion gate fail: first dismissal kept" "works as designed"
}

test_e2e_no_progress() {
  e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED claimed\nSDD-LOOP-REVISED: 1 0 1\n'
  e2e_run
  assert_eq 1 "$E_RC" "e2e no progress: exit 1"
  assert_eq 2 "$E_CALLS" "e2e no progress: no further verify"
  e2e_stop "e2e no progress" "no progress"
}

# A Feature test failing after revise does not stop the loop: it becomes a blocking issue of the
# next iteration and revise gets it (--tests <n> <details file>).
test_e2e_tests_fail_after_revise() {
  local addtest
  addtest="sed 's/^- \\*\\*Feature tests:\\*\\* .*/- **Feature tests:** \`true\`, \`test -f ok.flag\`/' $E_PLAN > p.tmp && mv p.tmp $E_PLAN"
  # fixed by the second revise
  e2e_setup
  addtest="sed 's/^- \\*\\*Feature tests:\\*\\* .*/- **Feature tests:** \`true\`, \`test -f ok.flag\`/' $E_PLAN > p.tmp && mv p.tmp $E_PLAN"
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_hook 2 "$addtest"
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 3 "$(v_pass)"
  fake_hook 4 'touch ok.flag'
  fake_out 4 'SDD-LOOP-DISPOSITION: 1 FIXED the test passes again\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 5 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "e2e tests fail after revise: loop goes on and succeeds"
  assert_eq 5 "$E_CALLS" "e2e tests fail after revise: verify, revise, verify, revise, verify"
  assert_true "e2e tests fail after revise: revise gets the failure" \
    "$(printf '%s\n' "$E_LOG" | sed -n 4p | grep -qE -- "/sdd:revise --loop --tests 1 '[^']*testfail\.1'\$"; echo $?)"
  e2e_has "e2e tests fail after revise: runner verdict" "VERDICT: FAIL"
  e2e_has "e2e tests fail after revise: failed command ids" "failed commands: A2"
  e2e_has "e2e tests fail after revise: issue in the next iteration" "tests-A2"
  # the failure stays: same failing commands after the fix attempt -> repetition stop
  e2e_setup
  addtest="sed 's/^- \\*\\*Feature tests:\\*\\* .*/- **Feature tests:** \`true\`, \`test -f ok.flag\`/' $E_PLAN > p.tmp && mv p.tmp $E_PLAN"
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_hook 2 "$addtest"
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 3 "$(v_pass)"
  fake_hook 4 'echo x >> y.txt'
  fake_out 4 'SDD-LOOP-DISPOSITION: 1 FIXED tried\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 5 "$(v_pass)"
  e2e_run
  assert_eq 1 "$E_RC" "e2e tests keep failing: exit 1"
  assert_eq 5 "$E_CALLS" "e2e tests keep failing: stops at the second verify after the attempt"
  e2e_stop "e2e tests keep failing" "suspected repetition (same blocking findings as iteration 2)"
  # revise says the failure is not real: developer decision
  e2e_setup
  addtest="sed 's/^- \\*\\*Feature tests:\\*\\* .*/- **Feature tests:** \`true\`, \`test -f ok.flag\`/' $E_PLAN > p.tmp && mv p.tmp $E_PLAN"
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_hook 2 "$addtest"
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 3 "$(v_pass)"
  fake_out 4 'SDD-LOOP-DISPOSITION: 1 NOT_REAL flaky and unrelated to the change\nSDD-LOOP-REVISED: 0 1 1\n'
  e2e_run
  assert_eq 1 "$E_RC" "e2e tests failure not real: exit 1"
  e2e_stop "e2e tests failure not real" "no confirmed defects"
  e2e_has "e2e tests failure not real: reason kept" "flaky and unrelated to the change"
  # max iterations with a pending failure: stops, report names it
  e2e_setup
  addtest="sed 's/^- \\*\\*Feature tests:\\*\\* .*/- **Feature tests:** \`true\`, \`test -f ok.flag\`/' $E_PLAN > p.tmp && mv p.tmp $E_PLAN"
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_hook 2 "$addtest"
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 3 "$(v_pass)"
  e2e_run --max 2
  assert_eq 1 "$E_RC" "e2e tests fail, max reached: exit 1"
  e2e_stop "e2e tests fail, max reached" "max iterations"
  e2e_has "e2e tests fail, max reached: failure listed as blocking" "tests-A2"
}

# The final gate failing (verify found nothing) goes to revise instead of stopping.
test_e2e_final_gate_fail() {
  e2e_setup '`test -f ok.flag`'
  fake_out 1 "$(v_pass)"
  fake_hook 2 'touch ok.flag'
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED the failing test passes\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 3 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "e2e gate fail: revise repairs it, exit 0"
  assert_eq 3 "$E_CALLS" "e2e gate fail: verify, revise, verify"
  assert_true "e2e gate fail: revise gets the failure" \
    "$(printf '%s\n' "$E_LOG" | sed -n 2p | grep -qE -- "/sdd:revise --loop --tests 1 '[^']*testfail\.1'\$"; echo $?)"
  e2e_has "e2e gate fail: decision recorded" "final test gate failed: revise"
  # REVISE with P3 only also goes to the gate; the failure gets the next ordinal
  e2e_setup '`test -f ok.flag`'
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P3 src/a.sh nit')"
  fake_hook 2 'touch ok.flag'
  fake_out 2 'SDD-LOOP-DISPOSITION: 2 FIXED the failing test passes\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 3 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "e2e gate fail (P3 only): exit 0"
  assert_true "e2e gate fail (P3 only): failure is issue 2" \
    "$(printf '%s\n' "$E_LOG" | sed -n 2p | grep -qE -- "/sdd:revise --loop --tests 2 '"; echo $?)"
  # the gate runs Feature tests only: a failing full suite never reaches the loop
  e2e_setup
  printf '# Plan\n\n## Test Commands\n\n- **Feature tests:** `true`\n- **Full suite:** `false`\n\n## Manual verification\n\n- look\n' > "$E_REPO/$E_PLAN"
  ( cd "$E_REPO" && git add -A && git commit -q -m plan2 ) >/dev/null 2>&1
  fake_out 1 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "e2e full suite not run: exit 0 despite a failing Full suite"
  e2e_has "e2e full suite not run: report says so" "full suite is left to sdd:finalize"
  e2e_has "e2e full suite not run: phase B skipped" "VERDICT: PASS"
}

test_e2e_tests_modify_repo() {
  e2e_setup '`touch generated.txt`'
  fake_out 1 "$(v_pass)"
  e2e_run
  assert_eq 2 "$E_RC" "e2e tests modify repo: exit 2"
  e2e_stop "e2e tests modify repo" "tests modified the repository"
}

# A tracked file changed between the verify postcondition and the gate snapshot must
# not be accepted as reviewed code. A wrapper overrides decide_blocking (called after
# the postconditions, before the gate) to edit a tracked file.
test_e2e_gate_baseline_differs_from_verified() {
  local wrap save
  e2e_setup
  wrap="$E_FAKE/wrap.sh"
  {
    printf '. "%s"\n' "$SCRIPT"
    printf 'eval "$(declare -f decide_blocking | sed "1s/^decide_blocking/_orig_decide_blocking/")"\n'
    printf 'decide_blocking() { _orig_decide_blocking "$@" || return $?; echo drift >> docs/plan.md; }\n'
    printf 'main "$@"\nexit $?\n'
  } > "$wrap"
  fake_out 1 "$(v_pass)"
  save="$SCRIPT"; SCRIPT="$wrap"
  e2e_run
  SCRIPT="$save"
  assert_eq 2 "$E_RC" "e2e gate baseline drift: exit 2"
  assert_eq 1 "$E_CALLS" "e2e gate baseline drift: only the verify call"
  e2e_stop "e2e gate baseline drift" "the repository changed between verify and the final test gate"
}

test_e2e_verify_errors() {
  e2e_setup
  fake_out 1 "$(v_pass)" 3
  e2e_run
  assert_eq 2 "$E_RC" "e2e verify non-zero exit: 2"
  e2e_protocol "e2e verify non-zero exit"
  e2e_setup
  fake_out 1 'SDD-LOOP-VERDICT: ERROR codex unavailable\n'
  e2e_run
  assert_eq 2 "$E_RC" "e2e verify ERROR: 2"
  e2e_has "e2e verify ERROR: reason in report" "codex unavailable"
  e2e_setup
  fake_out 1 'review\nSDD-LOOP-VERDICT: PASS\n'
  e2e_run
  assert_eq 2 "$E_RC" "e2e verify protocol error (no BASE): 2"
  e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh bug')"
  fake_hook 1 'echo x > touched.txt'
  e2e_run
  assert_eq 2 "$E_RC" "e2e verify modified a file: 2"
  assert_eq 1 "$E_CALLS" "e2e verify modified a file: no revise"
  e2e_stop "e2e verify modified a file" "verify modified the implementation"
  e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh bug')"
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n' 1
  e2e_run
  assert_eq 2 "$E_RC" "e2e revise non-zero exit: 2"
  e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh bug')"
  fake_out 2 'SDD-LOOP-REVISED: ERROR cannot reproduce\n'
  e2e_run
  assert_eq 2 "$E_RC" "e2e revise ERROR: 2"
  e2e_has "e2e revise ERROR: reason in report" "cannot reproduce"
}

test_e2e_timeouts() {
  e2e_setup
  fake_hook 1 'sleep 8'
  fake_out 1 "$(v_pass)"
  E_UNIT=1 e2e_run --timeout 1
  assert_eq 2 "$E_RC" "e2e verify timeout: 2"
  e2e_has "e2e verify timeout: reason" "timed out"
  e2e_protocol "e2e verify timeout"
  e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh bug')"
  fake_hook 2 'echo partial > fix.txt; sleep 8'
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  E_UNIT=1 e2e_run --timeout 1
  assert_eq 2 "$E_RC" "e2e revise timeout: 2"
  e2e_has "e2e revise timeout: reason" "timed out"
  e2e_has "e2e revise timeout: unverified note" "changes since revise 1 started are unverified"
  e2e_has "e2e revise timeout: changed path" "fix.txt"
}

test_e2e_feature_commands() {
  e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_hook 2 "sed 's/^- \\*\\*Feature tests:\\*\\* .*/- **Feature tests:** \`true\`, \`echo added\`/' $E_PLAN > p.tmp && mv p.tmp $E_PLAN"
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 3 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "e2e Feature command added: accepted, exit 0"
  e2e_setup '`true`, `echo two`'
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_hook 2 "sed 's/^- \\*\\*Feature tests:\\*\\* .*/- **Feature tests:** \`true\`/' $E_PLAN > p.tmp && mv p.tmp $E_PLAN"
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  e2e_run
  assert_eq 2 "$E_RC" "e2e Feature command removed: 2"
  assert_eq 2 "$E_CALLS" "e2e Feature command removed: no further call"
}

test_e2e_preflight_failure_no_run_line() {
  e2e_setup
  git -C "$E_REPO" checkout -q main
  e2e_run
  assert_eq 2 "$E_RC" "e2e preflight: exit 2"
  assert_eq "" "$E_OUT" "e2e preflight: nothing on stdout"
  assert_eq 0 "$E_CALLS" "e2e preflight: no claude call"
}

# A report write failure while recording the stop forces exit 2.
test_finalize_stop_record_failure() {
  local r
  r=$(mk_loop_repo); : > "$r/dirty.lst"
  rrun "$r" "$HDR"' report_run_header; cp "$REPORT_PATH" n.tmp; mv n.tmp "$REPORT_PATH"; finalize 1 "max iterations" verify'
  assert_eq 2 "$R2_RC" "finalize: stop-record write failure -> exit 2"
  assert_eq "SDD-LOOP-EXIT: r1 2" "$R2_OUT" "finalize: stop-record write failure -> EXIT 2"
}

test_e2e_pass_first_iteration
test_e2e_revise_then_pass
test_e2e_max_iterations
test_e2e_repetition
test_e2e_second_opinion_pass
test_e2e_second_opinion_reraised
test_e2e_second_opinion_only_once
test_e2e_second_opinion_new_finding
test_e2e_second_opinion_gate_fail
test_e2e_no_progress
test_e2e_tests_fail_after_revise
test_e2e_final_gate_fail
test_e2e_tests_modify_repo
test_e2e_gate_baseline_differs_from_verified
test_e2e_verify_errors
test_e2e_timeouts
test_e2e_feature_commands
test_e2e_preflight_failure_no_run_line
test_finalize_stop_record_failure

# ---- Task 11: issue-log update and finalization order ---------------------------

LOG_ORIG="# Issue 2 log

## What's new in the app

new stuff

## What was built

built text

## Verification

Not yet verified

## Notes

trailing text without newline"
# il_mode <file>: octal permission bits.
il_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
# il_split <file> <head-out> <tail-out>: bytes up to and including the "## Verification"
# line, and bytes from the "## Notes" line on (cmp-able, trailing newline exact).
il_split() {
  local hn tn
  hn=$(grep -n '^## Verification' "$1" | head -n 1 | cut -d: -f1)
  tn=$(grep -n '^## Notes' "$1" | head -n 1 | cut -d: -f1)
  head -n "$hn" "$1" > "$2"
  tail -n +"$tn" "$1" > "$3"
}
# il_repo: a loop repo with an issue plan and its log (docs/01-x-1-ISSUE-2-LOG.md).
il_repo() {
  local r
  r=$(mk_loop_repo)
  printf '# Plan\n' > "$r/docs/01-x-3-PLAN-2.md"
  printf '%s' "$LOG_ORIG" > "$r/docs/01-x-1-ISSUE-2-LOG.md"
  printf '%s' "$r"
}
IL_VARS='PLAN_ABS="$REPO_ROOT/docs/01-x-3-PLAN-2.md"; FIN_REASON="r"; FIN_PHASE=verify; LOOP_REVISE_RAN=""; IT_BLK=/nonexistent; IT_P3=/nonexistent; LOOP_FIXED_FILE=/nonexistent; LOOP_DISMISSED_FILE=/nonexistent; T_RUNDIR="";'

test_find_issue_log() {
  local r
  r=$(mk_loop_repo)
  : > "$r/docs/01-x-1-ISSUE-2-LOG.md"; : > "$r/docs/01-x-5-ISSUE-2-LOG.md"; : > "$r/docs/01-x-12-ISSUE-2-LOG.md"
  : > "$r/docs/01-x-9-ISSUE-3-LOG.md"; : > "$r/docs/01-x-y-9-ISSUE-2-LOG.md"; : > "$r/docs/02-x-9-ISSUE-2-LOG.md"
  rrun "$r" 'find_issue_log "$REPO_ROOT/docs/01-x-3-PLAN-2.md"'
  assert_eq 0 "$R2_RC" "find_issue_log: found"
  assert_eq "$r/docs/01-x-12-ISSUE-2-LOG.md" "$R2_OUT" "find_issue_log: highest file-id, same slug and N only"
  rrun "$r" 'find_issue_log "$REPO_ROOT/docs/01-x-3-PLAN.md"'
  assert_eq 1 "$R2_RC" "find_issue_log: non-issue plan -> none"
  assert_eq "" "$R2_OUT" "find_issue_log: non-issue plan prints nothing"
  rrun "$r" 'find_issue_log "$REPO_ROOT/docs/01-x-3-PLAN-7.md"'
  assert_eq 1 "$R2_RC" "find_issue_log: no log for N -> none"
  : > "$r/docs/02-verify-revise-loop-1-ISSUE-1-LOG.md"
  rrun "$r" 'find_issue_log "$REPO_ROOT/docs/02-verify-revise-loop-4-PLAN-1.md"'
  assert_eq "$r/docs/02-verify-revise-loop-1-ISSUE-1-LOG.md" "$R2_OUT" "find_issue_log: dashed slug"
}

test_update_issue_log_preserves() {
  local r log
  r=$(il_repo); log="$r/docs/01-x-1-ISSUE-2-LOG.md"
  cp "$log" "$r/orig"
  rrun "$r" "$IL_VARS"' FIN_CODE=0; update_issue_log "$REPO_ROOT/docs/01-x-1-ISSUE-2-LOG.md"'
  assert_eq 0 "$R2_RC" "update_issue_log: ok"
  il_split "$r/orig" "$r/oh" "$r/ot"; il_split "$log" "$r/nh" "$r/nt"
  assert_true "update_issue_log: bytes before the section kept" "$(cmp -s "$r/oh" "$r/nh"; echo $?)"
  assert_true "update_issue_log: bytes after the section kept (no trailing newline)" "$(cmp -s "$r/ot" "$r/nt"; echo $?)"
  assert_true "update_issue_log: status line written" "$(grep -qx 'Verified' "$log"; echo $?)"
  assert_false "update_issue_log: old content gone" "$(grep -q 'Not yet verified' "$log"; echo $?)"
  assert_eq 1 "$(grep -c '^## Verification' "$log")" "update_issue_log: one heading"
  assert_eq "01-x-1-ISSUE-2-LOG.md 01-x-3-PLAN-2.md plan.md " "$(ls "$r/docs" | sort | tr '\n' ' ')" "update_issue_log: no temp file left"
  # CRLF
  printf '# L\r\n\r\n## What was built\r\n\r\nbuilt\r\n\r\n## Verification\r\n\r\nNot yet verified\r\n\r\n## Notes\r\n\r\nend\r\n' > "$log"
  cp "$log" "$r/orig"
  rrun "$r" "$IL_VARS"' FIN_CODE=0; update_issue_log "$REPO_ROOT/docs/01-x-1-ISSUE-2-LOG.md"'
  assert_eq 0 "$R2_RC" "update_issue_log CRLF: ok"
  il_split "$r/orig" "$r/oh" "$r/ot"; il_split "$log" "$r/nh" "$r/nt"
  assert_true "update_issue_log CRLF: before kept" "$(cmp -s "$r/oh" "$r/nh"; echo $?)"
  assert_true "update_issue_log CRLF: after kept" "$(cmp -s "$r/ot" "$r/nt"; echo $?)"
  assert_true "update_issue_log CRLF: new lines use CRLF" "$(grep -q $'^Verified\r$' "$log"; echo $?)"
  # permissions
  printf '%s' "$LOG_ORIG" > "$log"; chmod 640 "$log"
  rrun "$r" "$IL_VARS"' FIN_CODE=0; update_issue_log "$REPO_ROOT/docs/01-x-1-ISSUE-2-LOG.md"'
  assert_eq 640 "$(il_mode "$log")" "update_issue_log: permissions preserved"
}

test_update_issue_log_heading_count() {
  local r log
  r=$(il_repo); log="$r/docs/01-x-1-ISSUE-2-LOG.md"
  printf '# L\n\n## What was built\n\nx\n' > "$log"; cp "$log" "$r/orig"
  rrun "$r" "$IL_VARS"' FIN_CODE=0; update_issue_log "$REPO_ROOT/docs/01-x-1-ISSUE-2-LOG.md"'
  assert_eq 2 "$R2_RC" "update_issue_log: no heading -> 2"
  assert_true "update_issue_log: no heading -> untouched" "$(cmp -s "$r/orig" "$log"; echo $?)"
  printf '# L\n\n## Verification\n\na\n\n## Verification\n\nb\n' > "$log"; cp "$log" "$r/orig"
  rrun "$r" "$IL_VARS"' FIN_CODE=0; update_issue_log "$REPO_ROOT/docs/01-x-1-ISSUE-2-LOG.md"'
  assert_eq 2 "$R2_RC" "update_issue_log: two headings -> 2"
  assert_true "update_issue_log: two headings -> untouched" "$(cmp -s "$r/orig" "$log"; echo $?)"
  assert_eq "01-x-1-ISSUE-2-LOG.md 01-x-3-PLAN-2.md plan.md " "$(ls "$r/docs" | sort | tr '\n' ' ')" "update_issue_log: no temp file after failure"
  # a rename failure leaves the log untouched and no temp file
  printf '%s' "$LOG_ORIG" > "$log"; cp "$log" "$r/orig"
  rrun "$r" "$IL_VARS"' FIN_CODE=0; mv() { return 1; }; update_issue_log "$REPO_ROOT/docs/01-x-1-ISSUE-2-LOG.md"'
  assert_eq 2 "$R2_RC" "update_issue_log: rename failure -> 2"
  assert_true "update_issue_log: rename failure -> untouched" "$(cmp -s "$r/orig" "$log"; echo $?)"
  assert_eq "01-x-1-ISSUE-2-LOG.md 01-x-3-PLAN-2.md plan.md " "$(ls "$r/docs" | sort | tr '\n' ' ')" "update_issue_log: no temp file after rename failure"
  # a write that fails midway (after the heading, inside the body pipeline) fails closed
  printf '%s' "$LOG_ORIG" > "$log"; cp "$log" "$r/orig"
  rrun "$r" "$IL_VARS"' FIN_CODE=0; printf() { if [ "${1:-}" = "%s%s" ] && [ "${2:-}" = Verified ]; then return 1; fi; builtin printf "$@"; }; update_issue_log "$REPO_ROOT/docs/01-x-1-ISSUE-2-LOG.md"'
  assert_eq 2 "$R2_RC" "update_issue_log: mid-write failure -> 2"
  assert_true "update_issue_log: mid-write failure -> untouched" "$(cmp -s "$r/orig" "$log"; echo $?)"
  assert_eq "01-x-1-ISSUE-2-LOG.md 01-x-3-PLAN-2.md plan.md " "$(ls "$r/docs" | sort | tr '\n' ' ')" "update_issue_log: no temp file after mid-write failure"
}

test_update_issue_log_fenced_headings() {
  local r log f
  r=$(il_repo); log="$r/docs/01-x-1-ISSUE-2-LOG.md"
  for f in '```' '~~~'; do
    # a fenced example plus the real section: only the real section is replaced
    printf '# L\n\n## What was built\n\nExample:\n\n%s\n## Verification\n\nstale example\n\n## Notes\n%s\n\n## Verification\n\nNot yet verified\n\n## Notes\n\nend\n' "$f" "$f" > "$log"
    cp "$log" "$r/orig"
    rrun "$r" "$IL_VARS"' FIN_CODE=0; update_issue_log "$REPO_ROOT/docs/01-x-1-ISSUE-2-LOG.md"'
    assert_eq 0 "$R2_RC" "update_issue_log fenced $f: example + real section -> ok"
    assert_true "update_issue_log fenced $f: example kept byte for byte" "$(head -n 11 "$log" | cmp -s - <(head -n 11 "$r/orig"); echo $?)"
    assert_true "update_issue_log fenced $f: stale example text kept" "$(grep -q '^stale example$' "$log"; echo $?)"
    assert_false "update_issue_log fenced $f: real section replaced" "$(grep -q 'Not yet verified' "$log"; echo $?)"
    assert_true "update_issue_log fenced $f: tail kept" "$(tail -n 3 "$log" | cmp -s - <(tail -n 3 "$r/orig"); echo $?)"
    assert_eq 2 "$(grep -c '^## Verification' "$log")" "update_issue_log fenced $f: example and real heading present"
    # only a fenced heading: fails closed
    printf '# L\n\n%s\n## Verification\n\nx\n%s\n\n## Notes\n\nend\n' "$f" "$f" > "$log"; cp "$log" "$r/orig"
    rrun "$r" "$IL_VARS"' FIN_CODE=0; update_issue_log "$REPO_ROOT/docs/01-x-1-ISSUE-2-LOG.md"'
    assert_eq 2 "$R2_RC" "update_issue_log fenced $f: only fenced heading -> 2"
    assert_true "update_issue_log fenced $f: only fenced heading -> untouched" "$(cmp -s "$r/orig" "$log"; echo $?)"
    # a fenced "## Notes" inside the real section does not end it
    printf '# L\n\n## Verification\n\nold status\n\n%s\n## Notes\nfenced stale\n%s\n\nmore stale\n\n## Notes\n\nend\n' "$f" "$f" > "$log"
    rrun "$r" "$IL_VARS"' FIN_CODE=0; update_issue_log "$REPO_ROOT/docs/01-x-1-ISSUE-2-LOG.md"'
    assert_eq 0 "$R2_RC" "update_issue_log fenced $f: fenced Notes in section -> ok"
    assert_false "update_issue_log fenced $f: no stale lines (fenced)" "$(grep -q 'fenced stale' "$log"; echo $?)"
    assert_false "update_issue_log fenced $f: no stale lines (after fence)" "$(grep -q 'more stale' "$log"; echo $?)"
    assert_false "update_issue_log fenced $f: no stale lines (old status)" "$(grep -q 'old status' "$log"; echo $?)"
    assert_eq "## Notes" "$(grep '^## Notes' "$log" | tail -n 1)" "update_issue_log fenced $f: real Notes kept"
    assert_eq "end" "$(tail -n 1 "$log")" "update_issue_log fenced $f: tail kept"
  done
}

test_count_headings_fenced() {
  local r
  r=$(mk_loop_repo)
  printf '## Verification\n```\n## Verification\n```\n~~~~\n## Verification\n~~~\n## Verification\n~~~~\n  ```md\n## Verification\n  ```\n```a`b\n## Verification\n' > "$r/f.md"
  rrun "$r" '_vrl_count_headings "$REPO_ROOT/f.md"'
  assert_eq 2 "$R2_OUT" "_vrl_count_headings: fenced headings ignored (info string with backtick is no fence)"
  printf '# L\n```\n## Verification\n```\n' > "$r/f.md"
  rrun "$r" '_vrl_count_headings "$REPO_ROOT/f.md"'
  assert_eq 0 "$R2_OUT" "_vrl_count_headings: only fenced heading -> 0"
  printf '~~~\n## Verification\n```\n## Verification\n~~~\n## Verification\n' > "$r/f.md"
  rrun "$r" '_vrl_count_headings "$REPO_ROOT/f.md"'
  assert_eq 1 "$R2_OUT" "_vrl_count_headings: ~~~ fence not closed by backticks"
}

test_render_verification() {
  local r
  r=$(mk_loop_repo)
  printf 'P1\tsrc/a.sh\ta bug\n' > "$r/blk"; printf 'P3\tsrc/b.sh\ta nit\n' > "$r/p3"
  printf 'P1 src/a.sh a bug\n' > "$r/fixed"
  printf 'P2 src/c.sh other: works as designed\n' > "$r/dism"
  rrun "$r" 'IT_P3="$REPO_ROOT/p3"; IT_BLK="$REPO_ROOT/blk"; FIN_REASON=x; FIN_PHASE=verify; render_verification Verified'
  assert_eq "Verified" "$(printf '%s\n' "$R2_OUT" | sed -n 1p)" "render: Verified first line"
  assert_true "render: Verified lists the final P3 as non-blocking" "$(printf '%s\n' "$R2_OUT" | grep -q 'non-blocking.*a nit'; echo $?)"
  assert_false "render: Verified without revise lists no FIXED" "$(printf '%s\n' "$R2_OUT" | grep -q 'FIXED'; echo $?)"
  rrun "$r" 'IT_P3="$REPO_ROOT/p3"; LOOP_FIXED_FILE="$REPO_ROOT/fixed"; render_verification "Verified after fixes"'
  assert_eq "Verified after fixes" "$(printf '%s\n' "$R2_OUT" | sed -n 1p)" "render: Verified after fixes first line"
  assert_true "render: FIXED bullet" "$(printf '%s\n' "$R2_OUT" | grep -q 'FIXED.*a bug'; echo $?)"
  assert_true "render: P3 bullet" "$(printf '%s\n' "$R2_OUT" | grep -q 'a nit'; echo $?)"
  printf 'CMD-LINE\n' > "$r/tm"
  rrun "$r" 'IT_BLK="$REPO_ROOT/blk"; IT_P3="$REPO_ROOT/p3"; LOOP_DISMISSED_FILE="$REPO_ROOT/dism"; FIN_REASON="max iterations"; FIN_PHASE=verify; UNVERIFIED_REVISE_K=2; render_verification "Discrepancies remain"'
  assert_eq "Discrepancies remain" "$(printf '%s\n' "$R2_OUT" | sed -n 1p)" "render: Discrepancies first line"
  assert_true "render: stop reason is the first bullet" "$(printf '%s\n' "$R2_OUT" | grep '^- ' | sed -n 1p | grep -q 'max iterations'; echo $?)"
  assert_true "render: blocking issue" "$(printf '%s\n' "$R2_OUT" | grep -q 'src/a.sh.*a bug'; echo $?)"
  assert_true "render: dismissed label" "$(printf '%s\n' "$R2_OUT" | grep -q 'dismissed by investigation, pending developer decision'; echo $?)"
  assert_true "render: dismissed issue" "$(printf '%s\n' "$R2_OUT" | grep -q 'works as designed'; echo $?)"
  assert_true "render: unverified note" "$(printf '%s\n' "$R2_OUT" | grep -qi 'unverified'; echo $?)"
  # failed test gate: results file
  mkdir -p "$r/run1"; printf '1 0 true\n2 1 false --flag\n3 0 echo ok\n' > "$r/run1/results"
  rrun "$r" 'IT_BLK=/nonexistent; IT_P3=/nonexistent; FIN_REASON="tests failing after revise"; FIN_PHASE=tests; T_RUNDIR="$REPO_ROOT/run1"; render_verification "Discrepancies remain"'
  assert_true "render: failed command listed" "$(printf '%s\n' "$R2_OUT" | grep -qF 'false --flag'; echo $?)"
  assert_false "render: passing command not listed" "$(printf '%s\n' "$R2_OUT" | grep -qF 'echo ok'; echo $?)"
  assert_true "render: run dir path" "$(printf '%s\n' "$R2_OUT" | grep -qF "$r/run1"; echo $?)"
  # missing results file
  rrun "$r" 'IT_BLK=/nonexistent; IT_P3=/nonexistent; FIN_REASON="x"; FIN_PHASE=tests; T_RUNDIR="$REPO_ROOT/nodir"; render_verification "Discrepancies remain"'
  assert_true "render: missing results" "$(printf '%s\n' "$R2_OUT" | grep -qF "failed commands unavailable, see $r/nodir"; echo $?)"
  # malformed line
  printf '1 0 true\nbroken\n2 1 false\n' > "$r/run1/results"
  rrun "$r" 'IT_BLK=/nonexistent; IT_P3=/nonexistent; FIN_REASON="x"; FIN_PHASE=tests; T_RUNDIR="$REPO_ROOT/run1"; render_verification "Discrepancies remain"'
  assert_true "render: malformed line" "$(printf '%s\n' "$R2_OUT" | grep -qF "failed commands unavailable, see $r/run1"; echo $?)"
  printf '1 xx true\n' > "$r/run1/results"
  rrun "$r" 'IT_BLK=/nonexistent; IT_P3=/nonexistent; FIN_REASON="x"; FIN_PHASE=tests; T_RUNDIR="$REPO_ROOT/run1"; render_verification "Discrepancies remain"'
  assert_true "render: non-numeric exit is malformed" "$(printf '%s\n' "$R2_OUT" | grep -qF "failed commands unavailable"; echo $?)"
}

# il_e2e_setup [log-text]: e2e_setup with an issue plan (docs/01-x-3-PLAN-2.md) and its log.
il_e2e_setup() {
  e2e_setup "${2:-}"
  ( cd "$E_REPO" && git mv docs/01-x-3-PLAN.md docs/01-x-3-PLAN-2.md ) >/dev/null
  printf '%s' "${1-$LOG_ORIG}" > "$E_REPO/docs/01-x-1-ISSUE-2-LOG.md"
  ( cd "$E_REPO" && git add -A && git commit -q -m issue ) >/dev/null 2>&1
  E_PLAN=docs/01-x-3-PLAN-2.md
  E_REPORT_FILE="$E_REPO/docs/01-x-4-PLAN-2-VERIFY.md"
  E_LOGFILE="$E_REPO/docs/01-x-1-ISSUE-2-LOG.md"
  E_BASE="main $(git -C "$E_REPO" rev-parse main)"
  cp "$E_LOGFILE" "$E_FAKE/log.orig"
}
e2e_log_unchanged() { assert_true "$1" "$(cmp -s "$E_FAKE/log.orig" "$E_LOGFILE"; echo $?)"; }
e2e_log_has() { assert_true "$1" "$(grep -qF -- "$2" "$E_LOGFILE"; echo $?)"; }

test_e2e_issue_log_success() {
  il_e2e_setup
  fake_out 1 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "e2e log pass: exit 0"
  assert_eq "$(printf '%s\n' "$E_OUT" | sed -n 2p)" "SDD-LOOP-EXIT: $(printf '%s\n' "$E_OUT" | sed -n 1p | cut -d' ' -f2) 0" "e2e log pass: EXIT line"
  e2e_log_has "e2e log pass: Verified" "Verified"
  assert_false "e2e log pass: no 'after fixes'" "$(grep -q 'after fixes' "$E_LOGFILE"; echo $?)"
  assert_false "e2e log pass: not-yet-verified replaced" "$(grep -q 'Not yet verified' "$E_LOGFILE"; echo $?)"
  e2e_has "e2e log pass: stop record says updated" "issue log: updated"
  # with revise, P3 of the final verify only
  il_e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug\nSDD-LOOP-ISSUE: 2 P3 src/old.sh an early nit')"
  fake_hook 2 'echo fixed > fix.txt'
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED repaired\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 3 "$(v_revise 'SDD-LOOP-ISSUE: 1 P3 src/final.sh a final nit')"
  e2e_run
  assert_eq 0 "$E_RC" "e2e log revise: exit 0"
  e2e_log_has "e2e log revise: status" "Verified after fixes"
  e2e_log_has "e2e log revise: FIXED bullet" "a bug"
  e2e_log_has "e2e log revise: final P3" "a final nit"
  assert_false "e2e log revise: earlier P3 not listed" "$(grep -q 'an early nit' "$E_LOGFILE"; echo $?)"
  e2e_has "e2e log revise: updated" "issue log: updated"
}

test_e2e_issue_log_discrepancies() {
  il_e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  e2e_run --max 1
  assert_eq 1 "$E_RC" "e2e log max: exit 1"
  e2e_log_has "e2e log max: status" "Discrepancies remain"
  e2e_log_has "e2e log max: reason" "max iterations"
  e2e_log_has "e2e log max: blocking issue" "a bug"
  e2e_has "e2e log max: updated" "issue log: updated"
  il_e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 NOT_REAL works as designed\nSDD-LOOP-REVISED: 0 1 1\n'
  fake_out 3 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  e2e_run
  assert_eq 1 "$E_RC" "e2e log dismissed: exit 1"
  e2e_log_has "e2e log dismissed: label" "dismissed by investigation, pending developer decision"
  e2e_log_has "e2e log dismissed: reason" "works as designed"
  # second opinion agrees: success, the log still lists the dismissed issue
  il_e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 NOT_REAL works as designed\nSDD-LOOP-REVISED: 0 1 1\n'
  fake_out 3 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "e2e log second opinion: exit 0"
  e2e_log_has "e2e log second opinion: status" "Verified"
  assert_false "e2e log second opinion: nothing was fixed" "$(grep -q 'Verified after fixes' "$E_LOGFILE"; echo $?)"
  e2e_log_has "e2e log second opinion: dismissed listed" "works as designed"
  # failed test gate: revise says the failure is not real -> stop, the log names it
  il_e2e_setup "$LOG_ORIG" '`test -f ok.flag`'
  fake_out 1 "$(v_pass)"
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 NOT_REAL flaky\nSDD-LOOP-REVISED: 0 1 1\n'
  e2e_run
  assert_eq 1 "$E_RC" "e2e log gate fail: exit 1"
  e2e_log_has "e2e log gate fail: status" "Discrepancies remain"
  e2e_log_has "e2e log gate fail: reason" "no confirmed defects"
  e2e_log_has "e2e log gate fail: dismissed failure" "Feature tests failing"
  # tests failing after revise, max reached: the failure is a blocking issue in the log
  il_e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_hook 2 "sed 's/^- \\*\\*Feature tests:\\*\\* .*/- **Feature tests:** \`true\`, \`false\`/' $E_PLAN > p.tmp && mv p.tmp $E_PLAN"
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 3 "$(v_pass)"
  e2e_run --max 2
  assert_eq 1 "$E_RC" "e2e log after revise: exit 1"
  e2e_log_has "e2e log after revise: reason" "max iterations"
  e2e_log_has "e2e log after revise: failing tests listed" "tests-A2"
}

test_e2e_issue_log_untouched_cases() {
  # exit 2: untouched
  il_e2e_setup
  fake_out 1 'SDD-LOOP-VERDICT: ERROR boom\n'
  e2e_run
  assert_eq 2 "$E_RC" "e2e log error: exit 2"
  e2e_log_unchanged "e2e log error: log untouched"
  e2e_has "e2e log error: unchanged" "issue log: unchanged"
  # non-issue plan
  e2e_setup
  fake_out 1 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "e2e non-issue plan: exit 0"
  e2e_has "e2e non-issue plan: unchanged" "issue log: unchanged"
  # issue plan without a log: never created
  il_e2e_setup
  ( cd "$E_REPO" && git rm -q docs/01-x-1-ISSUE-2-LOG.md && git commit -q -m nolog ) >/dev/null 2>&1
  fake_out 1 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "e2e missing log: exit 0"
  assert_true "e2e missing log: not created" "$([ ! -e "$E_LOGFILE" ]; echo $?)"
  e2e_has "e2e missing log: unchanged" "issue log: unchanged"
  # no heading / two headings -> exit 2 phase issue-log, log untouched, EXIT printed
  il_e2e_setup '# L

## What was built

x
'
  fake_out 1 "$(v_pass)"
  e2e_run
  assert_eq 2 "$E_RC" "e2e no heading: exit 2"
  assert_eq "SDD-LOOP-EXIT: $(printf '%s\n' "$E_OUT" | sed -n 1p | cut -d' ' -f2) 2" "$(printf '%s\n' "$E_OUT" | tail -n 1)" "e2e no heading: EXIT 2"
  e2e_log_unchanged "e2e no heading: log untouched"
  e2e_has "e2e no heading: phase" "issue-log"
  e2e_has "e2e no heading: status" "issue log: failed"
  il_e2e_setup '## Verification

a

## Verification

b
'
  fake_out 1 "$(v_pass)"
  e2e_run
  assert_eq 2 "$E_RC" "e2e two headings: exit 2"
  e2e_log_unchanged "e2e two headings: log untouched"
}


test_e2e_issue_log_symlink_rejected() {
  local tgt before
  il_e2e_setup
  tgt="$E_REPO/docs/real-log.txt"
  mv "$E_LOGFILE" "$tgt"
  ln -s real-log.txt "$E_LOGFILE"
  ( cd "$E_REPO" && git add -A && git commit -q -m symlink ) >/dev/null 2>&1
  before=$(cksum < "$tgt")
  fake_out 1 "$(v_pass)"
  e2e_run
  assert_eq 2 "$E_RC" "e2e symlinked log: exit 2"
  assert_true "e2e symlinked log: still a symlink" "$([ -L "$E_LOGFILE" ]; echo $?)"
  assert_eq "$before" "$(cksum < "$tgt")" "e2e symlinked log: target untouched"
  assert_true "e2e symlinked log: target content" "$(cmp -s "$E_FAKE/log.orig" "$tgt"; echo $?)"
  e2e_has "e2e symlinked log: phase" "issue-log"
  e2e_has "e2e symlinked log: status" "issue log: failed"
}

# Dismissed issues of an earlier iteration still appear when the run later stops with exit 1.
test_e2e_issue_log_dismissed_across_iterations() {
  il_e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug\nSDD-LOOP-ISSUE: 2 P2 src/c.sh a doubtful thing')"
  fake_hook 2 'echo fixed > fix.txt'
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED repaired\nSDD-LOOP-DISPOSITION: 2 NOT_REAL works as designed\nSDD-LOOP-REVISED: 1 1 2\n'
  fake_out 3 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/b.sh another bug')"
  e2e_run --max 2
  assert_eq 1 "$E_RC" "e2e log dismissed+fixed: exit 1"
  e2e_log_has "e2e log dismissed+fixed: status" "Discrepancies remain"
  e2e_log_has "e2e log dismissed+fixed: label" "dismissed by investigation, pending developer decision"
  e2e_log_has "e2e log dismissed+fixed: issue" "a doubtful thing"
  e2e_log_has "e2e log dismissed+fixed: reason" "works as designed"
  assert_false "e2e log dismissed+fixed: fixed issue not dismissed" "$(grep 'dismissed by' "$E_LOGFILE" | grep -q 'a bug'; echo $?)"
}


test_cleanup_removes_issue_log_tmp() {
  local r
  r=$(mk_loop_repo); : > "$r/leftover.tmp"
  rrun "$r" 'ISSUE_LOG_TMP="$REPO_ROOT/leftover.tmp"; cleanup_resources'
  assert_true "cleanup_resources removes the issue-log temp file" "$([ ! -e "$r/leftover.tmp" ]; echo $?)"
}

# The stop record fails after the commit point: exit 2, EXIT line still printed,
# the log stays updated (the documented case).
test_finalize_record_failure_after_commit() {
  local r log
  r=$(il_repo); log="$r/docs/01-x-1-ISSUE-2-LOG.md"; : > "$r/dirty.lst"
  rrun "$r" "$HDR $IL_VARS"' report_run_header; cp "$REPORT_PATH" n.tmp; mv n.tmp "$REPORT_PATH"; finalize 0 "done" tests'
  assert_eq 2 "$R2_RC" "finalize: record failure after commit -> exit 2"
  assert_eq "SDD-LOOP-EXIT: r1 2" "$R2_OUT" "finalize: record failure after commit -> EXIT 2"
  assert_true "finalize: log already updated" "$(grep -qx 'Verified' "$log"; echo $?)"
}

# A signal (the TERM trap calls finalize) after the commit point leaves the log updated and is recorded as interrupted.
test_finalize_interrupt_after_commit() {
  local r log
  r=$(il_repo); log="$r/docs/01-x-1-ISSUE-2-LOG.md"; : > "$r/dirty.lst"
  rrun "$r" "$HDR $IL_VARS"' report_run_header; RUN_ID=r1; install_traps
    eval "_orig_$(declare -f update_issue_log)"
    update_issue_log() { _orig_update_issue_log "$@"; local rc=$?; finalize 143 "terminated (TERM)" tests; return $rc; }
    finalize 0 "done" tests'
  assert_eq 143 "$R2_RC" "finalize: interrupt after commit -> 143"
  assert_eq "SDD-LOOP-EXIT: r1 143" "$R2_OUT" "finalize: interrupt after commit -> EXIT 143"
  assert_true "finalize: interrupt after commit: log updated" "$(grep -qx 'Verified' "$log"; echo $?)"
  assert_true "finalize: interrupt after commit: recorded as interrupted" "$(grep -q 'Stop: .*terminated\|Stop: .*interrupted' "$r/$RNAME"; echo $?)"
  assert_true "finalize: interrupt after commit: log updated noted" "$(grep -q 'issue log: updated' "$r/$RNAME"; echo $?)"
}

# A signal (the TERM trap calls finalize) before the commit point (the rename) keeps the log unchanged.
test_issue_log_signal_before_commit_keeps_log() {
  local r log
  r=$(il_repo); log="$r/docs/01-x-1-ISSUE-2-LOG.md"; : > "$r/dirty.lst"
  cp "$log" "$r/orig"
  rrun "$r" "$HDR $IL_VARS"' report_run_header; RUN_ID=r1; install_traps
    chmod() { finalize 143 "terminated (TERM)" tests; command chmod "$@"; }
    finalize 0 "done" tests'
  assert_eq 143 "$R2_RC" "finalize: interrupt before commit -> 143"
  assert_eq "SDD-LOOP-EXIT: r1 143" "$R2_OUT" "finalize: interrupt before commit -> EXIT 143"
  assert_true "finalize: interrupt before commit: log untouched" "$(cmp -s "$r/orig" "$log"; echo $?)"
  assert_true "finalize: interrupt before commit: issue log unchanged noted" "$(grep -q 'issue log: unchanged' "$r/$RNAME"; echo $?)"
  assert_eq "" "$(ls "$r/docs" | grep -i 'tmp' | tr '\n' ' ')" "finalize: interrupt before commit: no temp file left"
}

# A signal during record_stop or cleanup_resources (after FIN_PENDING was last read) in a run
# that would exit 0 must still turn the exit code into 130/143; one EXIT line only.
test_finalize_signal_during_stop_record() {
  local r sig code
  r=$(mk_loop_repo)
  for sig in TERM INT; do
    code=143; [ "$sig" = INT ] && code=130
    drive "$r" 'RUN_ID=rs1; acquire_lock /p-1-PLAN.md; setup_tmp; install_traps
      eval "_orig_$(declare -f record_stop)"
      record_stop() { _orig_record_stop "$@"; local rc=$?; kill -'"$sig"' $$; return $rc; }
      finalize 0 done verify'
    assert_eq "$code" "$D_RC" "finalize: $sig during record_stop -> $code"
    assert_eq "SDD-LOOP-EXIT: rs1 $code" "$D_OUT" "finalize: $sig during record_stop -> one EXIT $code"
    drive "$r" 'RUN_ID=rs2; acquire_lock /p-1-PLAN.md; setup_tmp; install_traps
      eval "_orig_$(declare -f cleanup_resources)"
      cleanup_resources() { _orig_cleanup_resources "$@"; [ -z "${SDD_LOOP_FINALIZING:-}" ] || kill -'"$sig"' $$; }
      finalize 0 done verify'
    assert_eq "$code" "$D_RC" "finalize: $sig during cleanup_resources -> $code"
    assert_eq "SDD-LOOP-EXIT: rs2 $code" "$D_OUT" "finalize: $sig during cleanup_resources -> one EXIT $code"
  done
}

test_find_issue_log
test_update_issue_log_preserves
test_update_issue_log_heading_count
test_update_issue_log_fenced_headings
test_count_headings_fenced
test_render_verification
test_e2e_issue_log_success
test_e2e_issue_log_discrepancies
test_e2e_issue_log_untouched_cases
test_e2e_issue_log_symlink_rejected
test_e2e_issue_log_dismissed_across_iterations
test_cleanup_removes_issue_log_tmp
test_finalize_record_failure_after_commit
test_finalize_interrupt_after_commit
test_issue_log_signal_before_commit_keeps_log
test_finalize_signal_during_stop_record

# ---- Task 12: interruption ---------------------------------------------------------

# wait_file <file>: up to 10 s for <file> to exist.
wait_file() {
  local n=0
  while [ ! -e "$1" ]; do
    [ "$n" -lt 100 ] || return 1
    sleep 0.1
    n=$((n + 1))
  done
  return 0
}
# pg_gone <pgid>: up to 3 s for the whole process group to be gone.
pg_gone() {
  local n=0
  while kill -0 -- "-$1" 2>/dev/null; do
    [ "$n" -lt 30 ] || return 1
    sleep 0.1
    n=$((n + 1))
  done
  return 0
}
# sleep_hook: a claude hook that records the stub's pid (its own process group, see
# run_child) and whether CLAUDECODE is set, signals readiness, then sleeps.
sleep_hook() {
  printf '%s\n' '[ -z "${CLAUDECODE+x}" ] && touch "$SDD_LOOP_FAKE_DIR/no-claudecode"' \
    "${1:-:}" \
    'echo "$PPID" > "$SDD_LOOP_FAKE_DIR/child.tmp" && mv "$SDD_LOOP_FAKE_DIR/child.tmp" "$SDD_LOOP_FAKE_DIR/child.pid"' \
    'sleep 30'
}
# bg_start [args...]: the script on E_PLAN in the background (exec: E_PID is the
# script itself) with a private TMPDIR (E_TMPDIR).
bg_start() {
  E_TMPDIR=$(mktemp -d "$TEST_ROOT/tmpdir.XXXXXX")
  ( cd "$E_REPO" && PATH="$E_BIN:$PATH" SDD_LOOP_FAKE_DIR="$E_FAKE" \
    SDD_LOOP_FAKE_LOG="$E_FAKE/argv.log" SDD_LOOP_KILL_GRACE=1 \
    SDD_LOOP_TIME_UNIT="${E_UNIT:-}" TMPDIR="$E_TMPDIR" CLAUDECODE=1 \
    exec bash "$SCRIPT" "$E_PLAN" "$@" ) > "$E_FAKE/stdout" 2> "$E_FAKE/stderr" &
  E_PID=$!
}
# bg_finish: waits for the background script; sets E_RC, E_OUT, E_ERR, E_REPORT.
bg_finish() {
  wait "$E_PID"
  E_RC=$?
  E_OUT=$(cat "$E_FAKE/stdout")
  E_ERR=$(cat "$E_FAKE/stderr")
  E_REPORT=$(cat "$E_REPORT_FILE" 2>/dev/null)
}
# int_catchable: INT can be trapped here (not ignored on entry, e.g. a background run).
int_catchable() {
  bash -c 'trap "exit 7" INT; kill -INT $$; sleep 1; exit 0'
  [ "$?" = 7 ]
}
# e2e_interrupted <label> <code> <phase>: the common interruption assertions.
e2e_interrupted() {
  assert_eq "$2" "$E_RC" "$1: exit $2"
  e2e_protocol "$1"
  e2e_stop "$1" interrupted
  e2e_has "$1: phase" "- Phase: \`$3\`"
  e2e_has "$1: exit code in stop record" "- Exit code: $2"
  assert_true "$1: lock removed" "$([ ! -e "$E_REPO/.git/sdd-verify-revise-loop.lock" ]; echo $?)"
}

test_e2e_term_during_verify() {
  local start child
  e2e_setup
  fake_hook 1 "$(sleep_hook)"
  start=$SECONDS
  bg_start
  if ! wait_file "$E_FAKE/child.pid"; then
    assert_true "TERM verify: fake claude started" 1
    kill -KILL "$E_PID" 2>/dev/null
    return
  fi
  child=$(cat "$E_FAKE/child.pid")
  kill -TERM "$E_PID"
  bg_finish
  e2e_interrupted "TERM verify" 143 verify
  assert_eq 1 "$(printf '%s\n' "$E_OUT" | grep -c '^SDD-LOOP-EXIT:')" "TERM verify: one EXIT line"
  assert_true "TERM verify: child process group gone" "$(pg_gone "$child"; echo $?)"
  assert_eq "" "$(ls "$E_TMPDIR" | grep '^sdd-loop' )" "TERM verify: temp dir removed"
  assert_true "TERM verify: CLAUDECODE absent for claude" "$([ -e "$E_FAKE/no-claudecode" ]; echo $?)"
  assert_eq 0 "$(printf '%s\n' "$E_REPORT" | grep -c 'are unverified')" "TERM verify: no unverified note"
  e2e_has "TERM verify: iteration section" "### Iteration 1"
  assert_true "TERM verify: prompt (no 30 s wait)" "$([ $((SECONDS - start)) -lt 15 ]; echo $?)"
}

test_e2e_int_foreground() {
  local child
  if ! int_catchable; then
    echo "SKIP: INT is ignored in this shell (background run); INT test not run" >&2
    return
  fi
  e2e_setup
  fake_hook 1 "$(sleep_hook)"
  (
    wait_file "$E_FAKE/child.pid" || exit 1
    kill -INT "$(head -n 1 "$E_REPO/.git/sdd-verify-revise-loop.lock/pid")"
  ) &
  E_TMPDIR=$(mktemp -d "$TEST_ROOT/tmpdir.XXXXXX")
  TMPDIR="$E_TMPDIR" e2e_run
  wait
  child=$(cat "$E_FAKE/child.pid" 2>/dev/null)
  e2e_interrupted "INT foreground" 130 verify
  assert_true "INT foreground: child process group gone" "$([ -n "$child" ] && pg_gone "$child"; echo $?)"
  assert_eq "" "$(ls "$E_TMPDIR" | grep '^sdd-loop')" "INT foreground: temp dir removed"
}

test_e2e_term_during_runner() {
  local cmdpid
  e2e_setup "\`echo \$\$ > $TEST_ROOT/runner-cmd.pid; sleep 30\`"
  rm -f "$TEST_ROOT/runner-cmd.pid"
  fake_out 1 "$(v_pass)"
  bg_start
  if ! wait_file "$TEST_ROOT/runner-cmd.pid"; then
    assert_true "TERM runner: test command started" 1
    kill -KILL "$E_PID" 2>/dev/null
    return
  fi
  cmdpid=$(cat "$TEST_ROOT/runner-cmd.pid")
  kill -TERM "$E_PID"
  bg_finish
  e2e_interrupted "TERM runner" 143 tests
  assert_true "TERM runner: test command gone" "$(gone "$cmdpid"; echo $?)"
  assert_eq "" "$(ls "$E_TMPDIR" | grep '^sdd-loop')" "TERM runner: temp dir removed"
}

test_e2e_term_during_revise() {
  local child
  e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_hook 2 "$(sleep_hook 'echo partial > fix.txt')"
  bg_start
  if ! wait_file "$E_FAKE/child.pid"; then
    assert_true "TERM revise: fake claude started" 1
    kill -KILL "$E_PID" 2>/dev/null
    return
  fi
  child=$(cat "$E_FAKE/child.pid")
  kill -TERM "$E_PID"
  bg_finish
  e2e_interrupted "TERM revise" 143 revise
  assert_true "TERM revise: child process group gone" "$(pg_gone "$child"; echo $?)"
  e2e_has "TERM revise: unverified note" "remaining issues = last verified findings (iteration 1); changes since revise 1 started are unverified"
  e2e_has "TERM revise: changed path listed" "fix.txt"
  assert_true "TERM revise: CLAUDECODE absent for revise" "$([ -e "$E_FAKE/no-claudecode" ]; echo $?)"
}

# A crashed run (SIGKILL: no trap runs) leaves its lock; the next run is refused.
test_e2e_crash_leftover_lock() {
  local child lock
  e2e_setup
  lock="$E_REPO/.git/sdd-verify-revise-loop.lock"
  fake_hook 1 "$(sleep_hook)"
  E_UNIT=1 bg_start --timeout 3
  if ! wait_file "$E_FAKE/child.pid"; then
    assert_true "crash: fake claude started" 1
    kill -KILL "$E_PID" 2>/dev/null
    return
  fi
  child=$(cat "$E_FAKE/child.pid")
  kill -KILL "$E_PID"
  wait "$E_PID" 2>/dev/null
  kill -KILL -- "-$child" 2>/dev/null
  assert_true "crash: lock left behind" "$([ -d "$lock" ]; echo $?)"
  rm -f "$E_FAKE/claude.1.hook" "$E_FAKE/count"
  fake_out 1 "$(v_pass)"
  e2e_run
  assert_eq 2 "$E_RC" "crash: second run refused with exit 2"
  assert_eq "" "$E_OUT" "crash: second run prints nothing on stdout"
  assert_true "crash: refusal names the recovery command" "$(printf '%s' "$E_ERR" | grep -qF "rm -r $lock"; echo $?)"
  assert_eq 0 "$E_CALLS" "crash: second run calls no claude"
  assert_true "crash: lock still in place" "$([ -d "$lock" ]; echo $?)"
  rm -r "$lock"
}

# A signal after the lock and traps but before SDD-LOOP-RUN: no EXIT line (stdout
# stays empty, as for any failure before RUN), interrupted exit code, cleanup done.
test_signal_before_run_line() {
  local sig code tmpf r lock
  for sig in TERM INT; do
    if [ "$sig" = INT ] && ! int_catchable; then
      echo "SKIP: INT is ignored in this shell; pre-RUN INT case not run" >&2
      continue
    fi
    code=143; [ "$sig" = INT ] && code=130
    e2e_setup
    r=$E_REPO; lock="$r/.git/sdd-verify-revise-loop.lock"
    tmpf="$TEST_ROOT/pre-run.tmpdir"; rm -f "$tmpf"
    drive "$r" 'PATH="'"$E_BIN"':$PATH"
      report_path_check() { echo "$TMP_DIR" > "'"$tmpf"'"; kill -'"$sig"' $$; sleep 1; return 0; }
      main "'"$E_PLAN"'"'
    assert_eq "$code" "$D_RC" "pre-RUN $sig: exit $code"
    assert_eq "" "$D_OUT" "pre-RUN $sig: stdout empty (no EXIT without RUN)"
    assert_true "pre-RUN $sig: lock removed" "$([ ! -e "$lock" ]; echo $?)"
    assert_true "pre-RUN $sig: temp dir path recorded" "$([ -n "$(cat "$tmpf" 2>/dev/null)" ]; echo $?)"
    assert_true "pre-RUN $sig: temp dir removed" "$([ -n "$(cat "$tmpf" 2>/dev/null)" ] && [ ! -e "$(cat "$tmpf")" ]; echo $?)"
    assert_true "pre-RUN $sig: stderr says interrupted before start" "$(printf '%s' "$D_ERR" | grep -qF 'interrupted before start'; echo $?)"
  done
}

# emit_run itself ends the pre-RUN state (no gap between RUN and the EXIT gate).
test_emit_run_clears_pre_run() {
  local r
  r=$(mk_loop_repo)
  drive "$r" 'RUN_ID=abc; REPORT_PATH=/r/report.md; SDD_LOOP_PRE_RUN=1; emit_run; echo "pre=[$SDD_LOOP_PRE_RUN]"'
  assert_eq "SDD-LOOP-RUN: abc /r/report.md
pre=[]" "$D_OUT" "emit_run: clears SDD_LOOP_PRE_RUN after the RUN line"
}

# A signal in run_child's start window (child forked, CHILD_PID / CHILD_WATCHER_PID
# not yet known to the caller) must still cancel both. The window has no hook
# point, so the cancel path is driven with the exact states it can see: the new
# child only in $! (CHILD_STARTING set), and the watcher only in $!.
test_cancel_child_start_window() {
  local r cpid wpid
  r=$(mk_loop_repo)
  # child forked, CHILD_PID not yet assigned
  drive "$r" 'sleep 0.1 & wait $!; CHILD_BANG_BEFORE=$!; CHILD_PID=""; CHILD_WATCHER_PID=""
    CHILD_STARTING=1; set -m; sleep 30 & set +m; echo "$!"; SDD_LOOP_KILL_GRACE=1 _vrl_cancel_child
    kill -0 "$!" 2>/dev/null && echo alive || echo gone'
  cpid=$(printf '%s\n' "$D_OUT" | sed -n 1p)
  assert_eq gone "$(printf '%s\n' "$D_OUT" | sed -n 2p)" "cancel: child known only through \$! is cancelled"
  [ -z "$cpid" ] || kill -KILL "$cpid" 2>/dev/null
  # no child started in this call ($! is the previous call's): nothing is killed
  drive "$r" 'sleep 30 & old=$!; CHILD_BANG_BEFORE=$old; CHILD_PID=""; CHILD_STARTING=1
    SDD_LOOP_KILL_GRACE=1 _vrl_cancel_child; kill -0 "$old" 2>/dev/null && echo alive; kill -KILL "$old"'
  assert_eq alive "$D_OUT" "cancel: stale \$! is never signalled"
  # child known, watcher forked, CHILD_WATCHER_PID not yet assigned
  drive "$r" 'CHILD_STARTING=1; set -m; sleep 30 & CHILD_PID=$!; sleep 30 & set +m; w=$!
    echo "$CHILD_PID $w"; SDD_LOOP_KILL_GRACE=1 _vrl_cancel_child
    kill -0 "$CHILD_PID" 2>/dev/null; a=$?; kill -0 "$w" 2>/dev/null; b=$?; echo "$a $b"'
  cpid=$(printf '%s\n' "$D_OUT" | sed -n 1p | cut -d' ' -f1)
  wpid=$(printf '%s\n' "$D_OUT" | sed -n 1p | cut -d' ' -f2)
  assert_eq "1 1" "$(printf '%s\n' "$D_OUT" | sed -n 2p)" "cancel: child and watcher known only through \$! both gone"
  kill -KILL "$cpid" "$wpid" 2>/dev/null
  # run_child publishes CHILD_PID before forking the watcher (source order).
  assert_true "run_child: CHILD_PID set right after the child fork" \
    "$(awk '/^run_child\(\)/{f=1} f&&/pid=\$!/{getline; print; exit}' "$SCRIPT" | grep -q 'CHILD_PID=\$pid'; echo $?)"
  assert_true "run_child: CHILD_WATCHER_PID set right after the watcher fork" \
    "$(awk '/^run_child\(\)/{f=1} f&&/wpid=\$!/{getline; print; exit}' "$SCRIPT" | grep -q 'CHILD_WATCHER_PID=\$wpid'; echo $?)"
}

test_e2e_term_during_verify
test_e2e_int_foreground
test_e2e_term_during_runner
test_e2e_term_during_revise
test_e2e_crash_leftover_lock
test_signal_before_run_line
test_emit_run_clears_pre_run
test_cancel_child_start_window

# Cleanup removes only resources this run allocated: ISSUE_LOG_TMP / TMP_DIR
# inherited from the caller's environment must survive.
test_cleanup_ignores_inherited_env() {
  local keep_f keep_d
  keep_f="$TEST_ROOT/inherited-issue-log"; keep_d="$TEST_ROOT/inherited-tmpdir"
  mkdir -p "$keep_d"; : > "$keep_d/precious"; printf 'x\n' > "$keep_f"
  export ISSUE_LOG_TMP="$keep_f" TMP_DIR="$keep_d"
  # (a) normal run
  e2e_setup
  fake_out 1 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "inherited env, normal run: exit 0"
  assert_true "inherited env, normal run: ISSUE_LOG_TMP file survives" "$([ -f "$keep_f" ]; echo $?)"
  assert_true "inherited env, normal run: TMP_DIR contents survive" "$([ -f "$keep_d/precious" ]; echo $?)"
  # (b) early abort after traps are installed: setup_tmp fails (bad TMPDIR) -> cleanup_resources
  e2e_setup
  fake_out 1 "$(v_pass)"
  E_OUT=$(cd "$E_REPO" && PATH="$E_BIN:$PATH" SDD_LOOP_FAKE_DIR="$E_FAKE" CLAUDECODE=1 \
    TMPDIR="$TEST_ROOT/no-such-dir" bash "$SCRIPT" "$E_PLAN" 2>/dev/null)
  E_RC=$?
  assert_eq 2 "$E_RC" "inherited env, early abort: exit 2"
  assert_true "inherited env, early abort: ISSUE_LOG_TMP file survives" "$([ -f "$keep_f" ]; echo $?)"
  assert_true "inherited env, early abort: TMP_DIR contents survive" "$([ -f "$keep_d/precious" ]; echo $?)"
  unset ISSUE_LOG_TMP TMP_DIR
}
test_cleanup_ignores_inherited_env

# ---- Unverified changed paths are refreshed at stop time ---------------------------

# e2e_has_path <label> <path>: stop record lists the path as changed.
e2e_has_path() { assert_true "$1" "$(printf '%s\n' "$E_REPORT" | grep -F 'Paths changed since' -A20 | grep -qF -- "$2"; echo $?)"; }

test_unverified_paths_post_revise_tests() {
  # (a) the revise changes one file; the post-revise tests change a second one and fail.
  e2e_setup '`echo t > two.txt; false`'
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_hook 2 'echo r > one.txt'
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  e2e_run
  assert_true "unverified refresh a: nonzero exit" "$([ "$E_RC" != 0 ]; echo $?)"
  e2e_has_path "unverified refresh a: revise path listed" "one.txt"
  e2e_has_path "unverified refresh a: post-revise tests path listed" "two.txt"
}

test_unverified_paths_next_verify() {
  # (b) the revise changes one file (tests pass); the next verify changes another and
  # violates its postconditions.
  e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_hook 2 'echo r > one.txt'
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_hook 3 'echo v > three.txt'
  fake_out 3 "$(v_pass)"
  e2e_run
  assert_eq 2 "$E_RC" "unverified refresh b: exit 2"
  e2e_has_path "unverified refresh b: revise path listed" "one.txt"
  e2e_has_path "unverified refresh b: verify path listed" "three.txt"
}

test_unverified_paths_fallback() {
  # (c) fingerprinting fails at stop time: keep the earlier list.
  local r
  r=$(mk_loop_repo)
  printf 'one.txt\n' > "$TEST_ROOT/fb.old"
  : > "$TEST_ROOT/fb.pre"
  R_OUT=$(cd "$r" && TMP_DIR="$TEST_ROOT" UNVERIFIED_REVISE_K=1 UNVERIFIED_CHANGED_FILE="$TEST_ROOT/fb.old" \
    REVISE_PRE_MANIFEST="$TEST_ROOT/fb.pre" bash -c '
      . "$1"
      write_manifest() { return 1; }
      _vrl_refresh_changed
      printf "%s" "$UNVERIFIED_CHANGED_FILE"' _ "$SCRIPT" 2>&1)
  assert_eq "$TEST_ROOT/fb.old" "$R_OUT" "unverified refresh c: earlier list kept when fingerprinting fails"
}

test_unverified_paths_post_revise_tests
test_unverified_paths_next_verify
test_unverified_paths_fallback

test_unverified_note_kept_on_contradictory_verify() {
  local shape
  for shape in pass_blocking revise_no_issue; do
    e2e_setup
    fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
    fake_hook 2 'echo r > one.txt'
    fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
    if [ "$shape" = pass_blocking ]; then
      fake_out 3 "$(printf 'review text\nSDD-LOOP-BASE: %s\nSDD-LOOP-ISSUE: 1 P1 src/a.sh a bug\nSDD-LOOP-VERDICT: PASS\n' "$E_BASE")"
    else
      fake_out 3 "$(v_revise '')"
    fi
    e2e_run
    assert_eq 2 "$E_RC" "contradictory verify $shape: exit 2"
    e2e_has "contradictory verify $shape: unverified note" "changes since revise 1 started are unverified"
    e2e_has_path "contradictory verify $shape: revise path listed" "one.txt"
  done
}
test_unverified_note_kept_on_contradictory_verify

test_changed_path_with_newline_one_entry() {
  # A changed file whose name contains a newline (and a backslash) must render as ONE
  # escaped entry (\n, \\) in the iteration report and the unverified-changes report.
  local nl
  e2e_setup
  fake_out 1 "$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')"
  fake_hook 2 'echo r > "$(printf "a\nb.txt")"; echo r > "$(printf "c\\\\d.txt")"'
  fake_out 2 'SDD-LOOP-DISPOSITION: 1 FIXED done\nSDD-LOOP-REVISED: 1 0 1\n'
  fake_out 3 "$(v_revise '')"
  e2e_run
  nl=$(printf '%s\n' "$E_REPORT" | grep -cF -- 'a\nb.txt')
  assert_true "newline path: escaped as one entry in the report" "$([ "$nl" -ge 1 ]; echo $?)"
  assert_true "newline path: no split fragment line 'b.txt'" "$(printf '%s\n' "$E_REPORT" | grep -qE '^(  - |- Unverified changed path: )`?b\.txt`?$'; [ $? -ne 0 ]; echo $?)"
  assert_true "newline path: backslash escaped" "$(printf '%s\n' "$E_REPORT" | grep -qF -- 'c\\d.txt'; echo $?)"
  assert_true "newline path: unverified list shows one entry" "$(printf '%s\n' "$E_REPORT" | grep -F 'Paths changed since' -A20 | grep -qF -- 'a\nb.txt'; echo $?)"
}
test_changed_path_with_newline_one_entry

# Reference (old per-path) encoding of the tracked-index records, for golden comparison.
ref_index_records() {
  local rec meta path hp mode blob stage
  while IFS= read -r -d '' rec; do
    meta=${rec%%$'\t'*}
    path=${rec#*$'\t'}
    set -- $meta
    mode="$1" blob="${2:-}" stage="${3:-}"
    hp=$(printf '%s' "$path" | od -An -v -tx1 | tr -d ' \n')
    printf 'I %s %s %s %s\n' "$mode" "$blob" "$stage" "$hp"
  done < <(git ls-files -s -z)
}

# mk_awkward_repo <n>: awkward names, many identical-content files, <n> extra files.
mk_awkward_repo() {
  local d i
  d=$(mk_repo)
  (
    cd "$d" || exit 1
    git config user.email t@example.com
    git config user.name t
    printf 'same\n' > "sp ace.txt"
    printf 'same\n' > "$(printf 'tab\there.txt')"
    printf 'same\n' > "$(printf 'new\nline.txt')"
    printf 'same\n' > "$(printf 'trail \n.txt')"
    printf 'same\n' > "uni-é-ü.txt"
    printf '0123456789abcdef0123456789abcdef0123456789abcdef\n' > "blk.txt"
    mkdir -p "d d"
    printf 'same\n' > "d d/x y.txt"
    i=0
    while [ "$i" -lt "${1:-0}" ]; do printf 'same\n' > "f$i.txt"; i=$((i + 1)); done
    git add -A
    git commit -q -m init
  ) >/dev/null 2>&1
  printf '%s\n' "$d"
}

test_manifest_batched_hex() {
  local d bin n_small n_big
  d=$(mk_awkward_repo 5)
  ( cd "$d" && LC_ALL=C ref_index_records | LC_ALL=C sort > "$TEST_ROOT/ref.I" )
  mf "$d" "$TEST_ROOT/bh.m"
  grep '^I ' "$TEST_ROOT/bh.m" > "$TEST_ROOT/bh.I"
  assert_true "batched hex: index records byte-identical to per-path reference" "$(cmp -s "$TEST_ROOT/ref.I" "$TEST_ROOT/bh.I"; echo $?)"
  assert_true "batched hex: reference is non-empty" "$([ -s "$TEST_ROOT/ref.I" ]; echo $?)"

  bin="$TEST_ROOT/odbin"
  mkdir -p "$bin"
  printf '#!/bin/sh\necho x >> "$OD_COUNT_FILE"\nexec "%s" "$@"\n' "$(command -v od)" > "$bin/od"
  chmod +x "$bin/od"
  : > "$TEST_ROOT/od.small"
  ( cd "$d" && PATH="$bin:$PATH" OD_COUNT_FILE="$TEST_ROOT/od.small" write_manifest "$TEST_ROOT/bh.s" )
  n_small=$(wc -l < "$TEST_ROOT/od.small" | tr -d ' ')
  d=$(mk_awkward_repo 300)
  : > "$TEST_ROOT/od.big"
  ( cd "$d" && PATH="$bin:$PATH" OD_COUNT_FILE="$TEST_ROOT/od.big" write_manifest "$TEST_ROOT/bh.b" )
  n_big=$(wc -l < "$TEST_ROOT/od.big" | tr -d ' ')
  assert_eq "$n_small" "$n_big" "batched hex: od launches do not grow with tracked files ($n_small vs $n_big)"
  ( cd "$d" && LC_ALL=C ref_index_records | LC_ALL=C sort > "$TEST_ROOT/ref2.I" )
  grep '^I ' "$TEST_ROOT/bh.b" > "$TEST_ROOT/bh2.I"
  assert_true "batched hex: 300-file manifest byte-identical to reference" "$(cmp -s "$TEST_ROOT/ref2.I" "$TEST_ROOT/bh2.I"; echo $?)"
}
test_manifest_batched_hex

# R40: manifest temp paths containing backslashes must reach awk verbatim (no
# `awk -v` escape processing: "\t" / "\n" in the directory name).
test_manifest_tmpdir_with_backslash() {
  local d plain bs rc
  d=$(mk_awkward_repo 3)
  plain="$TEST_ROOT/bsplain"
  mkdir -p "$plain"
  mf "$d" "$plain/m"; assert_eq 0 "$?" "backslash tmpdir: plain write_manifest succeeds"
  for bs in 'bs\tdir' 'bs\ndir'; do
    mkdir -p "$TEST_ROOT/$bs"
    mf "$d" "$TEST_ROOT/$bs/m"; rc=$?
    assert_eq 0 "$rc" "backslash tmpdir '$bs': write_manifest succeeds"
    assert_true "backslash tmpdir '$bs': manifest equals the plain-TMPDIR manifest" "$(cmp -s "$plain/m" "$TEST_ROOT/$bs/m"; echo $?)"
    assert_eq "" "$(ls "$TEST_ROOT/$bs" | grep -v '^m$')" "backslash tmpdir '$bs': no stray temp files"
  done
}
test_manifest_tmpdir_with_backslash

# R27: a failing `od` must not yield a manifest with an empty index section.
test_manifest_od_failure_fails_closed() {
  local d bin rc
  d=$(mk_awkward_repo 2)
  bin="$TEST_ROOT/odfailbin"
  mkdir -p "$bin"
  printf '#!/bin/sh\nexit 1\n' > "$bin/od"
  chmod +x "$bin/od"
  rc=0
  ( cd "$d" && PATH="$bin:$PATH" write_manifest "$TEST_ROOT/odf.m" ) 2> "$TEST_ROOT/odf.err" || rc=$?
  assert_eq 2 "$rc" "od failure: write_manifest returns 2"
  assert_true "od failure: names the encoding failure" "$(grep -q 'cannot encode the index' "$TEST_ROOT/odf.err"; echo $?)"
}
test_manifest_od_failure_fails_closed

# R37: the intent-to-add transition check runs a bounded number of grep/awk
# processes however many new files are registered (no per-path passes).
tr_count_case() {
  local n="$1" d i bin before after rc oldpath
  d=$(mk_mrepo)
  i=0
  while [ "$i" -lt "$n" ]; do echo "n$i" > "$d/new$i.txt"; i=$((i + 1)); done
  mf "$d" "$TEST_ROOT/trc.m1"
  ( cd "$d" && git add -N . ) >/dev/null 2>&1
  [ -z "${TR_TAMPER:-}" ] || echo more >> "$d/new$((n - 1)).txt"
  mf "$d" "$TEST_ROOT/trc.m2"
  bin="$TEST_ROOT/trcbin"
  rm -rf "$bin"; mkdir -p "$bin"
  for before in grep awk; do
    printf '#!/bin/sh\necho x >> "$TRC_COUNT_FILE"\nexec "%s" "$@"\n' "$(command -v "$before")" > "$bin/$before"
    chmod +x "$bin/$before"
  done
  : > "$TEST_ROOT/trc.count"
  oldpath="$PATH"
  PATH="$bin:$PATH"
  TRC_COUNT_FILE="$TEST_ROOT/trc.count" manifest_verify_transition "$TEST_ROOT/trc.m1" "$TEST_ROOT/trc.m2"
  rc=$?
  PATH="$oldpath"
  TR_RC=$rc
  TR_COUNT=$(wc -l < "$TEST_ROOT/trc.count" | tr -d ' ')
}
test_manifest_transition_bounded_processes() {
  local c_small c_big
  tr_count_case 5
  assert_eq 0 "$TR_RC" "bounded transition: 5 new files registered with -N accepted"
  c_small=$TR_COUNT
  tr_count_case 60
  assert_eq 0 "$TR_RC" "bounded transition: 60 new files registered with -N accepted"
  c_big=$TR_COUNT
  assert_eq "$c_small" "$c_big" "bounded transition: grep/awk launches independent of file count ($c_small vs $c_big)"
  [ "$c_big" -le 6 ]
  assert_eq 0 "$?" "bounded transition: at most 6 grep/awk launches ($c_big)"
  TR_TAMPER=1 tr_count_case 60
  assert_eq 1 "$TR_RC" "bounded transition: one edited file among 60 -N files rejected"
}
test_manifest_transition_bounded_processes

test_setup_tmp_rejects_unignored_tmpdir_in_repo() {
  local r out outside
  r=$(mk_loop_repo)
  mkdir -p "$r/tmpx" "$r/ign"
  printf 'ign/\n' >> "$r/.git/info/exclude"
  # not ignored, inside the repo -> rejected
  drive "$r" 'REPO_ROOT="'"$r"'"; TMPDIR="'"$r"'/tmpx" setup_tmp; rc=$?; echo "rc=$rc"; echo "T=[$TMP_DIR]"'
  assert_eq "rc=2" "$(printf '%s\n' "$D_OUT" | sed -n 1p)" "tmpdir in repo: unignored rejected (rc 2)"
  assert_eq "T=[]" "$(printf '%s\n' "$D_OUT" | sed -n 2p)" "tmpdir in repo: TMP_DIR left empty"
  assert_true "tmpdir in repo: stderr explains" "$([ -n "$D_ERR" ]; echo $?)"
  assert_true "tmpdir in repo: no leftover sdd-loop dir" "$([ -z "$(ls "$r/tmpx")" ]; echo $?)"
  # through a symlink into the repo -> still rejected
  outside="$TEST_ROOT/linkdir.$$"; mkdir -p "$outside"
  ln -s "$r/tmpx" "$outside/lnk"
  drive "$r" 'REPO_ROOT="'"$r"'"; TMPDIR="'"$outside"'/lnk" setup_tmp; echo "rc=$?"'
  assert_eq "rc=2" "$(printf '%s\n' "$D_OUT" | sed -n 1p)" "tmpdir in repo: symlinked path rejected"
  assert_true "tmpdir in repo: symlink case leaves no dir" "$([ -z "$(ls "$r/tmpx")" ]; echo $?)"
  # in repo but git-ignored -> accepted
  drive "$r" 'REPO_ROOT="'"$r"'"; TMPDIR="'"$r"'/ign" setup_tmp; echo "rc=$?"; echo "$TMP_DIR"'
  assert_eq "rc=0" "$(printf '%s\n' "$D_OUT" | sed -n 1p)" "tmpdir in repo: ignored accepted"
  rm -rf "$(printf '%s\n' "$D_OUT" | sed -n 2p)"
  # outside the repo -> accepted
  drive "$r" 'REPO_ROOT="'"$r"'"; TMPDIR="'"$outside"'" setup_tmp; echo "rc=$?"; echo "$TMP_DIR"'
  assert_eq "rc=0" "$(printf '%s\n' "$D_OUT" | sed -n 1p)" "tmpdir outside repo: accepted"
  rm -rf "$(printf '%s\n' "$D_OUT" | sed -n 2p)" "$outside"
}
test_setup_tmp_rejects_unignored_tmpdir_in_repo

test_cdpath_ignored() {
  local r out
  r=$(mk_loop_repo)
  # An exported CDPATH makes bash `cd` print the directory; captures must stay single-line.
  # (a) relative plan path resolves to one correct absolute path
  D_OUT=$(cd "$r" && CDPATH=. bash -c ". \"$SCRIPT\"; cp docs/plan.md docs/01-x-1-PLAN.md; validate_plan_path docs/01-x-1-PLAN.md; echo \"rc=\$?\"; echo \"ABS=[\$PLAN_ABS]\"" 2>"$TEST_ROOT/drive.err")
  assert_eq "rc=0" "$(printf '%s\n' "$D_OUT" | sed -n 1p)" "cdpath: validate_plan_path succeeds"
  assert_eq "ABS=[$(cd "$r" && pwd -P)/docs/01-x-1-PLAN.md]" "$(printf '%s\n' "$D_OUT" | sed -n 2p)" "cdpath: plan resolved to one absolute path"
  # (b) script dir is a single line, even when sourced via a CDPATH-relative path
  D_OUT=$(cd "$TESTS_DIR/../.." && CDPATH=. bash -c 'BASH_SOURCE_DIR=1; . "'"$SCRIPT"'"; printf "%s\n" "$SDD_LOOP_SCRIPT_DIR"' 2>/dev/null)
  assert_eq 1 "$(printf '%s\n' "$D_OUT" | wc -l | tr -d ' ')" "cdpath: script dir is one line"
  assert_eq "$(cd "$TESTS_DIR/.." && pwd -P)" "$D_OUT" "cdpath: script dir correct"
  # (b2) invoked through a relative path that CDPATH could match
  D_OUT=$(cd "$TESTS_DIR/../.." && CDPATH=. bash -c 'cd scripts >/dev/null 2>&1; . "'"$SCRIPT"'"; printf "%s\n" "$SDD_LOOP_SCRIPT_DIR"' 2>/dev/null)
  assert_eq 1 "$(printf '%s\n' "$D_OUT" | wc -l | tr -d ' ')" "cdpath: script dir one line after relative cd"
}
test_cdpath_ignored

test_blocking_persist_write_failure() {
  local r label tgt resp
  # Function level: each persisting write failing returns 2 with a reason on stderr.
  r=$(mk_loop_repo)
  printf 'SDD-LOOP-BASE: main abc\nSDD-LOOP-ISSUE: 1 P1 k t\nSDD-LOOP-VERDICT: REVISE x\n' > "$TEST_ROOT/bp.out"
  drive "$r" 'BASE_NAME=main; BASE_COMMIT=abc; validate_verify_response "'"$TEST_ROOT"'/bp.out" /dev/full; echo "rc=$?"'
  assert_eq "rc=2" "$(printf '%s\n' "$D_OUT" | sed -n 1p)" "persist: failed issue append returns 2"
  assert_true "persist: failed issue append explains" "$([ -n "$D_ERR" ]; echo $?)"
  printf '1 P1 k t\n' > "$TEST_ROOT/bp.issues"
  rm -f "$TEST_ROOT/bp.issues.blocking"; ln -s /dev/full "$TEST_ROOT/bp.issues.blocking"
  drive "$r" 'V_VERDICT=REVISE; decide_blocking "'"$TEST_ROOT"'/bp.issues"; echo "rc=$?"'
  assert_eq "rc=2" "$(printf '%s\n' "$D_OUT" | sed -n 1p)" "persist: failed blocking append returns 2"
  assert_true "persist: failed blocking append explains" "$([ -n "$D_ERR" ]; echo $?)"
  printf '1 P1 k t\n2 P3 k2 t2\n' > "$TEST_ROOT/bp.split"
  drive "$r" '_vrl_split_issues "'"$TEST_ROOT"'/bp.split" /dev/full "'"$TEST_ROOT"'/bp.p3"; echo "rc=$?"'
  assert_eq "rc=2" "$(printf '%s\n' "$D_OUT" | sed -n 1p)" "persist: failed IT_BLK append returns 2"
  assert_true "persist: failed IT_BLK append explains" "$([ -n "$D_ERR" ]; echo $?)"
  drive "$r" '_vrl_split_issues "'"$TEST_ROOT"'/bp.split" "'"$TEST_ROOT"'/bp.blk" /dev/full; echo "rc=$?"'
  assert_eq "rc=2" "$(printf '%s\n' "$D_OUT" | sed -n 1p)" "persist: failed IT_P3 append returns 2"
  assert_true "persist: failed IT_P3 append explains" "$([ -n "$D_ERR" ]; echo $?)"
  # End to end: the iteration must stop (exit 2), never reach the final test gate.
  for label in issues issues.blocking blocking.tsv p3.tsv; do
    case "$label" in
      issues) tgt='verify.1.issues'; resp="$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')" ;;
      issues.blocking) tgt='verify.1.issues.blocking'; resp="$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')" ;;
      blocking.tsv) tgt='iter.1.blocking.tsv'; resp="$(v_revise 'SDD-LOOP-ISSUE: 1 P1 src/a.sh a bug')" ;;
      p3.tsv) tgt='iter.1.p3.tsv'; resp="$(v_revise 'SDD-LOOP-ISSUE: 1 P3 src/a.sh a nit')" ;;
    esac
    e2e_setup
    fake_out 1 "$resp"
    fake_hook 1 'for d in "$TMPDIR"/sdd-loop*; do ln -sf /dev/full "$d/'"$tgt"'"; done'
    E_TMPDIR=$(mktemp -d "$TEST_ROOT/tmpdir.XXXXXX")
    E_OUT=$(cd "$E_REPO" && PATH="$E_BIN:$PATH" SDD_LOOP_FAKE_DIR="$E_FAKE" \
      SDD_LOOP_FAKE_LOG="$E_FAKE/argv.log" SDD_LOOP_KILL_GRACE=1 TMPDIR="$E_TMPDIR" CLAUDECODE=1 \
      bash "$SCRIPT" "$E_PLAN" 2>"$E_FAKE/stderr")
    E_RC=$?
    E_ERR=$(cat "$E_FAKE/stderr")
    E_REPORT=$(cat "$E_REPORT_FILE" 2>/dev/null)
    assert_eq 2 "$E_RC" "persist e2e ($label): exit 2"
    assert_eq 0 "$(printf '%s\n' "$E_REPORT" | grep -c 'final test gate')" "persist e2e ($label): final gate not reached"
    printf '%s\n' "$E_ERR" > "$TEST_ROOT/bp.$label.err"
    assert_true "persist e2e ($label): stderr reason" "$([ -n "$E_ERR" ]; echo $?)"
    assert_true "persist e2e ($label): stop record" "$(printf '%s\n' "$E_REPORT" | grep -qF '### Stop:'; echo $?)"
  done
}
test_blocking_persist_write_failure

# R25: a relative TMPDIR is resolved to an absolute path before any mktemp or cd.
test_relative_tmpdir() {
  local out err rc td leftovers
  e2e_setup
  fake_out 1 "$(v_pass)"
  mkdir -p "$E_REPO/sub/tmpx"
  printf 'sub/tmpx/\n' >> "$E_REPO/.git/info/exclude"
  out=$(cd "$E_REPO/sub" && PATH="$E_BIN:$PATH" SDD_LOOP_FAKE_DIR="$E_FAKE" \
    SDD_LOOP_FAKE_LOG="$E_FAKE/argv.log" SDD_LOOP_KILL_GRACE=1 CLAUDECODE=1 TMPDIR=tmpx \
    bash "$SCRIPT" "$E_REPO/$E_PLAN" 2>"$E_FAKE/stderr")
  rc=$?
  err=$(cat "$E_FAKE/stderr")
  assert_eq 0 "$rc" "relative TMPDIR: run from a subdirectory succeeds"
  assert_eq 0 "$(printf '%s\n' "$err" | grep -c 'cannot set up the private temp dir')" "relative TMPDIR: no temp-dir setup failure"
  assert_eq 2 "$(printf '%s\n' "$out" | grep -c .)" "relative TMPDIR: stdout has RUN and EXIT"
  leftovers=$(find "$E_REPO" -name 'sdd-loop-dirty.*' 2>/dev/null | wc -l | tr -d ' ')
  assert_eq 0 "$leftovers" "relative TMPDIR: no sdd-loop-dirty file left behind"
  leftovers=$(find "$E_REPO" -name 'sdd-loop*' 2>/dev/null | wc -l | tr -d ' ')
  assert_eq 0 "$leftovers" "relative TMPDIR: no sdd-loop temp left behind"
  # An unresolvable relative TMPDIR fails closed: status 2, reason, empty stdout.
  e2e_setup
  out=$(cd "$E_REPO" && PATH="$E_BIN:$PATH" SDD_LOOP_FAKE_DIR="$E_FAKE" CLAUDECODE=1 \
    TMPDIR=no-such-dir bash "$SCRIPT" "$E_PLAN" 2>"$E_FAKE/stderr")
  rc=$?
  assert_eq 2 "$rc" "unresolvable relative TMPDIR: exit 2"
  assert_eq "" "$out" "unresolvable relative TMPDIR: nothing on stdout"
  assert_true "unresolvable relative TMPDIR: reason on stderr" "$(grep -qi 'TMPDIR' "$E_FAKE/stderr"; echo $?)"
  assert_eq 0 "$(find "$E_REPO" -name 'sdd-loop*' 2>/dev/null | wc -l | tr -d ' ')" "unresolvable relative TMPDIR: nothing orphaned"
}
test_relative_tmpdir

# The report is a normal file next to the plan: not ignored, no exclude rule, reused by later runs.
test_report_location() {
  local ex name label
  name=docs/01-x-4-PLAN-VERIFY.md
  e2e_setup
  ex="$E_REPO/.git/info/exclude"
  fake_out 1 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "report location: exit 0"
  assert_true "report location: file in docs/, next file-id" "$([ -f "$E_REPO/$name" ]; echo $?)"
  assert_false "report location: not ignored by git" "$(git -C "$E_REPO" check-ignore -q -- "$name"; echo $?)"
  assert_eq 0 "$(grep -cF "VERIFY" "$ex")" "report location: no exclude rule written"
  assert_eq 1 "$(git -C "$E_REPO" status --porcelain | grep -cF "$name")" "report location: shows up in git status"
  # a second run on the same plan appends to the same report
  fake_out 2 "$(v_pass)"
  e2e_run
  assert_eq 2 "$(grep -c '^## Run ' "$E_REPO/$name")" "report location: second run appended to the same report"
  assert_eq 1 "$(ls "$E_REPO"/docs/01-x-*-PLAN-VERIFY.md | wc -l | tr -d ' ')" "report location: still one report file"
  # tracked report: appended too
  e2e_setup
  printf '# old\n\n## Run old\n\n- Plan: `docs/01-x-3-PLAN.md`\n' > "$E_REPO/$name"
  ( cd "$E_REPO" && git add "$name" && git commit -q -m tracked ) >/dev/null 2>&1
  fake_out 1 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "report location (tracked): exit 0"
  assert_eq 2 "$(grep -c '^## Run ' "$E_REPO/$name")" "report location (tracked): appended"
  # a symlink or directory at the chosen name is never written through: the name is skipped
  for label in dir symlink; do
    e2e_setup
    case "$label" in
      dir) mkdir "$E_REPO/$name" ;;
      symlink) ln -s ../README "$E_REPO/$name" ;;
    esac
    fake_out 1 "$(v_pass)"
    e2e_run
    assert_eq 0 "$E_RC" "report location ($label in the way): exit 0"
    assert_true "report location ($label in the way): next id used" "$([ -f "$E_REPO/docs/01-x-5-PLAN-VERIFY.md" ]; echo $?)"
  done
}
test_report_location

# R31: after each child call the plan must still resolve canonically to the path accepted
# at preflight (no symlink swap, no parent-directory symlink that moves it).
test_plan_canonical_postcondition() {
  local label outside all
  for label in symlink dirlink; do
    e2e_setup
    outside="$TEST_ROOT/outside-01-x-3-PLAN.md"
    cp "$E_REPO/$E_PLAN" "$outside"
    case "$label" in
      symlink) fake_hook 1 "rm -f $E_PLAN; ln -s '$outside' $E_PLAN" ;;
      dirlink) fake_hook 1 "mv docs docs.real; ln -s docs.real docs" ;;
    esac
    fake_out 1 "$(v_pass)"
    e2e_run
    all="$E_ERR
$E_REPORT"
    assert_eq 2 "$E_RC" "plan canonical ($label): exit 2"
    assert_true "plan canonical ($label): reason names the plan" "$(printf '%s\n' "$all" | grep -q 'no longer resolves to the accepted path'; echo $?)"
  done
  # A regular file replacing the plan at the same canonical path still passes.
  e2e_setup
  fake_hook 1 "cp $E_PLAN docs/tmp.copy; rm -f $E_PLAN; mv docs/tmp.copy $E_PLAN"
  fake_out 1 "$(v_pass)"
  e2e_run
  assert_eq 0 "$E_RC" "plan canonical (regular replacement): still passes"
}
test_plan_canonical_postcondition

test_summary
