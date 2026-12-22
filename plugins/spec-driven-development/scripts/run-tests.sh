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

# Pre-execution error: prints `ERROR: <reason>` (single line, the whole line
# at most MAX_ERROR_LINE_BYTES bytes) and `VERDICT: ERROR`, then exits 3.
fail_pre() {
  local reason
  # 7 bytes go to the `ERROR: ` prefix.
  reason=$(printf '%s' "$1" | tr '\n\r' '  ' | LC_ALL=C cut -b "1-$((MAX_ERROR_LINE_BYTES - 7))")
  printf 'ERROR: %s\n' "$reason"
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
ABS_TMPDIR=$(cd "$raw_tmp" && pwd -P && printf x) \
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
cd "$REPO_ROOT" || fail_pre "cannot enter repository root: $REPO_ROOT"

# --- Run directory -----------------------------------------------------------

RUN_DIR=$(mktemp -d "$ABS_TMPDIR/sdd-tests.XXXXXX") && [ -n "$RUN_DIR" ] \
  || fail_pre "cannot create run directory in $ABS_TMPDIR"
chmod 700 "$RUN_DIR" || fail_pre "cannot set mode 700 on run directory $RUN_DIR"

# Execution (phases A and B) and the summary are added by later tasks.
exit 0
