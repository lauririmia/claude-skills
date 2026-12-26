#!/usr/bin/env bash
# Tests for check-test-commands.sh: the plan check that sdd:plan, sdd:implement
# and sdd:revise run, with the same rules as the verify-revise loop.

set -u
TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
CHECK="$TESTS_DIR/../check-test-commands.sh"
. "$TESTS_DIR/test_helpers.sh"

trap cleanup_test_root EXIT
mkdir -p "$TEST_ROOT/tmp"

# run <feature line> <full line>: writes a plan and checks it. Sets RC, OUT, ERR.
run() {
  printf '# Plan\n\n## Test Commands\n\n- **Feature tests:** %s\n- **Full suite:** %s\n' "$1" "$2" > "$TEST_ROOT/plan.md"
  OUT=$(TMPDIR="$TEST_ROOT/tmp" bash "$CHECK" "$TEST_ROOT/plan.md" 2>"$TEST_ROOT/err")
  RC=$?
  ERR=$(cat "$TEST_ROOT/err")
}

run '`true`, `false`' '`true`'
assert_eq 0 "$RC" "valid plan: exit 0"
assert_eq "" "$ERR" "valid plan: no error"
assert_eq "" "$(ls -A "$TEST_ROOT/tmp")" "valid plan: no temp file left"

run '`true` and `false`' '`true`'
assert_eq 2 "$RC" "word between commands: exit 2"
assert_true "word between commands: reason" \
  "$(printf '%s' "$ERR" | grep -qF 'text between commands'; echo $?)"

run '`true`' 'TO CONFIRM'
assert_eq 2 "$RC" "full suite without a command: exit 2"

OUT=$(bash "$CHECK" 2>"$TEST_ROOT/err"); RC=$?
assert_eq 2 "$RC" "no argument: exit 2"
OUT=$(bash "$CHECK" "$TEST_ROOT/none.md" 2>"$TEST_ROOT/err"); RC=$?
assert_eq 2 "$RC" "missing plan: exit 2"

test_summary
