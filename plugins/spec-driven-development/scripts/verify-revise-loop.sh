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
  LOCK_PID=$$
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

# finalize <code> <reason> <phase> [child_rc] [stderr_file]: the only stop routine.
# Order is fixed by the spec: issue log (Task 11 hook) -> stop record (Task 5
# hook) -> release lock and temp dir -> exactly one SDD-LOOP-EXIT line -> exit.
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
  trap 'finalize 129 "hangup (HUP)" "${SDD_LOOP_PHASE:-lock}"' HUP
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
