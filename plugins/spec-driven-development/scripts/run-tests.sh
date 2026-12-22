#!/usr/bin/env bash
# Deterministic test runner for sdd skills.
# Usage: bash run-tests.sh <commands-file>
# Commands file: one `feature: <cmd>`, `extra: <cmd>` or `full: <cmd>` per line;
# blank lines and `#` lines are ignored; exactly one `full:` line.
# Exit codes: 0 = PASS, 1 = FAIL, 3 = ERROR.
# Bash 3.2-compatible: no mapfile, no associative arrays, no ${v,,}, no |&.

# The runner's own stderr is discarded until the run directory exists.
exec 2>/dev/null

MAX_ERROR_LINE_BYTES=200
MAX_TMPDIR_BYTES=512

# Prints `ERROR: <reason>` as a single line of at most MAX_ERROR_LINE_BYTES
# bytes.
print_error_line() {
  local reason
  # 7 bytes go to the `ERROR: ` prefix.
  reason=$(printf '%s' "$1" | tr '\n\r' '  ' | LC_ALL=C cut -b "1-$((MAX_ERROR_LINE_BYTES - 7))")
  printf 'ERROR: %s\n' "$reason"
}

# Pre-execution error: prints the ERROR line and `VERDICT: ERROR`, exits 3.
fail_pre() {
  print_error_line "$1"
  printf 'VERDICT: ERROR\n'
  exit 3
}

byte_len() {
  printf '%s' "$1" | LC_ALL=C wc -c | tr -d ' '
}

# Removes leading spaces and tabs.
trim_leading() {
  local s="$1"
  printf '%s' "${s#"${s%%[![:space:]]*}"}"
}

# --- Commands file -----------------------------------------------------------

[ "$#" -eq 1 ] || fail_pre "usage: run-tests.sh <commands-file>"
CMDS_FILE="$1"
case "$CMDS_FILE" in
  /*) ;;
  *) CMDS_FILE="$PWD/$CMDS_FILE" ;;
esac
[ -f "$CMDS_FILE" ] && [ -r "$CMDS_FILE" ] \
  || fail_pre "commands file not found or not readable: $CMDS_FILE"

PH_A_CMDS=()
FULL_CMD=""
full_count=0
lineno=0
while IFS= read -r line || [ -n "$line" ]; do
  lineno=$((lineno + 1))
  line="${line%$'\r'}"
  trimmed=$(trim_leading "$line")
  case "$trimmed" in
    ''|'#'*) continue ;;
  esac
  case "$line" in
    *:*) ;;
    *) fail_pre "commands file line $lineno: missing '<kind>:' prefix" ;;
  esac
  kind="${line%%:*}"
  cmd=$(trim_leading "${line#*:}")
  case "$kind" in
    feature|extra|full) ;;
    *) fail_pre "commands file line $lineno: unknown prefix '$kind' (expected feature, extra or full)" ;;
  esac
  case "$cmd" in
    *[![:space:]]*) ;;
    *) fail_pre "commands file line $lineno: empty command" ;;
  esac
  if [ "$kind" = "full" ]; then
    full_count=$((full_count + 1))
    FULL_CMD="$cmd"
    continue
  fi
  # Phase A: exact duplicates run once, first occurrence kept.
  dup=0
  for c in "${PH_A_CMDS[@]}"; do
    if [ "$c" = "$cmd" ]; then dup=1; break; fi
  done
  [ "$dup" -eq 0 ] && PH_A_CMDS[${#PH_A_CMDS[@]}]="$cmd"
done < "$CMDS_FILE"

[ "$full_count" -eq 1 ] \
  || fail_pre "commands file must contain exactly one 'full:' line (found $full_count)"

# --- TMPDIR ------------------------------------------------------------------

raw_tmp="${TMPDIR:-/tmp}"
case "$raw_tmp" in
  *$'\n'*) fail_pre "TMPDIR contains a newline" ;;
esac
# The trailing marker keeps a resolved path ending in a newline intact.
ABS_TMPDIR=$(CDPATH= cd -- "$raw_tmp" && pwd -P && printf x) \
  || fail_pre "TMPDIR is not an accessible directory"
ABS_TMPDIR="${ABS_TMPDIR%x}"
ABS_TMPDIR="${ABS_TMPDIR%$'\n'}"
case "$ABS_TMPDIR" in
  *$'\n'*) fail_pre "TMPDIR contains a newline" ;;
esac
[ "$(byte_len "$ABS_TMPDIR")" -le "$MAX_TMPDIR_BYTES" ] \
  || fail_pre "TMPDIR is longer than $MAX_TMPDIR_BYTES bytes"

# --- Repository root ---------------------------------------------------------

REPO_ROOT=$(git rev-parse --show-toplevel) && [ -n "$REPO_ROOT" ] \
  || fail_pre "not inside a git repository: $PWD"
CDPATH= cd -- "$REPO_ROOT" || fail_pre "cannot enter repository root: $REPO_ROOT"

# --- Run directory -----------------------------------------------------------

RUN_DIR=$(mktemp -d "$ABS_TMPDIR/sdd-tests.XXXXXX") && [ -n "$RUN_DIR" ] \
  || fail_pre "cannot create run directory in $ABS_TMPDIR"
chmod 700 "$RUN_DIR" || fail_pre "cannot set mode 700 on run directory $RUN_DIR"

# Run state, read by the summary.
A_TOTAL=${#PH_A_CMDS[@]}
A_PASS=0
B_STATUS=SKIPPED
B_EXIT=""
FIRST_FAIL_ID=""
FIRST_FAIL_EXIT=""
FAIL_COUNT=0
OUTCOME=""
ERROR_REASON=""
CUR_PGID=""

# Marks the run as a runtime ERROR; the first reason wins.
set_error() {
  if [ "$OUTCOME" != "ERROR" ]; then
    OUTCOME=ERROR
    ERROR_REASON="$1"
  fi
}

# RUN: comes first, before any command starts.
printf 'RUN: %s\n' "$RUN_DIR"

if ! exec 2>>"$RUN_DIR/runner.err"; then
  set_error "cannot open $RUN_DIR/runner.err"
elif ! cp -- "$CMDS_FILE" "$RUN_DIR/commands"; then
  set_error "cannot copy the commands file into $RUN_DIR"
elif ! printf '%s\n' "$$" > "$RUN_DIR/pid"; then
  set_error "cannot write $RUN_DIR/pid"
elif ! : > "$RUN_DIR/results"; then
  set_error "cannot create $RUN_DIR/results"
fi

# --- Execution ---------------------------------------------------------------

# Each command is a background job in its own process group.
set -m

# run_cmd <id> <cmd>: runs <cmd> from the repo root with stdin /dev/null and
# stdout+stderr in <run dir>/<id>.out, appends `<id> <exit> <cmd>` to
# results, and returns the child's exit code. A failed runner-side write
# (opening the .out file, appending to results) sets OUTCOME=ERROR.
run_cmd() {
  local id="$1" cmd="$2" pid rc
  # The runner opens the .out file itself so that a failure is detected here,
  # not mistaken for the command's own exit code.
  if ! exec 4>"$RUN_DIR/$id.out"; then
    set_error "cannot create $RUN_DIR/$id.out"
    return 1
  fi
  bash -o pipefail -c "$cmd" </dev/null >&4 2>&1 4>&- &
  pid=$!
  exec 4>&-
  CUR_PGID="$pid"
  wait "$pid"
  rc=$?
  CUR_PGID=""
  if ! printf '%s %s %s\n' "$id" "$rc" "$cmd" >> "$RUN_DIR/results"; then
    set_error "cannot append to $RUN_DIR/results"
  fi
  return "$rc"
}

# classify <id> <exit> <cmd>: 0 → pass (returns 0); 126/127 → environment
# ERROR; any other non-zero → test failure (returns 1).
classify() {
  local id="$1" rc="$2" cmd="$3"
  case "$rc" in
    0) return 0 ;;
    126|127)
      set_error "$id exited $rc (command not executable or not found): $cmd"
      return 1
      ;;
  esac
  FAIL_COUNT=$((FAIL_COUNT + 1))
  if [ -z "$FIRST_FAIL_ID" ]; then
    FIRST_FAIL_ID="$id"
    FIRST_FAIL_EXIT="$rc"
  fi
  return 1
}

# Phase A: every command runs even if one fails; an ERROR stops the run.
i=0
while [ -z "$OUTCOME" ] && [ "$i" -lt "$A_TOTAL" ]; do
  id="A$((i + 1))"
  cmd="${PH_A_CMDS[$i]}"
  run_cmd "$id" "$cmd"
  rc=$?
  [ -n "$OUTCOME" ] && break
  classify "$id" "$rc" "$cmd" && A_PASS=$((A_PASS + 1))
  i=$((i + 1))
done

# Phase B: only when every Phase A command passed.
if [ -z "$OUTCOME" ] && [ "$FAIL_COUNT" -eq 0 ]; then
  run_cmd B1 "$FULL_CMD"
  rc=$?
  if [ -z "$OUTCOME" ]; then
    B_EXIT="$rc"
    if classify B1 "$rc" "$FULL_CMD"; then
      B_STATUS=PASS
    elif [ -z "$OUTCOME" ]; then
      B_STATUS=FAIL
    fi
  fi
fi

if [ -z "$OUTCOME" ]; then
  if [ "$FAIL_COUNT" -eq 0 ]; then OUTCOME=PASS; else OUTCOME=FAIL; fi
fi

# --- Summary (temporary; Task 3 replaces it) ---------------------------------

if [ "$OUTCOME" = "ERROR" ]; then
  print_error_line "$ERROR_REASON"
  printf 'VERDICT: ERROR\n'
  exit 3
fi

if [ "$A_PASS" -eq "$A_TOTAL" ]; then a_status=PASS; else a_status=FAIL; fi
printf 'PHASE A: %s (%s/%s commands passed)\n' "$a_status" "$A_PASS" "$A_TOTAL"
if [ "$B_STATUS" = "SKIPPED" ]; then
  printf 'PHASE B: SKIPPED\n'
else
  printf 'PHASE B: %s (exit %s)\n' "$B_STATUS" "$B_EXIT"
fi
if [ "$OUTCOME" = "FAIL" ]; then
  printf 'FAILED: %s (ids in %s/results)\n' "$FAIL_COUNT" "$RUN_DIR"
  printf 'VERDICT: FAIL\n'
  exit 1
fi
printf 'VERDICT: PASS\n'
exit 0
