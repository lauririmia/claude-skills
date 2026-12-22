#!/usr/bin/env bash
# Shared helpers for plugins/spec-driven-development shell tests.
# Sourced by run-tests.test.sh. Bash 3.2-compatible.

TESTS_PASSED=0
TESTS_FAILED=0

assert_eq() {
  local expected="$1" actual="$2" msg="${3:-assert_eq}"
  if [ "$expected" = "$actual" ]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
  else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    echo "FAIL: $msg — expected [$expected], got [$actual]" >&2
  fi
}

assert_true() {
  local cond_desc="$1" result="$2"
  if [ "$result" -eq 0 ]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
  else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    echo "FAIL: $cond_desc — expected success, got exit code $result" >&2
  fi
}

assert_false() {
  local cond_desc="$1" result="$2"
  if [ "$result" -ne 0 ]; then
    TESTS_PASSED=$((TESTS_PASSED + 1))
  else
    TESTS_FAILED=$((TESTS_FAILED + 1))
    echo "FAIL: $cond_desc — expected failure, got success" >&2
  fi
}

# Root of every temp dir the tests create; removed by cleanup_test_root.
TEST_ROOT=$(mktemp -d)

cleanup_test_root() {
  # Restore permissions so read-only fixtures can be removed.
  chmod -R u+rwx "$TEST_ROOT" 2>/dev/null
  rm -rf "$TEST_ROOT"
}

# Echoes the path of a fresh temp dir with `git init -q` done.
mk_repo() {
  local d
  d=$(mktemp -d "$TEST_ROOT/repo.XXXXXX")
  git -C "$d" init -q
  printf '%s\n' "$d"
}

# Runs `bash "$RUNNER" "$cmdfile"` from <dir> with a per-test TMPDIR.
# The TMPDIR is a fresh dir unless RUN_TMPDIR is set by the caller.
# Sets globals R_OUT (stdout) and R_RC (exit code).
run_runner() {
  local dir="$1" cmdfile="$2" tmp
  if [ -n "${RUN_TMPDIR+x}" ]; then
    tmp="$RUN_TMPDIR"
  else
    tmp=$(mktemp -d "$TEST_ROOT/tmp.XXXXXX")
  fi
  R_OUT=$(cd "$dir" && TMPDIR="$tmp" bash "$RUNNER" "$cmdfile")
  R_RC=$?
}

test_summary() {
  echo ""
  echo "Passed: $TESTS_PASSED, Failed: $TESTS_FAILED"
  [ "$TESTS_FAILED" -eq 0 ]
}
