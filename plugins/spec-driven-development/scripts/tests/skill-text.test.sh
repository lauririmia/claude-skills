#!/usr/bin/env bash
# Text checks for the skills that drive run-tests.sh (implement, revise, plan).
# Run from the repo root: bash plugins/spec-driven-development/scripts/tests/skill-text.test.sh

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SKILLS_DIR="$TESTS_DIR/../../skills"
# shellcheck source=test_helpers.sh
. "$TESTS_DIR/test_helpers.sh"
trap cleanup_test_root EXIT

IMPLEMENT="$SKILLS_DIR/implement/SKILL.md"
REVISE="$SKILLS_DIR/revise/SKILL.md"
PLAN="$SKILLS_DIR/plan/SKILL.md"
VERIFY="$SKILLS_DIR/verify/SKILL.md"

# Strings both test-loop skills must contain (fixed-string match).
REQUIRED_STRINGS=(
  "run-tests.sh"
  "run_in_background"
  "Monitor"
  "STALL"
  "LONG"
  "RERUN:"
  "0/PASS"
  "1/FAIL"
  "3/ERROR"
  "3 consecutive"
  "commands passed"
  "SDD_CMDS_EOF"
  "untrusted"
  # Monitor expires after timeout_ms (default 5 min, cap 30 min): the watcher
  # must ask for the cap and survive expiry re-arms without losing its state.
  "timeout_ms: 1800000"
  "FRESH=0"
  "FRESH=1"
  "watcher.state"
)

test_loop_skill() {
  local file="$1" name="$2" s
  [ -f "$file" ]
  assert_true "$name exists" $?

  # Bracketed space so this file itself stays clear of the plain phrase
  # (the plan checks the whole plugin with a recursive grep).
  grep -qi "testing[ ]subagent" "$file"
  assert_false "$name has no testing-subagent mention" $?

  for s in "${REQUIRED_STRINGS[@]}"; do
    grep -qF -- "$s" "$file"
    assert_true "$name contains '$s'" $?
  done
}

test_revise_rereads_test_commands() {
  grep -n "re-read.*Test Commands" "$REVISE" > /dev/null
  assert_true "revise re-reads ## Test Commands before Step 3" $?
}

test_revise_legacy_plan_gets_test_commands() {
  grep -in "create the .## Test Commands. section" "$REVISE" > /dev/null
  assert_true "revise creates ## Test Commands for legacy plans in Step 2c.1" $?
  grep -n "regression command" "$REVISE" > /dev/null
  assert_true "revise fix subagent reports its regression command" $?
}

test_revise_feature_segment_contract() {
  grep -n "new backtick segment" "$REVISE" > /dev/null
  assert_true "revise adds a regression command as a new backtick segment" $?
  grep -n "Never edit, extend or reorder an existing segment" "$REVISE" > /dev/null
  assert_true "revise never edits or extends an existing Feature segment" $?
  grep -n 'glue the new command onto it with `&&`' "$REVISE" > /dev/null
  assert_true "revise forbids gluing a command onto a segment with &&" $?
}

test_revise_persists_resolved_test_commands() {
  grep -n "TO CONFIRM.*resolved in Step 1" "$REVISE" > /dev/null
  assert_true "revise writes Step 1's resolved value over a TO CONFIRM entry in Step 2c.1" $?
}

test_verification_nonzero_success_not_copied() {
  grep -qF "non-zero exit" "$IMPLEMENT"
  assert_true "implement: a verification command succeeding on non-zero exit is not copied as-is" $?
  grep -qF "non-zero exit" "$REVISE"
  assert_true "revise: a verification command succeeding on non-zero exit is not copied as-is" $?
}

test_implement_fix_stall_asks_user() {
  grep -n "fix subagent.*never taken over inline" "$IMPLEMENT" > /dev/null
  assert_true "implement: second-stalled fix subagent is never taken over inline" $?
}

test_implement_spec_protected() {
  grep -qF -- "new fact" "$IMPLEMENT"
  assert_true "implement: spec change requires naming the new fact" $?
  grep -qF -- "What we gain" "$IMPLEMENT" && grep -qF -- "What we lose" "$IMPLEMENT"
  assert_true "implement: spec-change approval lists gain and loss" $?
  grep -qF -- "Never edit the feature's \`SPEC.md\`" "$IMPLEMENT"
  assert_true "implement: subagent is forbidden from editing the spec" $?
}

test_plan_override_9() {
  local block
  # OVERRIDE 9 runs from its heading line up to the "Follow every other"
  # line that closes the overrides.
  block=$(awk '/OVERRIDE 9/ {on=1} on && /^Follow every other/ {exit} on {print}' "$PLAN")
  [ -n "$block" ]
  assert_true "plan has an OVERRIDE 9 block" $?

  local s
  for s in "single-line" "non-interactive" "manual checks" "exit 0" "! grep" \
           "exactly one" "single line" "backtick-delimited" "continuation" "## Manual verification" "exactly one command"; do
    printf '%s\n' "$block" | grep -qF -- "$s"
    assert_true "plan OVERRIDE 9 contains '$s'" $?
  done
}

test_verify_loop_mode() {
  local s
  for s in "<plan-path> --loop" "SDD-LOOP-BASE:" "SDD-LOOP-ISSUE:" "SDD-LOOP-VERDICT:" \
           "ERROR" "PLAN" "DOD" "P0" "P1" "P2" "P3" "percent-encoded" \
           "skipped" "must not modify"; do
    grep -qF -- "$s" "$VERIFY"
    assert_true "verify/SKILL.md contains '$s'" $?
  done
  grep -qF -- "Loop mode" "$VERIFY"
  assert_true "verify/SKILL.md has a Loop mode section" $?
  # Manual-mode Step 7 wording must stay unchanged.
  grep -qF -- 'The implementation is validated. Would you like `sdd:finalize` to merge and clean up?' "$VERIFY"
  assert_true "verify/SKILL.md keeps the manual finalize-offer sentence" $?
  for s in "regardless of verdict" "PASS may carry only P3" "other line in the final message may start with" \
           "single line in English" "UPPERCASE hex"; do
    grep -qF -- "$s" "$VERIFY"
    assert_true "verify/SKILL.md loop mode contains '$s'" $?
  done
  for s in "review.diff" "has no shell" "run_in_background: false" "ScheduleWakeup"; do
    grep -qF -- "$s" "$VERIFY"
    assert_true "verify/SKILL.md contains '$s'" $?
  done
  grep -qF -- 'Review the output of `git diff' "$VERIFY"
  assert_false "verify/SKILL.md no longer asks the reviewer to run git diff" $?
  grep -qF -- "A PASS has no issue lines" "$VERIFY"
  assert_false "verify/SKILL.md no longer says a PASS has no issue lines" $?
}

test_revise_loop_mode() {
  local s
  for s in "--loop" "SDD-LOOP-DISPOSITION:" "SDD-LOOP-REVISED:" "FIXED|NOT_REAL" \
           "P3" "does not touch" "## Verification" "## What was built" \
           "Steps 3 and 4 are replaced" "SDD-LOOP-REVISED: ERROR" "--tests <n>" "Test failure issue" \
           "Never weaken a test" "never run in the loop" "run_in_background: false" "ScheduleWakeup"; do
    grep -qF -- "$s" "$REVISE"
    assert_true "revise/SKILL.md contains '$s'" $?
  done
  grep -qF -- "Loop mode" "$REVISE"
  assert_true "revise/SKILL.md has a Loop mode section" $?
  for s in "other line in the final message may start with" "Step 3's test runner"; do
    grep -qF -- "$s" "$REVISE"
    assert_true "revise/SKILL.md loop mode contains '$s'" $?
  done
  grep -qF -- "Do not run any tests" "$REVISE"
  assert_false "revise/SKILL.md loop mode no longer forbids all tests" $?
}

test_refine_skill() {
  local f="$SKILLS_DIR/refine/SKILL.md" s
  [ -f "$f" ]
  assert_true "refine/SKILL.md exists" $?
  grep -qx -- "name: refine" "$f"
  assert_true "refine/SKILL.md has frontmatter name: refine" $?
  for s in "--max" "[A-Za-z0-9._/-]+" "bypassPermissions" "trusted" "run_in_background" "120" \
           "SDD-LOOP-RUN:" "SDD-LOOP-EXIT:" "## Run" "SIGKILL" "lock" "Romanian"; do
    grep -qF -- "$s" "$f"
    assert_true "refine/SKILL.md contains '$s'" $?
  done
  grep -qiF -- "does not finalize, merge or push" "$f"
  assert_true "refine/SKILL.md states no finalize/merge/push" $?
}

test_loop_skill "$IMPLEMENT" "implement/SKILL.md"
test_loop_skill "$REVISE" "revise/SKILL.md"
test_revise_rereads_test_commands
test_revise_legacy_plan_gets_test_commands
test_revise_persists_resolved_test_commands
test_revise_feature_segment_contract
test_plan_override_9
test_implement_fix_stall_asks_user
test_implement_spec_protected
test_verification_nonzero_success_not_copied
test_verify_loop_mode
test_revise_loop_mode
test_refine_skill

# sdd:refine rejects words between the Feature tests segments, so plan must say how
# to separate them; verify must accept the loop's second-opinion argument.
assert_true "plan: Feature tests separator" \
  "$(grep -qF 'Separate the Feature tests segments with `, ` only' "$TESTS_DIR/../../skills/plan/SKILL.md"; echo $?)"
assert_true "verify: second-opinion argument" \
  "$(grep -qF -- '<plan-path> --loop --dismissed' "$TESTS_DIR/../../skills/verify/SKILL.md"; echo $?)"

# The same check as the loop's runs when a plan is written and before it is used.
for f in plan implement revise; do
  assert_true "$f: runs check-test-commands.sh" \
    "$(grep -qF 'scripts/check-test-commands.sh' "$TESTS_DIR/../../skills/$f/SKILL.md"; echo $?)"
done

test_summary
