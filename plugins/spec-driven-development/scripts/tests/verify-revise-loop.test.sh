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

test_args_defaults
test_args_all_flags
test_args_normalizes_leading_zeros
test_args_rejects
test_help_states_bypass_permissions
test_sourcing_runs_nothing

test_summary
