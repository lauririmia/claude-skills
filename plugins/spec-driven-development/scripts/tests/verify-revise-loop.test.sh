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

test_plan_path_refused() {
  local r outside
  r=$(mk_loop_repo)
  cp "$r/docs/plan.md" "$r/docs/01-a-3-PLAN.md"
  cp "$r/docs/plan.md" "$r/docs/a b-1-PLAN.md"
  cp "$r/docs/plan.md" "$r/docs/é-1-PLAN.md"
  cp "$r/docs/plan.md" "$r/docs"'/a$b-1-PLAN.md'
  cp "$r/docs/plan.md" "$r/docs/a;b-1-PLAN.md"
  cp "$r/docs/plan.md" "$r/docs/x-PLAN.txt"
  cp "$r/docs/plan.md" "$r/docs/plain.md"
  mkdir "$r/docs/02-d-1-PLAN.md"
  outside="$TEST_ROOT/outside-1-PLAN.md"
  cp "$r/docs/plan.md" "$outside"
  mkdir -p "$TEST_ROOT/o"; cp "$r/docs/plan.md" "$TEST_ROOT/o/03-e-1-PLAN.md"
  ln -s "$TEST_ROOT/o/03-e-1-PLAN.md" "$r/docs/03-e-1-PLAN.md"
  ln -s "$TEST_ROOT/o" "$r/docs/odir"
  local label arg
  while IFS='|' read -r label arg; do
    run_fn "$r" show_plan "$arg"
    assert_refused "plan refused [$label]"
  done <<'CASES'
whitespace|docs/a b-1-PLAN.md
unicode|docs/é-1-PLAN.md
dollar|docs/a$b-1-PLAN.md
semicolon|docs/a;b-1-PLAN.md
wrong extension|docs/x-PLAN.txt
wrong name|docs/plain.md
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
test_resolve_review_base
test_check_repo_state_ok
test_check_repo_state_refused
test_submodules
test_check_tools

test_summary
