#!/usr/bin/env bash
# Tests for plugins/spec-driven-development/scripts/run-tests.sh.
# Run from the repo root: bash plugins/spec-driven-development/scripts/tests/run-tests.test.sh

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
RUNNER="$TESTS_DIR/../run-tests.sh"
# shellcheck source=test_helpers.sh
. "$TESTS_DIR/test_helpers.sh"
trap cleanup_test_root EXIT

# Every ERROR: line seen on stdout, checked for the 200-byte limit at the end.
ALL_ERR_LINES=""
collect_errors() {
  local l
  l=$(printf '%s\n' "$R_OUT" | grep '^ERROR: ')
  [ -n "$l" ] && ALL_ERR_LINES="$ALL_ERR_LINES$l
"
}

line_count() { printf '%s\n' "$1" | wc -l | tr -d ' '; }

# --- Pre-execution errors ---------------------------------------------------

test_missing_commands_file() {
  local repo
  repo=$(mk_repo)
  run_runner "$repo" "$repo/does-not-exist"
  collect_errors
  assert_eq 3 "$R_RC" "missing commands file: exit code"
  assert_eq 2 "$(line_count "$R_OUT")" "missing commands file: two stdout lines"
  assert_eq "VERDICT: ERROR" "$(printf '%s\n' "$R_OUT" | sed -n 2p)" "missing commands file: second line"
  case "$(printf '%s\n' "$R_OUT" | sed -n 1p)" in
    "ERROR: "*) assert_true "missing commands file: first line is ERROR:" 0 ;;
    *) assert_true "missing commands file: first line is ERROR:" 1 ;;
  esac
}

test_no_argument() {
  local repo
  repo=$(mk_repo)
  R_OUT=$(cd "$repo" && bash "$RUNNER")
  R_RC=$?
  collect_errors
  assert_eq 3 "$R_RC" "no argument: exit code"
  assert_eq "VERDICT: ERROR" "$(printf '%s\n' "$R_OUT" | tail -n 1)" "no argument: verdict"
}

# Runs a malformed commands file whose first line would create $MARK.
# $1 = test label, $2 = the malformed remainder of the file.
check_malformed() {
  local label="$1" body="$2" repo mark
  repo=$(mk_repo)
  mark="$repo/marker"
  printf 'feature: touch "%s"\n%s' "$mark" "$body" > "$repo/cmds"
  run_runner "$repo" "$repo/cmds"
  collect_errors
  assert_eq 3 "$R_RC" "$label: exit code"
  [ ! -e "$mark" ]
  assert_true "$label: nothing executed" $?
  assert_eq "VERDICT: ERROR" "$(printf '%s\n' "$R_OUT" | tail -n 1)" "$label: verdict"
}

test_malformed_files() {
  check_malformed "no full: line" 'extra: true
'
  check_malformed "two full: lines" 'full: true
full: true
'
  check_malformed "unknown prefix" 'setup: x
full: true
'
  check_malformed "empty command" 'feature:
full: true
'
  check_malformed "line without colon" 'just some words
full: true
'
  check_malformed "malformed last line" 'full: true
bogus: x'
}

test_outside_git_repo() {
  local dir
  dir=$(mktemp -d "$TEST_ROOT/norepo.XXXXXX")
  printf 'full: true\n' > "$dir/cmds"
  GIT_CEILING_DIRECTORIES="$TEST_ROOT" run_runner "$dir" "$dir/cmds"
  collect_errors
  assert_eq 3 "$R_RC" "outside a git repo: exit code"
  assert_eq "VERDICT: ERROR" "$(printf '%s\n' "$R_OUT" | tail -n 1)" "outside a git repo: verdict"
}

test_tmpdir_with_newline() {
  local repo t
  repo=$(mk_repo)
  printf 'full: true\n' > "$repo/cmds"
  t="$TEST_ROOT/new
line"
  mkdir -p "$t"
  RUN_TMPDIR="$t" run_runner "$repo" "$repo/cmds"
  collect_errors
  assert_eq 3 "$R_RC" "TMPDIR with a newline: exit code"
  assert_eq 2 "$(line_count "$R_OUT")" "TMPDIR with a newline: two stdout lines"
}

test_tmpdir_too_long() {
  local repo t seg i
  repo=$(mk_repo)
  printf 'full: true\n' > "$repo/cmds"
  seg="dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd"
  t="$TEST_ROOT"
  i=0
  while [ "$i" -lt 6 ]; do t="$t/$seg"; i=$((i + 1)); done
  mkdir -p "$t"
  RUN_TMPDIR="$t" run_runner "$repo" "$repo/cmds"
  collect_errors
  assert_eq 3 "$R_RC" "TMPDIR longer than 512 bytes: exit code"
  assert_eq 2 "$(line_count "$R_OUT")" "TMPDIR longer than 512 bytes: two stdout lines"
}

test_unwritable_tmpdir() {
  local repo t
  repo=$(mk_repo)
  printf 'full: true\n' > "$repo/cmds"
  t=$(mktemp -d "$TEST_ROOT/ro.XXXXXX")
  chmod 500 "$t"
  RUN_TMPDIR="$t" run_runner "$repo" "$repo/cmds"
  collect_errors
  chmod 700 "$t"
  assert_eq 3 "$R_RC" "unwritable TMPDIR: exit code"
  assert_eq "VERDICT: ERROR" "$(printf '%s\n' "$R_OUT" | tail -n 1)" "unwritable TMPDIR: verdict"
}

test_long_path_error_is_bounded() {
  local repo p
  repo=$(mk_repo)
  p="$repo/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb/missing
file"
  run_runner "$repo" "$p"
  collect_errors
  assert_eq 3 "$R_RC" "long missing path: exit code"
  assert_eq 2 "$(line_count "$R_OUT")" "long missing path: two stdout lines"
}

# --- Valid input -------------------------------------------------------------

# $1 = label, $2 = exact commands file content (printf %s, no added newline).
check_valid() {
  local label="$1" body="$2" repo
  repo=$(mk_repo)
  printf '%s' "$body" > "$repo/cmds"
  run_runner "$repo" "$repo/cmds"
  collect_errors
  [ "$R_RC" -ne 3 ]
  assert_true "$label: not ERROR (got exit $R_RC)" $?
}

test_valid_files() {
  check_valid "final full: line without trailing newline" 'feature: true
full: true'
  check_valid "CRLF line endings" "feature: true"$'\r\n'"full: true"$'\r\n'
  check_valid "extra spaces after prefix" 'feature:      true
extra:	  true
full:    true
'
  check_valid "comment and blank lines" '# a comment

feature: true

# another
full: true

'
  check_valid "zero Phase A commands" 'full: true
'
}

test_relative_path_from_nested_dir() {
  local repo
  repo=$(mk_repo)
  mkdir -p "$repo/sub/dir"
  printf 'full: true\n' > "$repo/sub/dir/cmds"
  run_runner "$repo/sub/dir" cmds
  collect_errors
  [ "$R_RC" -ne 3 ]
  assert_true "relative commands-file path from a nested dir: not ERROR (got exit $R_RC)" $?
}

test_error_lines_bounded() {
  local n over
  n=$(printf '%s' "$ALL_ERR_LINES" | grep -c '^ERROR: ')
  [ "$n" -gt 0 ]
  assert_true "ERROR: lines were collected" $?
  over=$(printf '%s' "$ALL_ERR_LINES" | LC_ALL=C awk 'length($0) > 200' | wc -l | tr -d ' ')
  assert_eq 0 "$over" "every ERROR: line is at most 200 bytes"
}

test_missing_commands_file
test_no_argument
test_malformed_files
test_outside_git_repo
test_tmpdir_with_newline
test_tmpdir_too_long
test_unwritable_tmpdir
test_long_path_error_is_bounded
test_valid_files
test_relative_path_from_nested_dir
test_error_lines_bounded

test_summary
