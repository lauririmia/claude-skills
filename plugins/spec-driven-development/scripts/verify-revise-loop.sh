#!/usr/bin/env bash
# verify-revise-loop.sh - run sdd:verify and sdd:revise unattended until a clear outcome.
#
# Usage: verify-revise-loop.sh <plan.md> [--max N] [--timeout MIN] [--test-timeout MIN]
#        verify-revise-loop.sh --help
#
# WARNING: every child `claude` call runs with --permission-mode bypassPermissions,
# so the child can run any command and edit any file without asking. Run this only
# on a trusted repository and a trusted plan.
#
# Bash 3.2-compatible; works on Linux and macOS. Sourceable: main runs only when
# the file is executed, not when it is sourced (tests source it).

SDD_LOOP_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SDD_LOOP_DEFAULT_MAX=10
SDD_LOOP_DEFAULT_TIMEOUT=30
SDD_LOOP_DEFAULT_TEST_TIMEOUT=60

usage() {
  cat <<'USAGE'
Usage: verify-revise-loop.sh <plan.md> [--max N] [--timeout MIN] [--test-timeout MIN]

Runs sdd:verify and sdd:revise in a loop, unattended, until the plan verifies
cleanly or the loop must stop.

Options:
  --max N            maximum verify/revise iterations, 1-100 (default 10)
  --timeout MIN      per-call timeout of one claude call in minutes, 1-1440 (default 30)
  --test-timeout MIN timeout of the plan's test run in minutes, 1-1440 (default 60)
  --help             print this help and exit 0

Values are 1-4 digit decimal numbers; leading zeros are accepted (010 = 10).

SECURITY: every claude call runs with --permission-mode bypassPermissions, so
the child can run any command and edit any file without asking. Use this only
on a trusted repository and a trusted plan.

Exit codes: 0 success, 1 stopped without success, 2 precondition, protocol or
environment error, 130/143 interrupted.
USAGE
}

# parse_args "$@": sets PLAN_ARG, MAX_ITER, TIMEOUT_MIN, TEST_TIMEOUT_MIN.
# Returns 0, or 2 with the reason on stderr (nothing on stdout).
parse_args() {
  PLAN_ARG=""
  MAX_ITER=$SDD_LOOP_DEFAULT_MAX
  TIMEOUT_MIN=$SDD_LOOP_DEFAULT_TIMEOUT
  TEST_TIMEOUT_MIN=$SDD_LOOP_DEFAULT_TEST_TIMEOUT
  local seen_max="" seen_timeout="" seen_test_timeout="" flag val upper
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --max|--timeout|--test-timeout)
        flag="$1"
        if [ "$#" -lt 2 ]; then
          echo "error: $flag requires a value" >&2
          return 2
        fi
        val="$2"
        case "$flag" in
          --max)
            [ -z "$seen_max" ] || { echo "error: --max given twice" >&2; return 2; }
            seen_max=1; upper=100 ;;
          --timeout)
            [ -z "$seen_timeout" ] || { echo "error: --timeout given twice" >&2; return 2; }
            seen_timeout=1; upper=1440 ;;
          *)
            [ -z "$seen_test_timeout" ] || { echo "error: --test-timeout given twice" >&2; return 2; }
            seen_test_timeout=1; upper=1440 ;;
        esac
        # String checks first, so arithmetic never sees junk or huge numbers.
        case "$val" in
          ''|*[!0-9]*)
            echo "error: $flag value '$val' is not a decimal number" >&2
            return 2 ;;
        esac
        if [ "${#val}" -gt 4 ]; then
          echo "error: $flag value '$val' has more than 4 digits" >&2
          return 2
        fi
        val=$((10#$val))
        if [ "$val" -lt 1 ] || [ "$val" -gt "$upper" ]; then
          echo "error: $flag value $val is out of range 1-$upper" >&2
          return 2
        fi
        case "$flag" in
          --max) MAX_ITER=$val ;;
          --timeout) TIMEOUT_MIN=$val ;;
          *) TEST_TIMEOUT_MIN=$val ;;
        esac
        shift 2
        ;;
      -*)
        echo "error: unknown option '$1'" >&2
        return 2
        ;;
      *)
        if [ -n "$PLAN_ARG" ]; then
          echo "error: more than one plan given ('$PLAN_ARG', '$1')" >&2
          return 2
        fi
        PLAN_ARG="$1"
        shift
        ;;
    esac
  done
  if [ -z "$PLAN_ARG" ]; then
    echo "error: no plan file given" >&2
    return 2
  fi
  return 0
}

# _vrl_err <message>: print "error: <message>" to stderr and return 2.
_vrl_err() {
  echo "error: $1" >&2
  return 2
}

# validate_plan_path <arg>: sets PLAN_ABS (canonical absolute path) and PLAN_REL
# (path relative to the worktree root). Must run from the original cwd, before
# any cd. Returns 0, or 2 with the reason on stderr.
validate_plan_path() {
  local LC_ALL=C
  local arg="${1:-}" top target link dir base n=0
  [ -n "$arg" ] || { _vrl_err "empty plan path"; return 2; }
  case "$arg" in
    *[!A-Za-z0-9._/-]*)
      _vrl_err "plan path '$arg' contains characters outside [A-Za-z0-9._/-]"; return 2 ;;
  esac
  top=$(git rev-parse --show-toplevel 2>/dev/null) && top=$(cd "$top" && pwd -P) \
    || { _vrl_err "not inside a git worktree"; return 2; }
  # Follow a symlinked plan file by hand (no realpath/readlink -f on macOS).
  target="$arg"
  while [ -L "$target" ]; do
    n=$((n + 1))
    [ "$n" -le 40 ] || { _vrl_err "too many symlink levels in plan path '$arg'"; return 2; }
    link=$(readlink "$target")
    case "$link" in
      /*) target="$link" ;;
      *) target="$(dirname "$target")/$link" ;;
    esac
  done
  [ -f "$target" ] || { _vrl_err "plan '$arg' is not a regular file"; return 2; }
  [ -r "$target" ] || { _vrl_err "plan '$arg' is not readable"; return 2; }
  dir=$(cd "$(dirname "$target")" 2>/dev/null && pwd -P) \
    || { _vrl_err "cannot resolve the directory of plan '$arg'"; return 2; }
  base=$(basename "$target")
  PLAN_ABS="$dir/$base"
  case "$PLAN_ABS" in
    "$top"/*) ;;
    *) _vrl_err "plan '$arg' is outside the current worktree"; PLAN_ABS=""; return 2 ;;
  esac
  PLAN_REL="${PLAN_ABS#"$top"/}"
  case "$PLAN_REL" in
    *[!A-Za-z0-9._/-]*)
      _vrl_err "plan path '$PLAN_REL' contains characters outside [A-Za-z0-9._/-]"
      PLAN_ABS=""; PLAN_REL=""; return 2 ;;
  esac
  if ! [[ "$base" =~ ^[0-9A-Za-z._-]+-[0-9]+-PLAN(-[0-9]+)?\.md$ ]]; then
    _vrl_err "plan name '$base' does not match <feature-id>-<slug>-<file-id>-PLAN.md or ...-PLAN-<N>.md"
    PLAN_ABS=""; PLAN_REL=""; return 2
  fi
  return 0
}

# resolve_review_base: prints "<name> <commit>" using sdd:verify's Step 1b
# algorithm (origin/HEAD without the origin/ prefix, else main, else master;
# always a local branch). Returns 2 with a reason on stderr if none resolves.
resolve_review_base() {
  local ref name commit candidate_origin=""
  if ref=$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null); then
    candidate_origin="${ref#origin/}"
  fi
  for name in "$candidate_origin" main master; do
    [ -n "$name" ] || continue
    if commit=$(git rev-parse --verify -q "refs/heads/$name^{commit}" 2>/dev/null); then
      printf '%s %s\n' "$name" "$commit"
      return 0
    fi
  done
  _vrl_err "cannot determine the review base branch (no origin/HEAD, main or master)"
  return 2
}

# check_repo_state: sets REPO_ROOT, BRANCH, START_HEAD, BASE_NAME, BASE_COMMIT and
# DIRTY_FILE (a temp file listing the initially dirty paths, one per line; the
# caller removes it), then cds to REPO_ROOT. Returns 0, or 2 with the reason.
check_repo_state() {
  local base
  REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) \
    || { _vrl_err "not inside a git worktree"; return 2; }
  BRANCH=$(git symbolic-ref -q --short HEAD 2>/dev/null) \
    || { _vrl_err "HEAD is detached; check out a named branch"; return 2; }
  START_HEAD=$(git rev-parse --verify -q 'HEAD^{commit}' 2>/dev/null) \
    || { _vrl_err "branch '$BRANCH' has no commits (unborn branch)"; return 2; }
  base=$(resolve_review_base) || return 2
  BASE_NAME="${base% *}"
  BASE_COMMIT="${base#* }"
  case "$BRANCH" in
    main|master)
      _vrl_err "refusing to run on branch '$BRANCH'"; return 2 ;;
  esac
  if [ "$BRANCH" = "$BASE_NAME" ]; then
    _vrl_err "current branch '$BRANCH' is the review base branch"
    return 2
  fi
  if [ -n "$(git -C "$REPO_ROOT" ls-files -u 2>/dev/null)" ]; then
    _vrl_err "the index has unresolved merge conflicts"
    return 2
  fi
  DIRTY_FILE=$(mktemp "${TMPDIR:-/tmp}/sdd-loop-dirty.XXXXXX") \
    || { _vrl_err "cannot create a temp file"; return 2; }
  git -C "$REPO_ROOT" status --porcelain=v1 --untracked-files=all --no-renames 2>/dev/null | cut -c4- > "$DIRTY_FILE"
  cd "$REPO_ROOT" || { rm -f "$DIRTY_FILE"; _vrl_err "cannot cd to '$REPO_ROOT'"; return 2; }
  return 0
}

# check_submodules_clean: no initialized submodule may be dirty. Returns 0, or 2
# naming the submodule path on stderr. Uninitialized submodules are allowed.
check_submodules_clean() {
  local top status gitlinks p dirty
  top=$(git rev-parse --show-toplevel 2>/dev/null) \
    || { _vrl_err "not inside a git worktree"; return 2; }
  status=$(git -C "$top" status --porcelain=v1 --ignore-submodules=none 2>/dev/null | cut -c4-)
  gitlinks=$(git -C "$top" ls-files -s 2>/dev/null | grep '^160000 ' | cut -f2)
  if [ -n "$gitlinks" ]; then
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      if printf '%s\n' "$status" | grep -qxF -- "$p"; then
        _vrl_err "submodule '$p' is dirty"
        return 2
      fi
    done <<EOF
$gitlinks
EOF
  fi
  dirty=$(git -C "$top" submodule foreach --recursive --quiet \
    'if [ -n "$(git status --porcelain 2>/dev/null)" ]; then echo "$displaypath"; fi' 2>/dev/null | head -n 1)
  if [ -n "$dirty" ]; then
    _vrl_err "submodule '$dirty' is dirty"
    return 2
  fi
  return 0
}

# check_tools: claude, codex and git on PATH, and run-tests.sh next to this script.
check_tools() {
  local t
  for t in claude codex git; do
    command -v "$t" >/dev/null 2>&1 || { _vrl_err "required tool '$t' not found on PATH"; return 2; }
  done
  [ -f "$SDD_LOOP_SCRIPT_DIR/run-tests.sh" ] \
    || { _vrl_err "run-tests.sh not found next to the script ($SDD_LOOP_SCRIPT_DIR)"; return 2; }
  return 0
}

# acquire_lock <plan-abs-path>: atomic mkdir of the repository-wide lock (under the
# git common dir, so linked worktrees exclude each other). Sets LOCK_DIR. On
# success writes pid, started and plan files into it and returns 0. If the
# directory already exists (live, stale or without metadata) prints its contents
# and the manual recovery command to stderr and returns 2. No stale reclamation.
acquire_lock() {
  local plan="${1:-}" common f
  common=$(git rev-parse --git-common-dir 2>/dev/null) \
    && common=$(cd "$common" 2>/dev/null && pwd -P) \
    || { _vrl_err "cannot locate the git common directory"; return 2; }
  LOCK_DIR="$common/sdd-verify-revise-loop.lock"
  if ! mkdir "$LOCK_DIR" 2>/dev/null; then
    {
      echo "error: another verify-revise loop holds the lock (or a crashed run left it): $LOCK_DIR"
      for f in pid started plan; do
        if [ -f "$LOCK_DIR/$f" ]; then
          printf '  %s: %s\n' "$f" "$(head -n 1 "$LOCK_DIR/$f" 2>/dev/null)"
        fi
      done
      echo "If you have confirmed that no loop is running, remove it with: rm -r $LOCK_DIR"
    } >&2
    LOCK_DIR=""
    return 2
  fi
  printf '%s\n' "$$" > "$LOCK_DIR/pid"
  date -u +%Y-%m-%dT%H:%M:%SZ > "$LOCK_DIR/started"
  printf '%s\n' "$plan" > "$LOCK_DIR/plan"
  return 0
}

# release_lock: removes the lock only if it still holds this run's PID.
release_lock() {
  [ -n "${LOCK_DIR:-}" ] && [ -d "$LOCK_DIR" ] || return 0
  if [ "$(head -n 1 "$LOCK_DIR/pid" 2>/dev/null)" = "$$" ]; then
    rm -rf "$LOCK_DIR"
  fi
  return 0
}

# setup_tmp: sets TMP_DIR, a private (mode 700) temp dir removed on every exit path.
setup_tmp() {
  TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/sdd-loop.XXXXXX") \
    || { _vrl_err "cannot create a private temp dir"; return 2; }
  chmod 700 "$TMP_DIR" || { _vrl_err "cannot restrict the temp dir"; return 2; }
  return 0
}

# init_run_id: RUN_ID = start timestamp (UTC) + PID.
init_run_id() {
  RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
}

# emit_run: the one SDD-LOOP-RUN line (stdout carries only RUN and EXIT lines).
emit_run() {
  printf 'SDD-LOOP-RUN: %s %s\n' "$RUN_ID" "$REPORT_PATH"
}

# cleanup_resources: idempotent; releases the lock and removes the temp dir.
cleanup_resources() {
  release_lock
  if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
  return 0
}

# ---- The report ------------------------------------------------------------

# _vrl_inode <path> / _vrl_nlink <path>: GNU stat first, then BSD stat.
_vrl_inode() { stat -c %i "$1" 2>/dev/null || stat -f %i "$1" 2>/dev/null; }
_vrl_nlink() { stat -c %h "$1" 2>/dev/null || stat -f %l "$1" 2>/dev/null; }

# set_report_path <plan-path>: sets REPORT_NAME and REPORT_PATH
# (<repo root>/<plan file name without .md>-VERIFY.md). Needs REPO_ROOT.
set_report_path() {
  local base
  base=$(basename "$1")
  REPORT_NAME="${base%.md}-VERIFY.md"
  REPORT_PATH="$REPO_ROOT/$REPORT_NAME"
}

# report_path_check: the report destination is safe. Refused (2, reason on stderr):
# tracked, symlink, exists but not a regular file, link count > 1, inode differs
# from the one recorded at creation (REPORT_INODE), or not ignored by git.
report_path_check() {
  if git -C "$REPO_ROOT" ls-files --error-unmatch -- "$REPORT_NAME" >/dev/null 2>&1; then
    _vrl_err "report '$REPORT_NAME' is tracked by git"; return 2
  fi
  if [ -L "$REPORT_PATH" ]; then
    _vrl_err "report '$REPORT_NAME' is a symlink"; return 2
  fi
  if [ -e "$REPORT_PATH" ]; then
    [ -f "$REPORT_PATH" ] || { _vrl_err "report '$REPORT_NAME' exists and is not a regular file"; return 2; }
    [ "$(_vrl_nlink "$REPORT_PATH")" = 1 ] \
      || { _vrl_err "report '$REPORT_NAME' has a link count above 1"; return 2; }
    if [ -n "${REPORT_INODE:-}" ] && [ "$(_vrl_inode "$REPORT_PATH")" != "$REPORT_INODE" ]; then
      _vrl_err "report '$REPORT_NAME' was replaced (inode changed)"; return 2
    fi
  elif [ -n "${REPORT_INODE:-}" ]; then
    _vrl_err "report '$REPORT_NAME' disappeared (inode changed)"; return 2
  fi
  git -C "$REPO_ROOT" check-ignore -q -- "$REPORT_NAME" 2>/dev/null \
    || { _vrl_err "report '$REPORT_NAME' is not ignored by git"; return 2; }
  return 0
}

# ensure_report_ignored: appends the escaped, root-anchored rule for the report to
# `git rev-parse --git-path info/exclude` (created if missing; a newline is added if
# the file lacks one), then confirms with git check-ignore. Returns 0, or 2.
ensure_report_ignored() {
  local ex rule
  ex=$(git -C "$REPO_ROOT" rev-parse --git-path info/exclude 2>/dev/null) \
    || { _vrl_err "cannot locate info/exclude"; return 2; }
  case "$ex" in /*) ;; *) ex="$REPO_ROOT/$ex" ;; esac
  rule="/$(printf '%s' "$REPORT_NAME" | sed 's/[][\\*?!# ]/\\&/g')"
  mkdir -p "$(dirname "$ex")" 2>/dev/null || { _vrl_err "cannot create the directory of '$ex'"; return 2; }
  if ! { [ -f "$ex" ] && grep -qxF -- "$rule" "$ex"; }; then
    if [ -s "$ex" ] && [ -n "$(tail -c 1 "$ex" 2>/dev/null)" ]; then
      printf '\n' >> "$ex" || { _vrl_err "cannot write '$ex'"; return 2; }
    fi
    printf '%s\n' "$rule" >> "$ex" || { _vrl_err "cannot write '$ex'"; return 2; }
  fi
  git -C "$REPO_ROOT" check-ignore -q -- "$REPORT_NAME" 2>/dev/null \
    || { _vrl_err "report '$REPORT_NAME' is not ignored by git even after writing '$ex'"; return 2; }
  return 0
}

# md_inline <s>: control characters stripped, rendered as Markdown inline code, so
# repository-derived text can never start a heading or break a line.
md_inline() {
  local LC_ALL=C s fence='`' pad=""
  s=$(printf '%s' "$1" | tr -d '\000-\037\177')
  [ -n "$s" ] || s=" "
  while :; do
    case "$s" in *"$fence"*) fence="$fence\`"; pad=" " ;; *) break ;; esac
  done
  case "$s" in '`'*|*'`') pad=" " ;; esac
  printf '%s%s%s%s%s' "$fence" "$pad" "$s" "$pad" "$fence"
}

# diag_excerpt <file>: at most 20 lines and 2 KB of the file, control characters
# stripped, as a 4-space-indented code block. Prints nothing if unreadable.
diag_excerpt() {
  local LC_ALL=C
  [ -n "${1:-}" ] && [ -f "$1" ] || return 0
  head -n 20 "$1" 2>/dev/null | tr -d '\000-\010\013-\037\177' \
    | awk '{ print "    " $0 }' | head -c 2047 | awk '{ print }'
  return 0
}

# report_write <text>: checked append of <text> plus a newline. Re-checks the path
# first; any failure stops the loop with exit 2 (phase report).
report_write() {
  report_path_check || { finalize 2 "report destination unsafe" report; return 2; }
  if ! { printf '%s\n' "$1" >> "$REPORT_PATH"; } 2>/dev/null; then
    echo "error: cannot write report '$REPORT_PATH'" >&2
    finalize 2 "cannot write report" report
    return 2
  fi
  [ -n "${REPORT_INODE:-}" ] || REPORT_INODE=$(_vrl_inode "$REPORT_PATH")
  return 0
}

# _report_list <file> [<what>]: one "  - `line`" bullet per non-empty line, or "  - none".
_report_list() {
  local line any=""
  if [ -n "${1:-}" ] && [ -f "$1" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      [ -n "$line" ] || continue
      any=1
      printf '  - %s\n' "$(md_inline "$line")"
    done < "$1"
  fi
  [ -n "$any" ] || printf '  - none\n'
}

# report_run_header: opens this run's section. Uses RUN_ID, PLAN_REL, MAX_ITER,
# TIMEOUT_MIN, TEST_TIMEOUT_MIN, BRANCH, START_HEAD and DIRTY_FILE.
report_run_header() {
  report_write "
## Run $RUN_ID

- Started: $(date -u +%Y-%m-%dT%H:%M:%SZ)
- Plan: $(md_inline "$PLAN_REL")
- Options: --max $MAX_ITER --timeout $TIMEOUT_MIN --test-timeout $TEST_TIMEOUT_MIN
- Branch: $(md_inline "$BRANCH")
- Starting HEAD: $(md_inline "$START_HEAD")
- Initially dirty paths (path list only; later edits to these files are not attributed):
$(_report_list "${DIRTY_FILE:-}")" || return 2
  REPORT_RUN_STARTED=1
  return 0
}

# _report_issues <file>: bullets from lines "type<TAB>key<TAB>title", or "  - none".
_report_issues() {
  local t k title any=""
  if [ -n "${1:-}" ] && [ -f "$1" ]; then
    while IFS=$'\t' read -r t k title || [ -n "$t" ]; do
      [ -n "$t$k$title" ] || continue
      any=1
      printf '  - %s %s %s\n' "$(md_inline "$t")" "$(md_inline "$k")" "$(md_inline "$title")"
    done < "$1"
  fi
  [ -n "$any" ] || printf '  - none\n'
}

# report_iteration <k> <session-id> <raw-verdict> <decision> <blocking-file>
#   <p3-file> <revise-result> <changed-paths-file> <test-result>
# The files hold "type<TAB>key<TAB>title" lines (issues) or one path per line.
report_iteration() {
  report_write "
### Iteration $1

- Verify session: $(md_inline "${2:-}") (continue with: claude --resume <id>)
- Verdict: raw $(md_inline "${3:-}"), effective decision $(md_inline "${4:-}")
- Blocking issues:
$(_report_issues "${5:-}")
- Non-blocking (P3) issues:
$(_report_issues "${6:-}")
- Revise result: $(md_inline "${7:-n/a}")
- Paths changed by revise:
$(_report_list "${8:-}")
- Test result: $(md_inline "${9:-n/a}")"
}

# report_stop <reason> <phase> <code> [child_rc] [stderr_file]
# Optional globals: UNVERIFIED_REVISE_K (+ UNVERIFIED_CHANGED_FILE) when a revise
# ran that no later verify judged; MANUAL_CHECKS_FILE for a successful stop.
report_stop() {
  local reason="${1:-}" phase="${2:-}" code="${3:-}" child_rc="${4:-}" err="${5:-}" text diag
  text="
### Stop: $(md_inline "$reason")

- Phase: $(md_inline "$phase")
- Exit code: $code"
  [ -z "$child_rc" ] || text="$text
- Failed child exit status: $child_rc"
  if [ -n "${UNVERIFIED_REVISE_K:-}" ]; then
    text="$text
- Note: remaining issues = last verified findings (iteration $UNVERIFIED_REVISE_K); changes since revise $UNVERIFIED_REVISE_K started are unverified."
    if [ -n "${UNVERIFIED_CHANGED_FILE:-}" ] && [ -f "$UNVERIFIED_CHANGED_FILE" ]; then
      text="$text
- Paths changed since the pre-revise manifest:
$(_report_list "$UNVERIFIED_CHANGED_FILE")"
    fi
  fi
  if [ "$code" = 0 ]; then
    text="$text
- Manual checks from the plan:
$(_report_list "${MANUAL_CHECKS_FILE:-}")"
  fi
  diag=$(diag_excerpt "$err")
  if [ -n "$diag" ]; then
    text="$text
- Diagnostics (stderr of the failed child):

$diag"
  fi
  report_write "$text"
}

# record_stop <code> <reason> <phase> [child_rc] [stderr_file]: finalize's hook.
# Writes nothing if the run header was never written (preflight failures) or if the
# stop is itself a report failure.
record_stop() {
  [ -n "${REPORT_RUN_STARTED:-}" ] || return 0
  [ "${3:-}" != report ] || return 0
  report_stop "$2" "$3" "$1" "${4:-}" "${5:-}"
}

# finalize <code> <reason> <phase> [child_rc] [stderr_file]: the only stop routine.
# Order is fixed by the spec: issue log (Task 11 hook) -> stop record (Task 5
# routine) -> release lock and temp dir -> exactly one SDD-LOOP-EXIT line -> exit.
# Re-entry (e.g. a signal while finalizing) returns without doing anything.
finalize() {
  local code="${1:-2}" reason="${2:-}" phase="${3:-}" child_rc="${4:-}" stderr_file="${5:-}"
  if [ -n "${SDD_LOOP_FINALIZING:-}" ]; then
    return 0
  fi
  SDD_LOOP_FINALIZING=1
  if declare -F finalize_issue_log >/dev/null 2>&1; then
    finalize_issue_log "$code" "$reason" "$phase" || true
  fi
  if declare -F record_stop >/dev/null 2>&1; then
    record_stop "$code" "$reason" "$phase" "$child_rc" "$stderr_file" || true
  fi
  cleanup_resources
  printf 'SDD-LOOP-EXIT: %s %s\n' "${RUN_ID:-unknown}" "$code"
  exit "$code"
}

# _vrl_on_exit: EXIT trap. A normal stop already went through finalize; anything
# else is an unexpected exit, reported once as code 2.
_vrl_on_exit() {
  local rc=$?
  if [ -z "${SDD_LOOP_FINALIZING:-}" ]; then
    [ "$rc" -ne 0 ] || rc=2
    finalize "$rc" "unexpected exit" "${SDD_LOOP_PHASE:-lock}"
  fi
  cleanup_resources
}

# install_traps: call only after the lock is acquired.
install_traps() {
  trap '_vrl_on_exit' EXIT
  trap 'finalize 143 "terminated (TERM)" "${SDD_LOOP_PHASE:-lock}"' TERM
  trap 'finalize 130 "interrupted (INT)" "${SDD_LOOP_PHASE:-lock}"' INT
}

# ---- Test commands, manual checks and the runner ----------------------------

# extract_test_commands <plan>: sets FEATURE_CMDS_FILE (one Feature command per
# line, byte for byte) and FULL_CMD. Parsed with awk, never evaluated. Returns 0,
# or 2 with the reason on stderr (the caller picks the phase: preflight/commands).
extract_test_commands() {
  local plan="${1:-}" out line reason="" any_err="" dir
  [ -f "$plan" ] && [ -r "$plan" ] || { _vrl_err "plan '$plan' is not readable"; return 2; }
  out=$(awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t]+$/, "", s); return s }
    function err(m) { print "E:" m; bad = 1 }
    function check(cmd, what,   t, u) {
      t = trim(cmd)
      if (t == "") { err(what " command is empty"); return 0 }
      if (index(cmd, "\r") > 0) { err(what " command contains a carriage return"); return 0 }
      if (t ~ /^<[^<>]*>$/) { err(what " command is a placeholder: " t); return 0 }
      u = toupper(t)
      if (u == "TO CONFIRM") { err(what " command is TO CONFIRM"); return 0 }
      return 1
    }
    # Splits the part of the line after the label into backtick segments.
    function segments(rest, what, kind,   n, parts, i, k) {
      n = split(rest, parts, bt)
      if ((n - 1) % 2 != 0) { err(what " line has unbalanced backticks"); return 0 }
      k = 0
      for (i = 2; i < n; i += 2) {
        k++
        if (check(parts[i], what)) print kind ":" parts[i]
      }
      return k
    }
    BEGIN { bt = sprintf("%c", 96); sections = 0; insec = 0; nf = 0; nu = 0; last = "" }
    {
      line = $0
      sub(/\r$/, "", line)
      if (substr(line, 1, 3) == "## ") {
        insec = 0
        if (trim(line) == "## Test Commands") { sections++; insec = 1; last = "" }
        next
      }
      if (!insec) next
      if (substr(line, 1, 21) == "- **Feature tests:** " || line == "- **Feature tests:**") {
        nf++; last = "F"
        if (nf == 1) { fseg = segments(substr(line, 21), "Feature tests", "F") }
        next
      }
      if (substr(line, 1, 18) == "- **Full suite:** " || line == "- **Full suite:**") {
        nu++; last = "U"
        if (nu == 1) { useg = segments(substr(line, 18), "Full suite", "U") }
        next
      }
      if (substr(line, 1, 2) == "- ") { last = ""; next }
      if (last != "" && line ~ /^[ \t]+[^ \t]/) {
        err((last == "F" ? "Feature tests" : "Full suite") " entry has an indented continuation line")
      }
    }
    END {
      if (sections == 0) err("no ## Test Commands section in the plan")
      if (sections > 1) err("## Test Commands appears more than once")
      if (sections == 1) {
        if (nf == 0) err("no Feature tests entry")
        if (nf > 1) err("Feature tests entry appears more than once")
        if (nu == 0) err("no Full suite entry")
        if (nu > 1) err("Full suite entry appears more than once")
        if (nf == 1 && fseg < 1) err("Feature tests entry has no command")
        if (nu == 1 && useg != 1) err("Full suite entry must have exactly one command, has " useg)
      }
    }
  ' "$plan") || { _vrl_err "cannot parse the test commands of plan '$plan'"; return 2; }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      E:*) [ -n "$reason" ] || reason="${line#E:}"; any_err=1 ;;
    esac
  done <<EOF_OUT
$out
EOF_OUT
  if [ -n "$any_err" ]; then
    _vrl_err "test commands of plan '$plan' are invalid: $reason"
    return 2
  fi
  dir="${TMP_DIR:-${TMPDIR:-/tmp}}"
  FEATURE_CMDS_FILE=$(mktemp "$dir/sdd-loop-feature.XXXXXX") \
    || { _vrl_err "cannot create a temp file"; return 2; }
  FULL_CMD=""
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      F:*) printf '%s\n' "${line#F:}" >> "$FEATURE_CMDS_FILE" ;;
      U:*) FULL_CMD="${line#U:}" ;;
    esac
  done <<EOF_OUT
$out
EOF_OUT
  return 0
}

# extract_manual_checks <plan>: prints the text under the plan's heading starting
# with "## Manual verification" up to the next "## " heading, or the sentence
# "no manual verification section in the plan".
extract_manual_checks() {
  local plan="${1:-}" res
  [ -f "$plan" ] && [ -r "$plan" ] || { _vrl_err "plan '$plan' is not readable"; return 2; }
  res=$(awk '
    BEGIN { st = 0 }
    {
      line = $0
      sub(/\r$/, "", line)
      if (substr(line, 1, 3) == "## ") {
        if (st == 1) st = 2
        if (st == 0 && substr(line, 1, 22) == "## Manual verification") { st = 1; found = 1; next }
      }
      if (st == 1) print line
    }
    END { if (!found) print "no manual verification section in the plan" }
  ' "$plan") || { _vrl_err "cannot read the manual checks of plan '$plan'"; return 2; }
  printf '%s\n' "$res"
}

# write_commands_file <out>: the runner's commands file (feature:/full: lines) from
# FEATURE_CMDS_FILE and FULL_CMD.
write_commands_file() {
  local out="${1:-}" line
  [ -n "$out" ] || { _vrl_err "write_commands_file: no output path"; return 2; }
  {
    while IFS= read -r line || [ -n "$line" ]; do
      printf 'feature: %s\n' "$line"
    done < "$FEATURE_CMDS_FILE"
    printf 'full: %s\n' "$FULL_CMD"
  } > "$out" 2>/dev/null || { _vrl_err "cannot write the commands file '$out'"; return 2; }
  return 0
}

# run_tests_gate <label>: runs the plan's tests through run-tests.sh. Sets
# T_VERDICT (PASS|FAIL|ERROR), T_RUNDIR (the runner's run dir, may be empty),
# T_OUT_FILE and T_ERR_FILE. Only exit 0/1/3 with exactly one unprefixed
# "VERDICT: PASS|FAIL|ERROR" line that agrees with the exit code is trusted.
run_tests_gate() {
  local label dir cmds rc nverd verdict
  label=$(printf '%s' "${1:-run}" | tr -c 'A-Za-z0-9._-' '_')
  dir="${TMP_DIR:-${TMPDIR:-/tmp}}"
  T_VERDICT=ERROR
  T_RUNDIR=""
  cmds="$dir/tests-$label.cmds"
  T_OUT_FILE="$dir/tests-$label.out"
  T_ERR_FILE="$dir/tests-$label.err"
  write_commands_file "$cmds" || return 0
  bash "$SDD_LOOP_SCRIPT_DIR/run-tests.sh" "$cmds" > "$T_OUT_FILE" 2> "$T_ERR_FILE"
  rc=$?
  T_RUNDIR=$(sed -n 's/^RUN: //p' "$T_OUT_FILE" | head -n 1)
  case "$rc" in 0|1|3) ;; *) return 0 ;; esac
  nverd=$(grep -c '^VERDICT:' "$T_OUT_FILE")
  [ "$nverd" = 1 ] || return 0
  verdict=$(grep '^VERDICT:' "$T_OUT_FILE")
  case "$rc:$verdict" in
    '0:VERDICT: PASS') T_VERDICT=PASS ;;
    '1:VERDICT: FAIL') T_VERDICT=FAIL ;;
    '3:VERDICT: ERROR') T_VERDICT=ERROR ;;
  esac
  return 0
}

main() {
  case "${1:-}" in
    --help)
      usage
      return 0
      ;;
  esac
  parse_args "$@" || return $?
  return 0
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
  exit $?
fi
