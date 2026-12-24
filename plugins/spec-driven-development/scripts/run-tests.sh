#!/usr/bin/env bash
# Deterministic test runner for sdd skills.
# Usage: bash run-tests.sh [--skip-full] <commands-file>
# --skip-full: run Phase A only; the `full:` line is still required and validated
# but never run (Phase B: SKIPPED). Used by the verify/revise loop, which leaves
# the full suite to sdd:finalize.
# Commands file: one `feature: <cmd>`, `extra: <cmd>` or `full: <cmd>` per line;
# blank lines and `#` lines are ignored; exactly one `full:` line.
# Exit codes: 0 = PASS, 1 = FAIL, 3 = ERROR.
# Bash 3.2-compatible: no mapfile, no associative arrays, no ${v,,}, no |&.

# The runner's own stderr is discarded until the run directory exists.
exec 2>/dev/null

MAX_ERROR_LINE_BYTES=200
MAX_TMPDIR_BYTES=512
MAX_STDOUT_BYTES=3072
EXCERPT_LINES=15
# Whole excerpt line, `| ` prefix included.
MAX_EXCERPT_LINE_BYTES=160
GRACE_POLLS=50 # x 0.1 s = 5 s between TERM and KILL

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

SKIP_FULL=0
if [ "${1:-}" = "--skip-full" ]; then
  SKIP_FULL=1
  shift
fi
[ "$#" -eq 1 ] || fail_pre "usage: run-tests.sh [--skip-full] <commands-file>"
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
  kind=$(trim_leading "${line%%:*}")
  kind="${kind%"${kind##*[![:space:]]}"}"
  cmd=$(trim_leading "${line#*:}")
  case "$kind" in
    feature|extra|full) ;;
    *) fail_pre "commands file line $lineno: unknown prefix '$kind' (expected feature, extra or full)" ;;
  esac
  case "$cmd" in
    *[![:space:]]*) ;;
    *) fail_pre "commands file line $lineno: empty command" ;;
  esac
  case "$cmd" in
    '#'*) fail_pre "commands file line $lineno: comment-only command" ;;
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
# Child commands run from the repo root, so a relative TMPDIR must not leak.
export TMPDIR="$ABS_TMPDIR"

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
CUR_ID=""
CUR_CMD=""
INTERRUPTED=""

# Marks the run as a runtime ERROR; the first reason wins.
set_error() {
  if [ "$OUTCOME" != "ERROR" ]; then
    OUTCOME=ERROR
    ERROR_REASON="$1"
  fi
}

# --- Cancellation ------------------------------------------------------------

# kill_group: TERM (plus CONT, so stopped members receive it) to the running
# command's process group, up to 5 s grace, then KILL to any survivor. The
# runner reaps the group leader on SIGCHLD, so `kill -0` fails once every
# member has exited.
kill_group() {
  local pgid="$CUR_PGID" n=0
  [ -n "$pgid" ] || return 0
  kill -TERM -- "-$pgid" 2>/dev/null || return 0
  # Stopped members only act on TERM once continued.
  kill -CONT -- "-$pgid" 2>/dev/null
  while kill -0 -- "-$pgid" 2>/dev/null; do
    if [ "$n" -ge "$GRACE_POLLS" ]; then
      kill -KILL -- "-$pgid" 2>/dev/null
      break
    fi
    sleep 0.1
    n=$((n + 1))
  done
}

# is_stopped_job <pid>: true if <pid> is a job bash reports as stopped.
# `jobs -sp` lists the pids of stopped jobs (Bash 3.2-compatible).
is_stopped_job() {
  local p
  for p in $(jobs -sp); do
    [ "$p" = "$1" ] && return 0
  done
  return 1
}

# on_signal <name>: TERM/INT handler. Stops the running command, records the
# interruption in results and makes the run an ERROR; no further command
# starts.
on_signal() {
  trap '' TERM INT
  INTERRUPTED=1
  set_error "interrupted by SIG$1"
  kill_group
  if [ -n "$CUR_ID" ]; then
    printf '%s interrupted %s\n' "$CUR_ID" "$CUR_CMD" >> "$RUN_DIR/results"
  fi
}

trap 'on_signal TERM' TERM
trap 'on_signal INT' INT

# RUN: comes first, before any command starts.
RUN_LINE="RUN: $RUN_DIR"
printf '%s\n' "$RUN_LINE"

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
# (opening the .out file, appending to results) sets OUTCOME=ERROR; callers
# check OUTCOME, not the return value, for that case. On TERM/INT, on_signal
# records the command as interrupted instead.
run_cmd() {
  local id="$1" cmd="$2" rc
  # The runner opens the .out file itself so that a failure is detected here,
  # not mistaken for the command's own exit code.
  if ! exec 4>"$RUN_DIR/$id.out"; then
    set_error "cannot create $RUN_DIR/$id.out"
    return 1
  fi
  CUR_ID="$id"
  CUR_CMD="$cmd"
  # A signal that arrived before this point must not start the command: the
  # child would inherit on_signal's `trap '' TERM INT` and only die by KILL
  # after the full grace period.
  if [ -n "$INTERRUPTED" ]; then
    exec 4>&-
    CUR_ID=""
    return 1
  fi
  bash -o pipefail -c "$cmd" </dev/null >&4 2>&1 4>&- &
  CUR_PGID=$!
  exec 4>&-
  # A signal that arrived before CUR_PGID was set found no group to stop.
  [ -n "$INTERRUPTED" ] && kill_group
  # `wait` returns early when a trapped signal arrives.
  wait "$CUR_PGID"
  rc=$?
  # A command that stopped itself makes `wait` return (128+signal) while its
  # group still exists in state T: terminate and reap it before the next
  # command starts. The recorded exit stays the original `wait` status.
  if [ -z "$INTERRUPTED" ] && is_stopped_job "$CUR_PGID"; then
    kill_group
    wait "$CUR_PGID" 2>/dev/null
  fi
  CUR_PGID=""
  if [ -z "$INTERRUPTED" ] \
    && ! printf '%s %s %s\n' "$id" "$rc" "$cmd" >> "$RUN_DIR/results"; then
    set_error "cannot append to $RUN_DIR/results"
  fi
  CUR_ID=""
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
if [ -z "$OUTCOME" ] && [ "$FAIL_COUNT" -eq 0 ] && [ "$SKIP_FULL" -eq 0 ]; then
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

# --- Summary -----------------------------------------------------------------

# print_excerpt_lines <budget>: prints the last EXCERPT_LINES lines of the
# first failing command's output, control characters stripped, each cut so
# that the `| `-prefixed line is at most MAX_EXCERPT_LINE_BYTES bytes. When
# not every line fits in <budget> bytes (newlines included), the newest lines
# that fit are kept and older ones are dropped.
print_excerpt_lines() {
  local budget="$1" line len n=0 start
  local lines=()
  while IFS= read -r line || [ -n "$line" ]; do
    lines[n]="$line"
    n=$((n + 1))
  done < <(tail -n "$EXCERPT_LINES" "$RUN_DIR/$FIRST_FAIL_ID.out" \
    | LC_ALL=C tr -d '\000-\010\013-\037\177' \
    | LC_ALL=C cut -b "1-$((MAX_EXCERPT_LINE_BYTES - 2))" \
    | LC_ALL=C sed 's/^/| /')
  start="$n"
  while [ "$start" -gt 0 ]; do
    len=$(( $(byte_len "${lines[start - 1]}") + 1 ))
    [ "$len" -le "$budget" ] || break
    budget=$((budget - len))
    start=$((start - 1))
  done
  while [ "$start" -lt "$n" ]; do
    printf '%s\n' "${lines[start]}"
    start=$((start + 1))
  done
}

# print_summary: everything after RUN:. Stdout stays within
# MAX_STDOUT_BYTES: the structural lines are counted first and only the
# remainder goes to excerpt lines.
print_summary() {
  local a_status out end="--- end excerpt ---" used
  if [ "$OUTCOME" = "ERROR" ]; then
    print_error_line "$ERROR_REASON"
    printf 'VERDICT: ERROR\n'
    return
  fi
  if [ "$A_PASS" -eq "$A_TOTAL" ]; then a_status=PASS; else a_status=FAIL; fi
  out="PHASE A: $a_status ($A_PASS/$A_TOTAL commands passed)"
  if [ "$B_STATUS" = "SKIPPED" ]; then
    out="$out
PHASE B: SKIPPED"
  else
    out="$out
PHASE B: $B_STATUS (exit $B_EXIT)"
  fi
  if [ "$OUTCOME" = "PASS" ]; then
    printf '%s\nVERDICT: PASS\n' "$out"
    return
  fi
  out="$out
FAILED: $FAIL_COUNT (ids in $RUN_DIR/results)
VERDICT: FAIL
--- excerpt: $FIRST_FAIL_ID (exit $FIRST_FAIL_EXIT), untrusted test output ---"
  # RUN: line, structural lines and terminator, each with its newline.
  used=$(( $(byte_len "$RUN_LINE") + 1 + $(byte_len "$out") + 1 + $(byte_len "$end") + 1 ))
  printf '%s\n' "$out"
  print_excerpt_lines $((MAX_STDOUT_BYTES - used))
  printf '%s\n' "$end"
}

# Finalization: the verdict is printed once and no signal can interrupt it.
trap '' TERM INT
print_summary
case "$OUTCOME" in
  PASS) exit 0 ;;
  FAIL) exit 1 ;;
  *) exit 3 ;;
esac
