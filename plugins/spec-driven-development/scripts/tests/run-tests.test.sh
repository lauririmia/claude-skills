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
  assert_eq 0 "$R_RC" "$label: exit code"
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
  assert_eq 0 "$R_RC" "relative commands-file path from a nested dir: exit code"
}

# --- Execution ---------------------------------------------------------------

# Writes $1 (exact content) as the commands file of a fresh repo and runs the
# runner from the repo root. Sets REPO, R_OUT, R_RC and R_DIR (the RUN: dir).
# Also checks that stdout has exactly one VERDICT: line.
run_body() {
  REPO=$(mk_repo)
  printf '%s' "$1" > "$REPO/cmds"
  run_runner "$REPO" "$REPO/cmds"
  collect_errors
  R_DIR=$(printf '%s\n' "$R_OUT" | sed -n '1s/^RUN: //p')
  assert_eq 1 "$(printf '%s\n' "$R_OUT" | grep -c '^VERDICT: ')" "exactly one VERDICT: line"
}

# Succeeds when stdout has the exact line $1.
has_line() { printf '%s\n' "$R_OUT" | grep -qxF -- "$1"; }

test_a_and_b_pass() {
  run_body 'feature: true
extra: :
full: true
'
  assert_eq 0 "$R_RC" "A and B pass: exit code"
  has_line "PHASE A: PASS (2/2 commands passed)"
  assert_true "A and B pass: PHASE A line" $?
  has_line "PHASE B: PASS (exit 0)"
  assert_true "A and B pass: PHASE B line" $?
  has_line "VERDICT: PASS"
  assert_true "A and B pass: VERDICT line" $?
}

test_one_a_fails() {
  run_body 'feature: touch m1
feature: touch m2 && false
feature: touch m3
full: touch mb
'
  assert_eq 1 "$R_RC" "one A fails: exit code"
  [ -e "$REPO/m1" ] && [ -e "$REPO/m2" ] && [ -e "$REPO/m3" ]
  assert_true "one A fails: every A command ran" $?
  [ ! -e "$REPO/mb" ]
  assert_true "one A fails: B did not run" $?
  has_line "PHASE A: FAIL (2/3 commands passed)"
  assert_true "one A fails: PHASE A line" $?
  has_line "PHASE B: SKIPPED"
  assert_true "one A fails: PHASE B SKIPPED" $?
  has_line "VERDICT: FAIL"
  assert_true "one A fails: VERDICT line" $?
}

test_several_a_failures() {
  run_body 'feature: exit 1
feature: true
feature: exit 5
full: true
'
  assert_eq 1 "$R_RC" "several A failures: exit code"
  assert_eq "A1 1 exit 1
A2 0 true
A3 5 exit 5" "$(cat "$R_DIR/results")" "several A failures: results file"
  has_line "FAILED: 2 (ids in $R_DIR/results)"
  assert_true "several A failures: FAILED line" $?
}

test_b_fails() {
  run_body 'feature: true
full: false
'
  assert_eq 1 "$R_RC" "B fails: exit code"
  has_line "PHASE B: FAIL (exit 1)"
  assert_true "B fails: PHASE B line" $?
  has_line "FAILED: 1 (ids in $R_DIR/results)"
  assert_true "B fails: FAILED line" $?
}

test_phase_a_order_and_dedup() {
  run_body 'feature: echo f >> log
extra: echo e >> log
feature: echo g >> log
full: true
'
  assert_eq "f e g " "$(tr '\n' ' ' < "$REPO/log")" "extras run in file order"
  run_body 'feature: echo x >> log
extra: echo x >> log
full: true
'
  assert_eq "x" "$(cat "$REPO/log")" "exact duplicate in A runs once"
  run_body 'feature: echo y >> log
full: echo y >> log
'
  assert_eq "y y " "$(tr '\n' ' ' < "$REPO/log")" "A line identical to full: still runs in B"
  has_line "PHASE B: PASS (exit 0)"
  assert_true "A line identical to full: PHASE B ran" $?
}

test_phase_a_counts() {
  run_body 'full: true
'
  has_line "PHASE A: PASS (0/0 commands passed)"
  assert_true "zero Phase A commands: PHASE A line" $?
  assert_eq 0 "$R_RC" "zero Phase A commands: exit code"
  run_body 'extra: true
extra: :
full: true
'
  has_line "PHASE A: PASS (2/2 commands passed)"
  assert_true "extras only: PHASE A line" $?
}

test_failure_classification() {
  run_body 'feature: false | cat
full: true
'
  assert_eq 1 "$R_RC" "pipefail: false | cat is FAIL"
  run_body 'feature: exit 2
full: true
'
  assert_eq 1 "$R_RC" "child exit 2 is FAIL"
  has_line "VERDICT: FAIL"
  assert_true "child exit 2: VERDICT FAIL" $?
}

# $1 = label, $2 = commands file; the file's later commands create ./later.
check_env_error() {
  local label="$1"
  run_body "$2"
  assert_eq 3 "$R_RC" "$label: exit code"
  has_line "VERDICT: ERROR"
  assert_true "$label: VERDICT ERROR" $?
  [ ! -e "$REPO/later" ]
  assert_true "$label: later commands not run" $?
}

test_env_errors() {
  check_env_error "exit 127" 'feature: sdd-no-such-command-xyz
feature: touch later
full: touch later
'
  run_body 'feature: true
full: sdd-no-such-command-xyz
'
  assert_eq 3 "$R_RC" "exit 127 in Phase B: exit code"
  check_env_error "exit 126" 'feature: printf "#!/bin/sh\n" > noexec; chmod 644 noexec; ./noexec
feature: touch later
full: touch later
'
  check_env_error "A1 fails then A2 exits 127" 'feature: false
feature: exit 127
feature: touch later
full: touch later
'
  assert_eq "A1 1 false
A2 127 exit 127" "$(cat "$R_DIR/results")" "A1 fails then A2 exits 127: results file"
  # Runtime ERROR stdout: only RUN:, ERROR: and VERDICT: ERROR.
  assert_eq 3 "$(line_count "$R_OUT")" "runtime ERROR: three stdout lines"
  case "$(printf '%s\n' "$R_OUT" | sed -n 1p)" in
    "RUN: "*) assert_true "runtime ERROR: line 1 is RUN:" 0 ;;
    *) assert_true "runtime ERROR: line 1 is RUN:" 1 ;;
  esac
  case "$(printf '%s\n' "$R_OUT" | sed -n 2p)" in
    "ERROR: "*) assert_true "runtime ERROR: line 2 is ERROR:" 0 ;;
    *) assert_true "runtime ERROR: line 2 is ERROR:" 1 ;;
  esac
  assert_eq "VERDICT: ERROR" "$(printf '%s\n' "$R_OUT" | sed -n 3p)" "runtime ERROR: line 3"
}

test_argument_preservation() {
  run_body 'feature: test "$(printf '"'"'%s'"'"' "a b")" = '"'"'a b'"'"' && [ "$HOME" != '"'"''"'"' ] | cat
full: true
'
  assert_eq 0 "$R_RC" "argument preservation: exit code"
}

test_command_output_stays_private() {
  run_body 'feature: echo SDD-SECRET-OUT; echo SDD-SECRET-ERR >&2
full: echo SDD-SECRET-B
'
  assert_eq 0 "$R_RC" "command output: exit code"
  printf '%s\n' "$R_OUT" | grep -q 'SDD-SECRET'
  assert_false "command output never on stdout" $?
  grep -q 'SDD-SECRET-OUT' "$R_DIR/A1.out" && grep -q 'SDD-SECRET-ERR' "$R_DIR/A1.out"
  assert_true "A1.out has stdout and stderr" $?
  grep -q 'SDD-SECRET-B' "$R_DIR/B1.out"
  assert_true "B1.out has the full: output" $?
}

test_run_directory() {
  run_body 'feature: true
full: true
'
  case "$(printf '%s\n' "$R_OUT" | sed -n 1p)" in
    "RUN: /"*) assert_true "RUN: is the first stdout line (absolute)" 0 ;;
    *) assert_true "RUN: is the first stdout line (absolute)" 1 ;;
  esac
  [ -d "$R_DIR" ]
  assert_true "run dir exists" $?
  assert_eq "drwx------" "$(ls -ld "$R_DIR" | cut -c1-10)" "run dir mode 700"
  cmp -s "$REPO/cmds" "$R_DIR/commands"
  assert_true "run dir has a copy of the commands file" $?
  [ -f "$R_DIR/results" ] && [ -f "$R_DIR/runner.err" ]
  assert_true "run dir has results and runner.err" $?
  case "$(cat "$R_DIR/pid")" in
    ''|*[!0-9]*) assert_true "pid file holds a pid" 1 ;;
    *) assert_true "pid file holds a pid" 0 ;;
  esac
}

test_run_line_before_first_command() {
  local repo out
  repo=$(mk_repo)
  out="$TEST_ROOT/early.out"
  printf "feature: grep -q '^RUN: /' '%s'\nfull: true\n" "$out" > "$repo/cmds"
  (cd "$repo" && TMPDIR="$(mktemp -d "$TEST_ROOT/tmp.XXXXXX")" bash "$RUNNER" "$repo/cmds" > "$out")
  assert_eq 0 "$?" "RUN: printed before the first command finishes: exit code"
  assert_eq "VERDICT: PASS" "$(tail -n 1 "$out")" "RUN: printed before the first command finishes: verdict"
}

test_concurrent_runs() {
  local repo t o1 o2 d1 d2
  repo=$(mk_repo)
  t=$(mktemp -d "$TEST_ROOT/tmp.XXXXXX")
  o1="$TEST_ROOT/conc1.out"
  o2="$TEST_ROOT/conc2.out"
  printf 'full: sleep 1\n' > "$repo/cmds"
  (cd "$repo" && TMPDIR="$t" bash "$RUNNER" "$repo/cmds" > "$o1") &
  (cd "$repo" && TMPDIR="$t" bash "$RUNNER" "$repo/cmds" > "$o2") &
  wait
  d1=$(sed -n '1s/^RUN: //p' "$o1")
  d2=$(sed -n '1s/^RUN: //p' "$o2")
  [ -n "$d1" ] && [ -n "$d2" ] && [ "$d1" != "$d2" ]
  assert_true "concurrent runs: distinct RUN: dirs" $?
  assert_eq "drwx------" "$(ls -ld "$d1" | cut -c1-10)" "concurrent runs: dir 1 mode 700"
  assert_eq "drwx------" "$(ls -ld "$d2" | cut -c1-10)" "concurrent runs: dir 2 mode 700"
}

test_results_replaced_by_directory() {
  run_body 'feature: d=$(ls -d "$TMPDIR"/sdd-tests.*); rm -f "$d/results"; mkdir "$d/results"
feature: true
full: true
'
  assert_eq 3 "$R_RC" "results replaced by a directory: exit code"
  has_line "VERDICT: PASS"
  assert_false "results replaced by a directory: never VERDICT: PASS" $?
}

test_background_process_does_not_block() {
  local start elapsed
  start=$(date +%s)
  run_body 'feature: sleep 30 & echo $! > bg.pid; echo started
full: true
'
  elapsed=$(( $(date +%s) - start ))
  kill "$(cat "$REPO/bg.pid")" 2>/dev/null
  assert_eq 0 "$R_RC" "background process: exit code"
  [ "$elapsed" -lt 5 ]
  assert_true "background process: runner finished in under 5 s (took ${elapsed}s)" $?
}

test_command_reading_stdin() {
  local repo start elapsed
  repo=$(mk_repo)
  printf 'feature: cat\nfull: true\n' > "$repo/cmds"
  start=$(date +%s)
  # The runner's own stdin stays open for 10 s; the command must not read it.
  run_runner "$repo" "$repo/cmds" < <(sleep 10 2>/dev/null)
  elapsed=$(( $(date +%s) - start ))
  assert_eq 0 "$R_RC" "command reading stdin: exit code"
  [ "$elapsed" -lt 5 ]
  assert_true "command reading stdin: finished in under 5 s (took ${elapsed}s)" $?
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
test_a_and_b_pass
test_one_a_fails
test_several_a_failures
test_b_fails
test_phase_a_order_and_dedup
test_phase_a_counts
test_failure_classification
test_env_errors
test_argument_preservation
test_command_output_stays_private
test_run_directory
test_run_line_before_first_command
test_concurrent_runs
test_results_replaced_by_directory
test_background_process_does_not_block
test_command_reading_stdin
test_error_lines_bounded

test_summary
