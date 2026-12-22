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
  rrun "$r" 'set_report_path /a/b/02-foo-4-PLAN.md; echo "$REPORT_NAME|$REPORT_PATH"'
  assert_eq "02-foo-4-PLAN-VERIFY.md|$rp/02-foo-4-PLAN-VERIFY.md" "$R2_OUT" "report path: name without .md + -VERIFY.md at repo root"
}
test_ensure_report_ignored() {
  local r ex wt n name
  r=$(mk_loop_repo); ex="$r/.git/info/exclude"
  rrun "$r" 'ensure_report_ignored'
  assert_eq 0 "$R2_RC" "ignore: ok"
  assert_true "ignore: rule written" "$(grep -qxF "/$RNAME" "$ex"; echo $?)"
  assert_true "ignore: check-ignore agrees" "$(git -C "$r" check-ignore -q -- "$RNAME"; echo $?)"
  rrun "$r" 'ensure_report_ignored'
  assert_eq 1 "$(grep -cxF "/$RNAME" "$ex")" "ignore: idempotent, rule present once"
  rm -f "$ex"
  rrun "$r" 'ensure_report_ignored'
  assert_eq 0 "$R2_RC" "ignore: missing exclude file created"
  assert_true "ignore: rule in recreated file" "$(grep -qxF "/$RNAME" "$ex"; echo $?)"
  printf 'keepme' > "$ex"
  rrun "$r" 'ensure_report_ignored'
  assert_eq 0 "$R2_RC" "ignore: exclude without trailing newline ok"
  assert_true "ignore: old last line kept intact" "$(grep -qxF keepme "$ex"; echo $?)"
  assert_true "ignore: rule on its own line" "$(grep -qxF "/$RNAME" "$ex"; echo $?)"
  # linked worktree: git's own info/exclude for that worktree
  wt="$TEST_ROOT/wt-ign.$$"
  git -C "$r" worktree add -q -b feature/z "$wt" main >/dev/null 2>&1
  rrun "$wt" 'ensure_report_ignored; git rev-parse --git-path info/exclude'
  assert_eq 0 "$R2_RC" "ignore: linked worktree ok"
  case "$R2_OUT" in /*) ex="$R2_OUT" ;; *) ex="$wt/$R2_OUT" ;; esac
  assert_true "ignore: linked worktree rule in its exclude file" "$(grep -qxF "/$RNAME" "$ex"; echo $?)"
  assert_true "ignore: linked worktree check-ignore" "$(git -C "$wt" check-ignore -q -- "$RNAME"; echo $?)"
  # a negation in .gitignore overrides info/exclude -> refused
  r=$(mk_loop_repo)
  printf '!/%s\n' "$RNAME" >> "$r/.gitignore"
  rrun "$r" 'ensure_report_ignored'
  assert_eq 2 "$R2_RC" "ignore: negation rule refused"
  assert_true "ignore: negation reason" "$(printf '%s' "$R2_ERR" | grep -q 'not ignored'; echo $?)"
  assert_eq "" "$R2_OUT" "ignore: nothing on stdout"
  # metacharacters are escaped, not interpreted
  r=$(mk_loop_repo)
  for name in 'a\b' 'a*b' 'a?b' 'a[b' 'a!b' 'a#b' ' lead' 'trail '; do
    RNAME="$name"
    rrun "$r" 'ensure_report_ignored'
    assert_eq 0 "$R2_RC" "escape: [$name] accepted"
    assert_true "escape: [$name] ignored" "$(git -C "$r" check-ignore -q -- "$name"; echo $?)"
  done
  RNAME='x-1-PLAN-VERIFY.md'
  assert_false "escape: * is literal" "$(git -C "$r" check-ignore -q -- aXb; echo $?)"
  assert_false "escape: ? is literal" "$(git -C "$r" check-ignore -q -- aZb; echo $?)"
  n=$(git -C "$r" check-ignore -q -- other.md; echo $?)
  assert_eq 1 "$n" "escape: unrelated file not ignored"
}
test_report_path_check() {
  local r
  r=$(mk_loop_repo)
  rrun "$r" 'report_path_check'
  assert_eq 2 "$R2_RC" "path check: not ignored refused"
  assert_true "path check: not-ignored reason" "$(printf '%s' "$R2_ERR" | grep -q 'not ignored'; echo $?)"
  rrun "$r" 'ensure_report_ignored; report_path_check'
  assert_eq 0 "$R2_RC" "path check: missing but ignored ok"
  rrun "$r" 'ensure_report_ignored; echo a > "$REPORT_PATH"; report_path_check'
  assert_eq 0 "$R2_RC" "path check: regular ignored file ok"
  # tracked
  r=$(mk_loop_repo)
  rrun "$r" 'ensure_report_ignored; echo a > "$REPORT_NAME"; git add -f "$REPORT_NAME"; git commit -q -m t; report_path_check'
  assert_eq 2 "$R2_RC" "path check: tracked refused"
  assert_true "path check: tracked reason" "$(printf '%s' "$R2_ERR" | grep -q 'tracked'; echo $?)"
  # symlink
  r=$(mk_loop_repo)
  rrun "$r" 'ensure_report_ignored; echo a > t.txt; ln -s t.txt "$REPORT_NAME"; report_path_check'
  assert_eq 2 "$R2_RC" "path check: symlink refused"
  assert_true "path check: symlink reason" "$(printf '%s' "$R2_ERR" | grep -q 'symlink'; echo $?)"
  # directory
  r=$(mk_loop_repo)
  rrun "$r" 'ensure_report_ignored; mkdir "$REPORT_NAME"; report_path_check'
  assert_eq 2 "$R2_RC" "path check: directory refused"
  assert_true "path check: directory reason" "$(printf '%s' "$R2_ERR" | grep -q 'regular file'; echo $?)"
  # hardlink
  r=$(mk_loop_repo)
  rrun "$r" 'ensure_report_ignored; echo a > "$REPORT_NAME"; ln "$REPORT_NAME" other.lnk; report_path_check'
  assert_eq 2 "$R2_RC" "path check: hard link refused"
  assert_true "path check: hard link reason" "$(printf '%s' "$R2_ERR" | grep -q 'link count'; echo $?)"
  # negation after the exclude rule was written
  r=$(mk_loop_repo)
  rrun "$r" 'ensure_report_ignored; printf "!/%s\n" "$REPORT_NAME" >> .gitignore; report_path_check'
  assert_eq 2 "$R2_RC" "path check: negation refused"
}
test_report_write() {
  local r before
  r=$(mk_loop_repo)
  # inode swap between two writes
  rrun "$r" 'RUN_ID=r; ensure_report_ignored; report_write one; echo z > n.tmp; mv n.tmp "$REPORT_NAME"; report_write two; echo notreached'
  assert_eq 2 "$R2_RC" "write: inode swap exits 2"
  assert_eq "SDD-LOOP-EXIT: r 2" "$R2_OUT" "write: inode swap, only EXIT line"
  assert_true "write: inode swap reason" "$(printf '%s' "$R2_ERR" | grep -q 'changed'; echo $?)"
  assert_eq "z" "$(cat "$r/$RNAME")" "write: swapped file untouched"
  # plain appends keep order, text taken verbatim
  r=$(mk_loop_repo)
  rrun "$r" 'ensure_report_ignored; report_write "first line"; report_write "second line"; cat "$REPORT_PATH"'
  assert_eq "first line
second line" "$R2_OUT" "write: appends in order"
  # unwritable report -> status 2 and a reason on stderr
  if [ "$(id -u)" != 0 ]; then
    r=$(mk_loop_repo)
    : > "$r/$RNAME"; chmod 444 "$r/$RNAME"
    rrun "$r" 'RUN_ID=r; ensure_report_ignored; report_write hi; echo notreached'
    assert_eq 2 "$R2_RC" "write: unwritable report exits 2"
    assert_eq "SDD-LOOP-EXIT: r 2" "$R2_OUT" "write: unwritable, only EXIT line"
    assert_true "write: unwritable reason on stderr" "$(printf '%s' "$R2_ERR" | grep -qi 'report'; echo $?)"
    chmod 644 "$r/$RNAME"
  fi
  # append-only across runs
  r=$(mk_loop_repo)
  printf 'a.txt\n' > "$r/dirty.lst"
  rrun "$r" "$HDR"' ensure_report_ignored; report_run_header; cp "$REPORT_PATH" first.copy'
  before=$(wc -c < "$r/first.copy" | tr -d ' ')
  rrun "$r" "$HDR"' RUN_ID=r2; ensure_report_ignored; report_run_header'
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
  rrun "$r" "$HDR"' ensure_report_ignored; report_run_header'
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
  rrun "$r" "$HDR"' ensure_report_ignored; report_run_header'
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
  rrun "$r" "$HDR"' ensure_report_ignored; MANUAL_CHECKS_FILE="'"$r"'/manual.lst"; report_stop "clean verify" verify 0'
  assert_true "stop success: manual checks" "$(grep -qF 'check the UI' "$rep"; echo $?)"
  assert_false "stop success: no unverified note" "$(grep -qF 'are unverified' "$rep"; echo $?)"
}
test_record_stop_via_finalize() {
  local r rep
  r=$(mk_loop_repo); rep="$r/$RNAME"; : > "$r/dirty.lst"
  rrun "$r" 'RUN_ID=r9; ensure_report_ignored; finalize 2 "early stop" preflight'
  assert_eq "SDD-LOOP-EXIT: r9 2" "$R2_OUT" "record_stop: finalize before header, one EXIT line"
  assert_true "record_stop: nothing written before the run header" "$([ ! -e "$rep" ]; echo $?)"
  rrun "$r" "$HDR"' ensure_report_ignored; report_run_header; finalize 1 "max iterations reached" verify 3'
  assert_eq 1 "$R2_RC" "record_stop: exit code kept"
  assert_true "record_stop: stop section written" "$(grep -q '^### Stop: ' "$rep"; echo $?)"
  assert_true "record_stop: reason in report" "$(grep -qF 'max iterations reached' "$rep"; echo $?)"
}
test_install_traps_no_hup() {
  assert_false "install_traps: no HUP trap" "$(declare -f install_traps | grep -q 'HUP'; echo $?)"
  assert_false "no LOCK_PID variable" "$(grep -q 'LOCK_PID' "$SCRIPT"; echo $?)"
}
test_report_set_path
test_ensure_report_ignored
test_report_path_check
test_report_write
test_md_inline
test_diag_excerpt
test_report_header_iteration_stop
test_record_stop_via_finalize
test_install_traps_no_hup

test_summary
