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

# An exported CDPATH makes `cd` print the directory, corrupting $(cd ... && pwd -P) captures.
unset CDPATH

SDD_LOOP_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
SDD_LOOP_DEFAULT_MAX=10
SDD_LOOP_DEFAULT_TIMEOUT=30
SDD_LOOP_DEFAULT_TEST_TIMEOUT=60
# Run-owned resources cleaned by cleanup_resources: never inherit them from the environment.
ISSUE_LOG_TMP=""
TMP_DIR=""

usage() {
  cat <<'USAGE'
Usage: verify-revise-loop.sh <plan.md> [--max N] [--timeout MIN] [--test-timeout MIN]

Runs sdd:verify and sdd:revise in a loop, unattended, until the plan verifies
cleanly or the loop must stop. Only the plan's Feature tests run (Phase A); the
full suite is left to sdd:finalize. A Feature test failing after a revise does
not stop the loop: it becomes a blocking issue of the next iteration.
The report is written next to the plan, as <feature-id>-<slug>-<N>-PLAN-VERIFY.md.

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
    # The trailing marker keeps a link target ending in a newline intact.
    link=$(readlink "$target" && printf x) \
      || { _vrl_err "cannot read the symlink in plan path '$arg'"; return 2; }
    link="${link%x}"
    link="${link%$'\n'}"
    case "$link" in
      ''|*[!A-Za-z0-9._/-]*)
        _vrl_err "symlink target in plan path '$arg' is empty or contains characters outside [A-Za-z0-9._/-]"
        return 2 ;;
    esac
    case "$link" in
      /*) target="$link" ;;
      *) target="$(dirname "$target")/$link" ;;
    esac
  done
  [ -f "$target" ] || { _vrl_err "plan '$arg' is not a regular file"; return 2; }
  [ -r "$target" ] || { _vrl_err "plan '$arg' is not readable"; return 2; }
  dir=$(cd -P "$(dirname "$target")" 2>/dev/null && pwd -P) \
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
  local plan_re='^[0-9]+-[0-9A-Za-z._-]+-[0-9]+-PLAN(-[0-9]+)?\.md$'
  if ! [[ "$base" =~ $plan_re ]]; then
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
  # Full ref, not --short: --short yields "remotes/origin/x" when a local
  # branch "origin/x" makes the short name ambiguous.
  if ref=$(git symbolic-ref -q refs/remotes/origin/HEAD 2>/dev/null); then
    candidate_origin="${ref#refs/remotes/origin/}"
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

# current_branch: prints the checked-out branch name, or returns 1 if HEAD is
# detached. Reads the full ref and strips only the literal "refs/heads/" prefix:
# --short prints "heads/<name>" when a tag of the same name exists, which would
# bypass the protected-branch and base-branch comparisons.
current_branch() {
  local ref
  ref=$(git symbolic-ref -q HEAD 2>/dev/null) || return 1
  printf '%s\n' "${ref#refs/heads/}"
}

# check_repo_state: sets REPO_ROOT, BRANCH, START_HEAD, BASE_NAME, BASE_COMMIT and
# DIRTY_FILE (a temp file listing the initially dirty paths, one per line; the
# caller removes it), then cds to REPO_ROOT. Returns 0, or 2 with the reason.
check_repo_state() {
  local base
  REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null) \
    || { _vrl_err "not inside a git worktree"; return 2; }
  BRANCH=$(current_branch) \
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
      printf 'If you have confirmed that no loop is running, remove it with: rm -r %q\n' "$LOCK_DIR"
    } >&2
    LOCK_DIR=""
    return 2
  fi
  # Fail closed: a lock without complete metadata must not be held.
  if ! { printf '%s\n' "$$" > "$LOCK_DIR/pid" \
      && date -u +%Y-%m-%dT%H:%M:%SZ > "$LOCK_DIR/started" \
      && printf '%s\n' "$plan" > "$LOCK_DIR/plan"; } 2>/dev/null; then
    rm -rf "$LOCK_DIR"
    _vrl_err "cannot write the lock metadata in $LOCK_DIR"
    LOCK_DIR=""
    return 2
  fi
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
  # A temp dir inside the repo worktree that git does not ignore would show up in the
  # manifest as a false "verify modified the implementation". Compare physical paths.
  if [ -n "${REPO_ROOT:-}" ]; then
    local phys_tmp phys_root
    phys_tmp=$(cd -P "$TMP_DIR" 2>/dev/null && pwd -P) || phys_tmp=""
    phys_root=$(cd -P "$REPO_ROOT" 2>/dev/null && pwd -P) || phys_root=""
    case "$phys_tmp/" in
      "$phys_root"/*)
        if [ -n "$phys_root" ] && ! git -C "$phys_root" check-ignore -q -- "$phys_tmp" 2>/dev/null; then
          rm -rf "$TMP_DIR"
          TMP_DIR=""
          _vrl_err "TMPDIR is inside the repository and not git-ignored; set TMPDIR outside the repo or ignore it"
          return 2
        fi
        ;;
    esac
  fi
  return 0
}

# init_run_id: RUN_ID = start timestamp (UTC) + PID.
init_run_id() {
  RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$$"
}

# emit_run: the one SDD-LOOP-RUN line (stdout carries only RUN and EXIT lines).
# Ends the pre-RUN state (SDD_LOOP_PRE_RUN) right after the line.
emit_run() {
  printf 'SDD-LOOP-RUN: %s %s\n' "$RUN_ID" "$REPORT_PATH"
  SDD_LOOP_PRE_RUN=""
}

# cleanup_resources: idempotent; releases the lock and removes the temp dir.
cleanup_resources() {
  release_lock
  if [ -n "${ISSUE_LOG_TMP:-}" ]; then
    rm -f "$ISSUE_LOG_TMP"
    ISSUE_LOG_TMP=""
  fi
  if [ -n "${TMP_DIR:-}" ] && [ -d "$TMP_DIR" ]; then
    rm -rf "$TMP_DIR"
  fi
  return 0
}

# ---- The report ------------------------------------------------------------

# _vrl_inode <path> / _vrl_nlink <path>: GNU stat first, then BSD stat.
_vrl_inode() { stat -c %i "$1" 2>/dev/null || stat -f %i "$1" 2>/dev/null; }
_vrl_nlink() { stat -c %h "$1" 2>/dev/null || stat -f %l "$1" 2>/dev/null; }

# set_report_path <plan-path>: sets REPORT_NAME (repo-relative) and REPORT_PATH. The
# report lives next to the plan (docs/) and is a normal, versionable file named
# <feature-id>-<slug>-<N>-<PLAN|PLAN-n>-VERIFY.md, where <N> is the next free file-id of
# the feature (the plan's own id is not reused). A report that an earlier run already
# wrote for this plan (its "- Plan:" line names it) is reused, so runs append to it.
# Needs REPO_ROOT and PLAN_REL.
set_report_path() {
  local plan="$1" dir base re fid slug suffix prefix f name rest num best=-1 max=0 top
  dir=$(dirname "$plan")
  base=$(basename "$plan")
  re='^([0-9]+)-([0-9A-Za-z._-]+)-([0-9]+)-(PLAN(-[0-9]+)?)\.md$'
  if [[ "$base" =~ $re ]]; then
    fid="${BASH_REMATCH[1]}"; slug="${BASH_REMATCH[2]}"; suffix="${BASH_REMATCH[4]}"
    max=$((10#${BASH_REMATCH[3]}))
  else
    REPORT_NAME="${base%.md}-VERIFY.md"
    REPORT_PATH="$dir/$REPORT_NAME"
    REPORT_NAME="${REPORT_PATH#"$REPO_ROOT"/}"
    return 0
  fi
  prefix="$fid-$slug-"
  for f in "$dir/$prefix"*; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    name=$(basename "$f")
    rest=${name#"$prefix"}
    num=${rest%%-*}
    case "$num" in ''|*[!0-9]*) continue ;; esac
    num=$((10#$num))
    [ "$num" -le "$max" ] || max=$num
    if [ "$rest" = "${rest%%-*}-$suffix-VERIFY.md" ]; then
      if [ -f "$f" ] && [ ! -L "$f" ] && grep -qxF -- "- Plan: $(md_inline "$PLAN_REL")" "$f" 2>/dev/null \
        && [ "$num" -gt "$best" ]; then
        best=$num
        REPORT_PATH="$f"
      fi
    fi
  done
  if [ "$best" -lt 0 ]; then
    REPORT_PATH="$dir/$prefix$((max + 1))-$suffix-VERIFY.md"
  fi
  top="$REPO_ROOT"
  REPORT_NAME="${REPORT_PATH#"$top"/}"
}

# report_shape_check: the report destination has a safe shape. Refused (2, reason on
# stderr): symlink, exists but not a regular file, link count > 1, inode differs from
# the one recorded at creation (REPORT_INODE), or gone after creation.
report_shape_check() {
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
  return 0
}

# report_path_check: the report destination is safe (see report_shape_check). Refused
# with 2 (reason on stderr) otherwise.
report_path_check() {
  report_shape_check || return 2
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
- Tests: Feature tests only (Phase A); the full suite is left to sdd:finalize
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
- Exit code: $code
- issue log: ${ISSUE_LOG_STATUS:-unchanged}"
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
  if [ -n "${PENDING_TEST_FILE:-}" ] && [ "$code" != 0 ]; then
    text="$text
- Note: the Feature tests were failing after the last revise and no later test run passed (details: the test result of the last iteration)."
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

# ---- Issue log ---------------------------------------------------------------

# _vrl_mode <file>: octal permission bits (GNU stat first, then BSD).
_vrl_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1" 2>/dev/null; }

# find_issue_log <plan>: for docs/<feature-id>-<slug>-<file-id>-PLAN-<N>.md prints the
# path of docs/<feature-id>-<slug>-*-ISSUE-<N>-LOG.md with the highest file-id
# (verify's Algorithm B). Status 1 (nothing printed) for other plans or no log.
find_issue_log() {
  local plan="${1:-}" dir base stem n pre fid f mid id best="" bestid=-1
  dir=$(dirname "$plan"); base=$(basename "$plan")
  case "$base" in *-PLAN-[0-9]*.md) ;; *) return 1 ;; esac
  stem=${base%.md}
  n=${stem##*-PLAN-}
  case "$n" in ''|*[!0-9]*) return 1 ;; esac
  pre=${stem%-PLAN-*}
  fid=${pre##*-}
  case "$fid" in ''|*[!0-9]*) return 1 ;; esac
  pre=${pre%-*}
  [ -n "$pre" ] || return 1
  for f in "$dir/$pre"-*-ISSUE-"$n"-LOG.md; do
    [ -f "$f" ] || [ -L "$f" ] || continue
    mid=${f##*/}; mid=${mid#"$pre"-}; mid=${mid%-ISSUE-"$n"-LOG.md}
    case "$mid" in ''|*[!0-9]*) continue ;; esac
    id=$((10#$mid))
    if [ "$id" -gt "$bestid" ]; then bestid=$id; best=$f; fi
  done
  [ -n "$best" ] || return 1
  printf '%s\n' "$best"
}

# _vrl_failed_commands <run-dir>: prints one "exit<TAB>cmd" line per failed command of
# <run-dir>/results (lines "<id> <exit> <cmd>"). Status 1 if the file is missing, a
# line is malformed, or no failure is found.
_vrl_failed_commands() {
  local f="${1:-}/results" line id ex cmd any=""
  [ -n "${1:-}" ] && [ -f "$f" ] || return 1
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    IFS=' ' read -r id ex cmd <<EOF_F
$line
EOF_F
    case "$ex" in ''|*[!0-9]*) return 1 ;; esac
    [ -n "$id" ] && [ -n "$cmd" ] || return 1
    if [ "$((10#$ex))" -ne 0 ]; then
      any=1
      printf '%s\t%s\n' "$ex" "$cmd"
    fi
  done < "$f"
  [ -n "$any" ]
}

# _vrl_fence_step <line>: Markdown fence tracking, same rules as extract_test_commands
# (up to 3 spaces + 3+ backticks or tildes opens; a backtick info string may not contain
# backticks; it closes on the same char, at least as long, only whitespace after). Keeps
# its state in VRL_INF / VRL_FCH / VRL_FLEN (callers reset VRL_INF="" first) and sets
# VRL_FENCED=1 when the line is a fence delimiter or inside a fence, else 0.
_vrl_fence_step() {
  local l="${1%$'\r'}" re='^ {0,3}(`{3,}|~{3,})(.*)$' fl frest fc
  VRL_FENCED=0
  if [[ $l =~ $re ]]; then
    fl="${BASH_REMATCH[1]}"; frest="${BASH_REMATCH[2]}"; fc="${fl:0:1}"
    if [ -n "$VRL_INF" ]; then
      case "$frest" in *[!\ \	]*) ;; *)
        if [ "$fc" = "$VRL_FCH" ] && [ "${#fl}" -ge "$VRL_FLEN" ]; then VRL_INF=""; fi ;;
      esac
      VRL_FENCED=1; return 0
    fi
    if ! { [ "$fc" = '`' ] && [ "${frest#*\`}" != "$frest" ]; }; then
      VRL_INF=1; VRL_FCH="$fc"; VRL_FLEN="${#fl}"; VRL_FENCED=1
    fi
    return 0
  fi
  [ -z "$VRL_INF" ] || VRL_FENCED=1
  return 0
}

# _vrl_count_headings <file>: number of exact "## Verification" lines (LF or CRLF) outside
# fenced code blocks.
_vrl_count_headings() {
  local line n=0 VRL_INF="" VRL_FCH="" VRL_FLEN=0 VRL_FENCED=0
  while IFS= read -r line || [ -n "$line" ]; do
    _vrl_fence_step "$line"
    [ "$VRL_FENCED" = 0 ] || continue
    case "$line" in '## Verification'|'## Verification'$'\r') n=$((n + 1)) ;; esac
  done < "$1"
  printf '%s' "$n"
}

# render_verification <outcome>: the new content of the "## Verification" section, one
# line per output line, the status line first. <outcome> is "Verified", "Verified after
# fixes" or "Discrepancies remain". Reads IT_BLK, IT_P3 (final verify), LOOP_FIXED_FILE,
# LOOP_DISMISSED_FILE, FIN_REASON, FIN_PHASE, T_RUNDIR, UNVERIFIED_*.
render_verification() {
  local outcome="${1:-}" line t k title ex cmd rd failed
  printf '%s\n' "$outcome"
  case "$outcome" in
    Verified|"Verified after fixes")
      if [ -f "${LOOP_FIXED_FILE:-}" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
          [ -n "$line" ] || continue
          printf -- '- FIXED: %s\n' "$(md_inline "$line")"
        done < "$LOOP_FIXED_FILE"
      fi
      if [ -f "${LOOP_DISMISSED_FILE:-}" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
          [ -n "$line" ] || continue
          printf -- '- dismissed by investigation: %s\n' "$(md_inline "$line")"
        done < "$LOOP_DISMISSED_FILE"
      fi
      if [ -f "${IT_P3:-}" ]; then
        while IFS=$'\t' read -r t k title || [ -n "$t" ]; do
          [ -n "$t$k$title" ] || continue
          printf -- '- non-blocking (final verify): %s %s %s\n' "$(md_inline "$t")" "$(md_inline "$k")" "$(md_inline "$title")"
        done < "$IT_P3"
      fi
      ;;
    *)
      printf -- '- Stop reason: %s\n' "$(md_inline "${FIN_REASON:-}")"
      if [ -f "${IT_BLK:-}" ]; then
        while IFS=$'\t' read -r t k title || [ -n "$t" ]; do
          [ -n "$t$k$title" ] || continue
          printf -- '- Blocking issue (last verify): %s %s %s\n' "$(md_inline "$t")" "$(md_inline "$k")" "$(md_inline "$title")"
        done < "$IT_BLK"
      fi
      if [ -f "${LOOP_DISMISSED_FILE:-}" ]; then
        while IFS= read -r line || [ -n "$line" ]; do
          [ -n "$line" ] || continue
          printf -- '- dismissed by investigation, pending developer decision: %s\n' "$(md_inline "$line")"
        done < "$LOOP_DISMISSED_FILE"
      fi
      if [ "${FIN_PHASE:-}" = tests ]; then
        rd=$(printf '%s' "${T_RUNDIR:-unknown}" | LC_ALL=C tr -d '\000-\037\177')
        if failed=$(_vrl_failed_commands "${T_RUNDIR:-}"); then
          printf -- '- Outstanding blocker: the test gate failed (run dir: %s)\n' "$rd"
          while IFS=$'\t' read -r ex cmd; do
            printf -- '- Failed test command (exit %s): %s\n' "$ex" "$(md_inline "$cmd")"
          done <<EOF_R
$failed
EOF_R
        else
          printf -- '- Outstanding blocker: the test gate failed; failed commands unavailable, see %s\n' "$rd"
        fi
      fi
      if [ -n "${UNVERIFIED_REVISE_K:-}" ]; then
        printf -- '- Note: changes since revise %s started are unverified (no later verify judged them).\n' "$UNVERIFIED_REVISE_K"
        if [ -f "${UNVERIFIED_CHANGED_FILE:-}" ]; then
          while IFS= read -r line || [ -n "$line" ]; do
            [ -n "$line" ] || continue
            printf -- '- Unverified changed path: %s\n' "$(md_inline "$line")"
          done < "$UNVERIFIED_CHANGED_FILE"
        fi
      fi
      ;;
  esac
}

# update_issue_log <log>: replaces the content of the single "## Verification" section
# from the outcome in FIN_CODE (+ LOOP_REVISE_RAN). Everything else is kept byte for
# byte. The new file is written next to the original, given its permissions and moved
# over it with mv. Any failure leaves the log untouched: status 2 (phase issue-log).
update_issue_log() {
  local log="${1:-}" dir base tmp mode outcome count line hasnl state eol nl body bl pend wf
  local VRL_INF="" VRL_FCH="" VRL_FLEN=0 VRL_FENCED=0
  if [ -L "$log" ]; then
    _vrl_err "the issue log '$log' is a symlink; refusing to replace it"; return 2
  fi
  if [ ! -f "$log" ] || [ ! -r "$log" ]; then
    _vrl_err "cannot read the issue log '$log'"; return 2
  fi
  count=$(_vrl_count_headings "$log")
  if [ "$count" != 1 ]; then
    _vrl_err "the issue log '$log' must contain exactly one '## Verification' heading (found $count)"
    return 2
  fi
  case "${FIN_CODE:-}" in
    0) if [ -n "${LOOP_REVISE_RAN:-}" ] && { [ ! -f "${LOOP_FIXED_FILE:-}" ] || [ -s "$LOOP_FIXED_FILE" ]; }; then outcome="Verified after fixes"; else outcome="Verified"; fi ;;
    1) outcome="Discrepancies remain" ;;
    *) _vrl_err "no issue-log outcome for exit code '${FIN_CODE:-}'"; return 2 ;;
  esac
  dir=$(dirname "$log"); base=$(basename "$log")
  tmp=$(mktemp "$dir/.$base.XXXXXX" 2>/dev/null) \
    || { _vrl_err "cannot create a temporary file next to '$log'"; return 2; }
  ISSUE_LOG_TMP=$tmp
  body=$(render_verification "$outcome")
  state=before; eol=""; pend=""; wf=0
  {
    while :; do
      if IFS= read -r line; then hasnl=1
      else
        [ -n "$line" ] || break
        hasnl=0
      fi
      nl=$'\n'; [ "$hasnl" = 1 ] || nl=""
      _vrl_fence_step "$line"
      case "$state" in
        before)
          if [ "$VRL_FENCED" = 1 ]; then
            printf '%s%s' "$line" "$nl" || { wf=1; break; }
            continue
          fi
          case "$line" in
            '## Verification'|'## Verification'$'\r')
              eol=$'\n'; [ "$line" = '## Verification' ] || eol=$'\r\n'
              printf '## Verification%s%s' "$eol" "$eol" || { wf=1; break; }
              while IFS= read -r bl; do printf '%s%s' "$bl" "$eol" || { wf=1; break; }; done <<<"$body"
              [ "$wf" = 0 ] || break
              state=in ;;
            *) printf '%s%s' "$line" "$nl" || { wf=1; break; } ;;
          esac ;;
        in)
          if [ "$VRL_FENCED" = 1 ]; then pend=""; continue; fi
          case "$line" in
            '## '*)
              if [ -n "$pend" ]; then printf '%s' "$pend"; else printf '%s' "$eol"; fi || { wf=1; break; }
              printf '%s%s' "$line" "$nl" || { wf=1; break; }
              state=after ;;
            ''|$'\r') pend="$pend$line$nl" ;;
            *) pend="" ;;
          esac ;;
        *) printf '%s%s' "$line" "$nl" || { wf=1; break; } ;;
      esac
    done < "$log" || wf=1
    [ "$state" != in ] || printf '%s' "$pend" || wf=1
  } > "$tmp" 2>/dev/null || wf=1
  if [ "$wf" != 0 ] || [ ! -s "$tmp" ] || [ "$(_vrl_count_headings "$tmp")" != 1 ]; then
    rm -f "$tmp"
    _vrl_err "cannot build the updated issue log for '$log'"; return 2
  fi
  mode=$(_vrl_mode "$log")
  if [ -z "$mode" ] || ! chmod "$mode" "$tmp" 2>/dev/null; then
    rm -f "$tmp"
    _vrl_err "cannot copy the permissions of '$log'"; return 2
  fi
  # A cancellation requested while finalizing (FIN_PENDING) wins before the commit
  # point: drop the temp file, leave the log as it was (rc 3 = unchanged).
  if [ -n "${FIN_PENDING:-}" ]; then
    rm -f "$tmp"
    ISSUE_LOG_TMP=""
    return 3
  fi
  if ! mv -f "$tmp" "$log" 2>/dev/null; then
    rm -f "$tmp"
    _vrl_err "cannot replace the issue log '$log'"; return 2
  fi
  ISSUE_LOG_TMP=""
  return 0
}

# finalize_issue_log: finalize's step 2. Only exit 0/1 of an issue-derived plan with an
# existing log updates it (the rename is the commit point). A failure changes the
# outcome in FIN_CODE/FIN_REASON/FIN_PHASE to exit 2, phase issue-log. Sets
# ISSUE_LOG_STATUS (updated|unchanged|failed).
finalize_issue_log() {
  local log
  ISSUE_LOG_STATUS=unchanged
  case "${FIN_CODE:-}" in 0|1) ;; *) return 0 ;; esac
  [ -z "${FIN_PENDING:-}" ] || return 0
  [ -n "${PLAN_ABS:-}" ] || return 0
  log=$(find_issue_log "$PLAN_ABS") || return 0
  local rc=0
  update_issue_log "$log" || rc=$?
  if [ "$rc" = 0 ]; then
    ISSUE_LOG_STATUS=updated
    return 0
  fi
  [ "$rc" != 3 ] || return 0
  ISSUE_LOG_STATUS=failed
  FIN_CODE=2
  FIN_REASON="cannot update the issue log"
  FIN_PHASE=issue-log
  FIN_CHILD_CLEAR=1
  return 1
}

# finalize <code> <reason> <phase> [child_rc] [stderr_file]: the only stop routine.
# Order is fixed by the spec: (1) provisional outcome (the arguments), (2) issue log
# update (the commit point; a failure makes the outcome exit 2, phase issue-log),
# (3) stop record with the definitive outcome, (4) release lock and temp dir, then
# exactly one SDD-LOOP-EXIT line and exit. Re-entry (e.g. a signal while finalizing)
# only notes an interruption, which replaces the outcome before the stop record.
finalize() {
  local code="${1:-2}" reason="${2:-}" phase="${3:-}" child_rc="${4:-}" stderr_file="${5:-}"
  if [ -n "${SDD_LOOP_FINALIZING:-}" ]; then
    case "$code" in 130|143) FIN_PENDING="$code|$reason|$phase" ;; esac
    return 0
  fi
  SDD_LOOP_FINALIZING=1
  FIN_CODE=$code; FIN_REASON=$reason; FIN_PHASE=$phase; FIN_CHILD_CLEAR=""; FIN_PENDING=""
  ISSUE_LOG_STATUS=unchanged
  _vrl_refresh_changed
  if declare -F finalize_issue_log >/dev/null 2>&1; then
    finalize_issue_log || true
  fi
  if [ -n "$FIN_PENDING" ]; then
    FIN_CODE=${FIN_PENDING%%|*}
    FIN_PENDING=${FIN_PENDING#*|}
    FIN_REASON=${FIN_PENDING%|*}
    FIN_PHASE=${FIN_PENDING##*|}
    FIN_PENDING=""
    FIN_CHILD_CLEAR=1
  fi
  if [ -n "$FIN_CHILD_CLEAR" ]; then child_rc=""; stderr_file=""; fi
  # A failed stop-record write makes the run an error (spec: exit 2).
  if declare -F record_stop >/dev/null 2>&1; then
    record_stop "$FIN_CODE" "$FIN_REASON" "$FIN_PHASE" "$child_rc" "$stderr_file" || FIN_CODE=2
  fi
  cleanup_resources
  # A signal during record_stop/cleanup_resources only set FIN_PENDING again: it still
  # changes the exit code (the stop record is already written).
  if [ -n "$FIN_PENDING" ]; then
    FIN_CODE=${FIN_PENDING%%|*}
  fi
  # Before SDD-LOOP-RUN (main sets SDD_LOOP_PRE_RUN until then) stdout stays empty.
  [ -n "${SDD_LOOP_PRE_RUN:-}" ] || printf 'SDD-LOOP-EXIT: %s %s\n' "${RUN_ID:-unknown}" "$FIN_CODE"
  exit "$FIN_CODE"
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

# _vrl_cancel_child: the wrapper's cancel path for the running child (CHILD_PID,
# CHILD_WATCHER_PID): TERM to the child, up to SDD_LOOP_KILL_GRACE seconds for it
# to go, then KILL its process group; then, as after any child end, TERM/KILL to
# whatever is left of its group, and only then the watcher is killed and reaped.
_vrl_cancel_child() {
  local last="$!" pid="${CHILD_PID:-}" wpid="${CHILD_WATCHER_PID:-}" grace polls n=0
  # A signal in run_child's start window: a process forked but not yet assigned
  # is the newest $! (never the value from before this run_child call).
  if [ -n "${CHILD_STARTING:-}" ] && [ -n "$last" ] && [ "$last" != "${CHILD_BANG_BEFORE:-}" ]; then
    [ -n "$pid" ] || pid=$last
    [ -n "$wpid" ] || [ "$last" = "$pid" ] || wpid=$last
  fi
  [ -n "$pid" ] || return 0
  grace="${SDD_LOOP_KILL_GRACE:-10}"
  case "$grace" in ''|*[!0-9]*) grace=10 ;; esac
  polls=$((10#$grace * 10))
  kill -TERM "$pid" 2>/dev/null
  while kill -0 "$pid" 2>/dev/null && [ "$n" -lt "$polls" ]; do
    sleep 0.1
    n=$((n + 1))
  done
  kill -0 "$pid" 2>/dev/null && kill -KILL -- "-$pid" 2>/dev/null
  wait "$pid" 2>/dev/null
  _vrl_sweep_group "$pid" "$polls"
  if [ -n "$wpid" ]; then
    kill -TERM -- "-$wpid" 2>/dev/null
    wait "$wpid" 2>/dev/null
  fi
  CHILD_PID=""
  CHILD_WATCHER_PID=""
  CHILD_STARTING=""
  return 0
}

# _vrl_paths_to_lines: NUL-delimited paths on stdin -> one line per path, with
# backslash written as \\ and newline as \n so a name never spans lines.
_vrl_paths_to_lines() {
  local p
  while IFS= read -r -d '' p; do
    p=${p//\\/\\\\}
    p=${p//$'\n'/\\n}
    printf '%s\n' "$p"
  done
}

# _vrl_refresh_changed: while a revise is unverified, recomputes the paths changed
# since its pre-revise manifest against the current tree (REVISE_PRE_MANIFEST,
# REVISE_PREHEAD), so later changes (post-revise tests, a following verify) are
# listed too; sets UNVERIFIED_CHANGED_FILE. Keeps the earlier list if fingerprinting fails.
_vrl_refresh_changed() {
  local post out
  [ -n "${UNVERIFIED_REVISE_K:-}" ] || return 0
  [ -n "${REVISE_PRE_MANIFEST:-}" ] && [ -f "$REVISE_PRE_MANIFEST" ] && [ -d "${TMP_DIR:-}" ] || return 0
  post="$TMP_DIR/refresh.post"; out="$TMP_DIR/refresh.changed"
  write_manifest "$post" 2>/dev/null || return 0
  manifest_changed_paths "$REVISE_PRE_MANIFEST" "$post" "${REVISE_PREHEAD:-}" 2>/dev/null \
    | _vrl_paths_to_lines > "$out" || return 0
  UNVERIFIED_CHANGED_FILE=$out
}

# _vrl_on_signal <130|143>: TERM/INT handler. Cancels the current child through the
# wrapper, writes the iteration section if one is open, then finalize with reason
# "interrupted" (finalize itself prints EXIT only after the RUN line). A signal
# while finalizing is only noted by finalize; a second signal while cancelling is
# ignored (the first one's code stands).
_vrl_on_signal() {
  local code="$1"
  if [ -n "${SDD_LOOP_FINALIZING:-}" ]; then
    finalize "$code" interrupted "${SDD_LOOP_PHASE:-lock}"
    return 0
  fi
  [ -z "${SDD_LOOP_INTERRUPTING:-}" ] || return 0
  SDD_LOOP_INTERRUPTING=$code
  [ -z "${SDD_LOOP_PRE_RUN:-}" ] || printf 'interrupted before start\n' >&2
  _vrl_cancel_child
  _vrl_refresh_changed
  # IT_REPORTED is set but empty only while an iteration's section is still open.
  if [ -n "${REPORT_RUN_STARTED:-}" ] && [ -n "${IT_REPORTED+x}" ] && [ -z "$IT_REPORTED" ] \
    && declare -F _iter_report >/dev/null 2>&1; then
    _iter_report 2>/dev/null || true
  fi
  finalize "$code" interrupted "${SDD_LOOP_PHASE:-lock}"
}

# install_traps: call only after the lock is acquired.
install_traps() {
  trap '_vrl_on_exit' EXIT
  trap '_vrl_on_signal 143' TERM
  trap '_vrl_on_signal 130' INT
}

# ---- Test commands, manual checks and the runner ----------------------------

# extract_test_commands <plan>: sets FEATURE_CMDS_FILE (one Feature command per
# line, byte for byte) and FULL_CMD. Parsed with awk, never evaluated. Returns 0,
# or 2 with the reason on stderr (the caller picks the phase: preflight/commands).
extract_test_commands() {
  local plan="${1:-}" out line reason="" any_err="" dir
  FEATURE_CMDS_FILE=""
  FULL_CMD=""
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
    function segments(rest, what, kind,   n, parts, i, k, t) {
      n = split(rest, parts, bt)
      if ((n - 1) % 2 != 0) { err(what " line has unbalanced backticks"); return 0 }
      k = 0
      if (n > 1) {
        if (trim(parts[1]) != "") err(what " line has text before the first command")
        for (i = 3; i < n; i += 2) {
          if (parts[i] !~ /^[ \t,]*$/) err(what " line has text between commands (only whitespace and commas allowed)")
        }
        # After the last command only whitespace or exactly one complete parenthesised
        # note is allowed: "(" ... first ")" ... optional final "." and nothing else
        # (a trailing backslash, "(note) && other (x)", "(a) (b)" or an unclosed "("
        # would silently drop commands).
        t = trim(parts[n])
        if (t != "" && (t !~ /^\([^)]*\)\.?$/ || index(t, bt) > 0)) err(what " line has text after the last command: " t)
      }
      for (i = 2; i < n; i += 2) {
        k++
        if (check(parts[i], what)) print kind ":" parts[i]
      }
      return k
    }
    BEGIN { bt = sprintf("%c", 96); sections = 0; insec = 0; nf = 0; nu = 0; last = ""; prev = 0 }
    {
      line = $0
      sub(/\r$/, "", line)
      # Markdown code fences (``` or ~~~, indented up to 3 spaces): every line inside
      # one is skipped, so a quoted example of the format is never taken as real. A
      # fence closes on the same character, at least as long, with only whitespace after.
      if (match(line, /^ ? ? ?(```+|~~~+)/)) {
        fl = substr(line, 1, RLENGTH); sub(/^ +/, "", fl)
        fc = substr(fl, 1, 1); fn = length(fl); frest = substr(line, RLENGTH + 1)
        if (infence) {
          if (fc == fch && fn >= flen && frest ~ /^[ \t]*$/) infence = 0
          next
        }
        # a backtick fence info string may not contain backticks
        if (!(fc == "`" && index(frest, bt) > 0)) { infence = 1; fch = fc; flen = fn; next }
      }
      if (infence) next
      if (substr(line, 1, 3) == "## ") {
        insec = 0
        if (trim(line) == "## Test Commands") { sections++; insec = 1; last = "" }
        next
      }
      if (!insec) next
      wasentry = prev; prev = 0
      # The label is recognized whatever follows it, so a malformed variant (tab, no
      # space) is still counted as an entry (duplicates are detected) and then rejected.
      if (substr(line, 1, 20) == "- **Feature tests:**") {
        nf++; last = "F"; prev = 1
        rest = substr(line, 21)
        if (rest != "" && substr(rest, 1, 1) != " ") err("Feature tests label must be followed by a space")
        if (nf == 1) { fseg = segments(rest, "Feature tests", "F") }
        next
      }
      if (substr(line, 1, 17) == "- **Full suite:**") {
        nu++; last = "U"; prev = 1
        rest = substr(line, 18)
        if (rest != "" && substr(rest, 1, 1) != " ") err("Full suite label must be followed by a space")
        if (nu == 1) { useg = segments(rest, "Full suite", "U") }
        next
      }
      if (substr(line, 1, 2) == "- ") { last = ""; next }
      if (last != "" && line ~ /^[ \t]+[^ \t]/) {
        err((last == "F" ? "Feature tests" : "Full suite") " entry has an indented continuation line")
      }
      else if (wasentry && line !~ /^[ \t]*$/ && line !~ /^[-*+#] /) {
        err((last == "F" ? "Feature tests" : "Full suite") " entry has a continuation line")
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
      F:*) printf '%s\n' "${line#F:}" >> "$FEATURE_CMDS_FILE" 2>/dev/null \
             || { _vrl_err "cannot write the Feature test commands to '$FEATURE_CMDS_FILE'"; return 2; } ;;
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
    BEGIN { st = 0; bt = sprintf("%c", 96) }
    {
      line = $0
      sub(/\r$/, "", line)
      # Markdown code fences (same rules as extract_test_commands): fenced lines never
      # open or close the section, but are kept when inside it.
      if (match(line, /^ ? ? ?(```+|~~~+)/)) {
        fl = substr(line, 1, RLENGTH); sub(/^ +/, "", fl)
        fc = substr(fl, 1, 1); fn = length(fl); frest = substr(line, RLENGTH + 1)
        if (infence) {
          if (fc == fch && fn >= flen && frest ~ /^[ \t]*$/) infence = 0
          if (st == 1) print line
          next
        }
        if (!(fc == "`" && index(frest, bt) > 0)) {
          infence = 1; fch = fc; flen = fn
          if (st == 1) print line
          next
        }
      }
      if (infence) { if (st == 1) print line; next }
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
# the accepted Feature set (ACCEPTED_FEATURE_FILE, else FEATURE_CMDS_FILE) and
# FULL_CMD.
write_commands_file() {
  local out="${1:-}" line src="${ACCEPTED_FEATURE_FILE:-$FEATURE_CMDS_FILE}" rc
  [ -n "$out" ] || { _vrl_err "write_commands_file: no output path"; return 2; }
  [ -f "$src" ] && [ -r "$src" ] || { _vrl_err "the Feature commands file '$src' is not a readable file"; return 2; }
  (
    # the loop's status is 1 when "$src" cannot be opened or a printf fails
    while IFS= read -r line || [ -n "$line" ]; do
      printf 'feature: %s\n' "$line"
    done < "$src" || exit 7
    printf 'full: %s\n' "$FULL_CMD"
  ) > "$out" 2>/dev/null
  rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -f "$out" 2>/dev/null
    _vrl_err "cannot write the commands file '$out' from the Feature commands '$src'"
    return 2
  fi
  return 0
}

# _vrl_time_unit: seconds per minute — SDD_LOOP_TIME_UNIT (test-only override) if it
# is 1-4 decimal digits and non-zero, else 60. Checked as a string, never evaluated.
_vrl_time_unit() {
  local u="${SDD_LOOP_TIME_UNIT:-}"
  case "$u" in
    [0-9]|[0-9][0-9]|[0-9][0-9][0-9]|[0-9][0-9][0-9][0-9])
      [ $((10#$u)) -gt 0 ] && { printf '%s' $((10#$u)); return 0; } ;;
  esac
  printf '60'
}

# run_tests_gate <label>: runs the plan's Feature tests (Phase A only: --skip-full,
# the full suite is left to sdd:finalize) through run-tests.sh. Sets
# T_VERDICT (PASS|FAIL|ERROR), T_RUNDIR (the runner's run dir, may be empty),
# T_OUT_FILE, T_ERR_FILE and T_TIMED_OUT (0|1). The runner goes through run_child
# under --test-timeout (TEST_TIMEOUT_MIN minutes of SDD_LOOP_TIME_UNIT seconds,
# default 60; the unit is a test-only override); a timeout is ERROR. Only exit
# 0/1/3 with exactly one unprefixed "VERDICT: PASS|FAIL|ERROR" line that agrees
# with the exit code is trusted.
run_tests_gate() {
  local label dir cmds rc nverd verdict tmo
  label=$(printf '%s' "${1:-run}" | tr -c 'A-Za-z0-9._-' '_')
  dir="${TMP_DIR:-${TMPDIR:-/tmp}}"
  T_VERDICT=ERROR
  T_RUNDIR=""
  cmds="$dir/tests-$label.cmds"
  T_OUT_FILE="$dir/tests-$label.out"
  T_ERR_FILE="$dir/tests-$label.err"
  T_TIMED_OUT=0
  write_commands_file "$cmds" || return 0
  tmo="${TEST_TIMEOUT_MIN:-$SDD_LOOP_DEFAULT_TEST_TIMEOUT}"
  case "$tmo" in ''|*[!0-9]*) tmo=$SDD_LOOP_DEFAULT_TEST_TIMEOUT ;; esac
  tmo=$((10#$tmo * $(_vrl_time_unit)))
  run_child "$tmo" "$T_OUT_FILE" "$T_ERR_FILE" bash "$SDD_LOOP_SCRIPT_DIR/run-tests.sh" --skip-full "$cmds"
  rc=$CHILD_RC
  T_TIMED_OUT=$CHILD_TIMED_OUT
  T_RUNDIR=$(sed -n 's/^RUN: //p' "$T_OUT_FILE" | head -n 1)
  # A recorded timeout wins over any output.
  [ "$T_TIMED_OUT" = 0 ] || return 0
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

# ---- Change manifest ----------------------------------------------------------
# Record lines (one per record, paths hex-encoded so they are newline-free):
#   H <head|unborn>                        HEAD
#   I <mode> <blob> <stage> <hexpath>      index entry (git ls-files -s)
#   S <xy> <hexpath>                       status entry (blanks in xy shown as _)
#   W <hexpath> f <hash> x|n               regular file (executable bit)
#   W <hexpath> l <hash>                   symlink (hash of the link target bytes)
#   W <hexpath> -                          deleted
# The file is sorted with LC_ALL=C sort.

# _vrl_hex <string>: lower-case hex of the bytes, one line, no whitespace.
_vrl_hex() { printf '%s' "$1" | od -An -v -tx1 | tr -d ' \n'; }

# _vrl_unhex <hex>: prints the decoded bytes (no trailing newline added).
_vrl_unhex() {
  local fmt
  fmt=$(printf '%s' "$1" | sed 's/../\\x&/g')
  # shellcheck disable=SC2059
  printf "$fmt"
}

# _vrl_manifest_body <top> <out>: runs in a subshell, leaves temp files at <out>.*.
_vrl_manifest_body() {
  local top="$1" out="$2" raw="$2.raw" lsf="$2.ls" stf="$2.st" gl="$2.gl" hx="$2.hx"
  local head rec path hp xy tag h mode
  cd "$top" || { _vrl_err "cannot cd to '$top'"; return 2; }
  head=$(git rev-parse --verify -q HEAD 2>/dev/null) || head=unborn
  printf 'H %s\n' "$head" > "$raw" || { _vrl_err "cannot write the manifest"; return 2; }
  : > "$gl"
  git ls-files -s -z > "$lsf" 2>/dev/null || { _vrl_err "git ls-files failed"; return 2; }
  # One streaming pass: od hexes the whole NUL-separated stream, awk splits it
  # into records (00 ends a record, the first 09 ends the ASCII meta part).
  od -An -v -tx1 < "$lsf" > "$hx" 2>/dev/null || { _vrl_err "cannot encode the index"; return 2; }
  # Paths go in via ENVIRON, not `awk -v`, which would process backslash escapes.
  VRL_RAW="$raw" VRL_GL="$gl" LC_ALL=C awk '
    BEGIN {
      raw = ENVIRON["VRL_RAW"]; gl = ENVIRON["VRL_GL"]
      d = "0123456789"; f = "abcdef"
      for (i = 0; i < 10; i++) dec[sprintf("3%d", i)] = substr(d, i + 1, 1)
      for (i = 0; i < 6; i++) dec["6" substr("123456", i + 1, 1)] = substr(f, i + 1, 1)
      dec["20"] = " "
      inpath = 0; meta = ""; ph = ""
    }
    {
      for (i = 1; i <= NF; i++) {
        b = $i
        if (b == "00") {
          n = split(meta, m, " ")
          printf "I %s %s %s %s\n", m[1], (n > 1 ? m[2] : ""), (n > 2 ? m[3] : ""), ph >> raw
          if (m[1] == "160000") print ph >> gl
          inpath = 0; meta = ""; ph = ""
        } else if (inpath) {
          ph = ph b
        } else if (b == "09") {
          inpath = 1
        } else {
          meta = meta dec[b]
        }
      }
    }
    END { close(raw); close(gl) }
  ' "$hx" || { _vrl_err "cannot encode the index"; return 2; }
  git status --porcelain=v1 -z --untracked-files=all --no-renames --ignore-submodules=none > "$stf" 2>/dev/null \
    || { _vrl_err "git status failed"; return 2; }
  while IFS= read -r -d '' rec; do
    xy=${rec:0:2}
    path=${rec:3}
    tag=$(printf '%s' "$xy" | tr ' ' '_')
    hp=$(_vrl_hex "$path")
    printf 'S %s %s\n' "$tag" "$hp" >> "$raw"
    if grep -qxF -- "$hp" "$gl"; then
      _vrl_err "submodule '$path' is dirty"
      return 2
    fi
    if [ -L "$path" ]; then
      h=$(set -o pipefail; readlink -- "$path" | git hash-object --stdin 2>/dev/null) \
        || { _vrl_err "cannot hash symlink '$path'"; return 2; }
      printf 'W %s l %s\n' "$hp" "$h" >> "$raw"
    elif [ -f "$path" ]; then
      h=$(git hash-object --no-filters -- "$path" 2>/dev/null) \
        || { _vrl_err "cannot hash '$path'"; return 2; }
      if [ -x "$path" ]; then mode=x; else mode=n; fi
      printf 'W %s f %s %s\n' "$hp" "$h" "$mode" >> "$raw"
    elif [ -d "$path" ] && case "$xy" in *D*) true ;; *) false ;; esac; then
      # tracked file replaced by a directory: its children are listed separately
      printf 'W %s -\n' "$hp" >> "$raw"
    elif [ -e "$path" ]; then
      _vrl_err "unsupported file type: '$path'"
      return 2
    else
      case "$xy" in
        *D*) printf 'W %s -\n' "$hp" >> "$raw" ;;
        *) _vrl_err "inconsistent snapshot: '$path' vanished"; return 2 ;;
      esac
    fi
  done < "$stf"
  LC_ALL=C sort "$raw" > "$out" 2>/dev/null || { _vrl_err "cannot sort the manifest"; return 2; }
  return 0
}

# write_manifest <outfile>: writes the change manifest of the current worktree.
# Returns 0, or 2 (phase "fingerprint") with the reason on stderr.
write_manifest() {
  local out="${1:-}" top rc
  [ -n "$out" ] || { _vrl_err "write_manifest: no output path"; return 2; }
  top=$(git rev-parse --show-toplevel 2>/dev/null) || { _vrl_err "not inside a git worktree"; return 2; }
  ( _vrl_manifest_body "$top" "$out" )
  rc=$?
  rm -f "$out.raw" "$out.ls" "$out.st" "$out.gl" "$out.hx"
  if [ "$rc" -ne 0 ]; then rm -f "$out"; return 2; fi
  return 0
}

# _vrl_record_hexpaths <manifest>: hex paths mentioned by S/W/I records.
_vrl_record_hexpaths() {
  awk '$1 == "I" { print $5 } $1 == "S" { print $3 } $1 == "W" { print $2 }' "$1"
}

# manifest_changed_paths <old> <new> <old-head>: prints (NUL-delimited, unique)
# the paths whose records differ between the manifests plus the paths of commits
# made since <old-head>. Run it inside the worktree.
manifest_changed_paths() {
  local old="${1:-}" new="${2:-}" oldhead="${3:-}" tmp rec hp
  tmp="${new}.chg.$$"
  {
    LC_ALL=C comm -3 "$old" "$new" | sed 's/^[[:space:]]*//' | LC_ALL=C sort > "$tmp.d"
    _vrl_record_hexpaths "$tmp.d"
    if [ -n "$oldhead" ] && [ "$oldhead" != unborn ]; then
      git diff --name-only -z "$oldhead" HEAD 2>/dev/null | while IFS= read -r -d '' rec; do
        _vrl_hex "$rec"
        printf '\n'
      done
    fi
  } | LC_ALL=C sort -u > "$tmp.h"
  while IFS= read -r hp; do
    [ -n "$hp" ] || continue
    _vrl_unhex "$hp"
    printf '\0'
  done < "$tmp.h"
  rm -f "$tmp.d" "$tmp.h"
  return 0
}

# manifest_verify_transition <before> <after>: postcondition 3. Returns 0 when
# the manifests are identical or differ only by git intent-to-add registrations
# (status "??" -> " A", identical worktree record, one new empty-blob stage-0
# index entry), else 1.
manifest_verify_transition() {
  local before="${1:-}" after="${2:-}" t empty n rc
  cmp -s "$before" "$after" && return 0
  t="${after}.tr.$$"
  _vrl_tr_fail() { rm -f "$t.rb" "$t.ra" "$t.cand" "$t.b2" "$t.a2"; return 1; }
  : > "$t.rb" && : > "$t.ra" || { _vrl_tr_fail; return 1; }
  empty=$(git hash-object -t blob --stdin < /dev/null 2>/dev/null)
  awk '$1 == "S" && $2 == "??" { print $3 }' "$before" > "$t.cand" || { _vrl_tr_fail; return 1; }
  # One bounded awk pass over cand + before + after (no per-path processes): a
  # candidate is accepted only when every condition of the intent-to-add
  # transition holds; the accepted records are written to $t.rb / $t.ra.
  TR_RB="$t.rb" TR_RA="$t.ra" TR_EMPTY="$empty" awk '
    function isbefore() { return FILENAME == ARGV[2] }
    FILENAME == ARGV[1] { if ($0 != "") cand[$0] = 1; next }
    {
      line = $0
      if ($1 == "S") {
        k = $3
        if (k in cand) {
          if (isbefore()) sb[k]++; else { sa[k]++; if (line == "S _A " k) hasA[k] = 1 }
        }
      } else if ($1 == "W") {
        rest = substr(line, 3); sp = index(rest, " ")
        if (substr(line, 2, 1) == " " && sp > 0) {
          k = substr(rest, 1, sp - 1)
          if (k in cand) {
            if (isbefore()) { if (k in wb) wb[k] = wb[k] "\n" line; else wb[k] = line }
            else { if (k in wa) wa[k] = wa[k] "\n" line; else wa[k] = line }
          }
        }
      } else if ($1 == "I") {
        k = $5
        if (k in cand) {
          if (isbefore()) ib[k]++; else { ia[k]++; ial[k] = line }
        }
      }
    }
    END {
      rb = ENVIRON["TR_RB"]; ra = ENVIRON["TR_RA"]; empty = ENVIRON["TR_EMPTY"]
      printf "" > rb; printf "" > ra
      for (k in cand) {
        if (k == "" || !(k in hasA)) continue
        if (sb[k] != 1 || sa[k] != 1) continue
        if (!(k in wb) || !(k in wa) || wb[k] != wa[k]) continue
        if (ib[k] != 0 || ia[k] != 1) continue
        l = ial[k]
        if (l == "I 100644 " empty " 0 " k || l == "I 100755 " empty " 0 " k) { }
        else if (l == "I 120000 " empty " 0 " k) {
          if (substr(wa[k], 1, length("W " k " l ")) != "W " k " l ") continue
        } else continue
        print "S ?? " k >> rb
        print "S _A " k >> ra
        print l >> ra
      }
      close(rb); close(ra)
    }
  ' "$t.cand" "$before" "$after" || { _vrl_tr_fail; return 1; }
  grep -vxF -f "$t.rb" "$before" > "$t.b2"; rc=$?
  [ "$rc" -le 1 ] || { _vrl_tr_fail; return 1; }
  grep -vxF -f "$t.ra" "$after" > "$t.a2"; rc=$?
  [ "$rc" -le 1 ] || { _vrl_tr_fail; return 1; }
  cmp -s "$t.b2" "$t.a2"
  n=$?
  rm -f "$t.rb" "$t.ra" "$t.cand" "$t.b2" "$t.a2"
  [ "$n" -eq 0 ] && return 0
  return 1
}

# ---- Child wrapper ---------------------------------------------------------------

# _vrl_sweep_group <pgid> <polls>: TERM to whatever is left of the process group,
# up to <polls> x 0.1 s for it to go, then KILL.
_vrl_sweep_group() {
  local pg="$1" polls="$2" n=0
  kill -0 -- "-$pg" 2>/dev/null || return 0
  kill -TERM -- "-$pg" 2>/dev/null
  while kill -0 -- "-$pg" 2>/dev/null; do
    if [ "$n" -ge "$polls" ]; then
      kill -KILL -- "-$pg" 2>/dev/null
      break
    fi
    sleep 0.1
    n=$((n + 1))
  done
  return 0
}

# run_child <timeout_seconds> <stdout_file> <stderr_file> <cmd> [args...]: the one
# wrapper for every external child (claude calls and the runner). The child runs
# with stdin /dev/null in its own process group (set -m) next to a watcher, also
# in its own group. On timeout the watcher records it, sends TERM to the child,
# waits up to SDD_LOOP_KILL_GRACE seconds (default 10; a test override) and then
# KILLs the child's group. After the child ends by any path, the rest of its group
# gets TERM, then KILL after the same grace; only then is the watcher killed and
# reaped. Sets CHILD_RC (the child's exit status) and CHILD_TIMED_OUT (0|1; a
# recorded timeout wins over any output or exit status). CHILD_PID and
# CHILD_WATCHER_PID are set while the child runs. Returns 0, or 2 on bad arguments.
run_child() {
  local tmo="${1:-}" out="${2:-}" err="${3:-}" grace polls flag pid wpid rc had_m=""
  CHILD_RC=""
  CHILD_TIMED_OUT=0
  CHILD_PID=""
  CHILD_WATCHER_PID=""
  [ "$#" -ge 4 ] || { _vrl_err "run_child: usage: <timeout> <out> <err> <cmd> [args...]"; return 2; }
  shift 3
  case "$tmo" in ''|*[!0-9]*) _vrl_err "run_child: bad timeout '$tmo'"; return 2 ;; esac
  grace="${SDD_LOOP_KILL_GRACE:-10}"
  case "$grace" in ''|*[!0-9]*) _vrl_err "run_child: bad kill grace '$grace'"; return 2 ;; esac
  tmo=$((10#$tmo))
  polls=$((10#$grace * 10))
  flag=$(mktemp "${TMP_DIR:-${TMPDIR:-/tmp}}/sdd-loop-timeout.XXXXXX") \
    || { _vrl_err "run_child: cannot create a temp file"; return 2; }
  rm -f "$flag"
  case "$-" in *m*) had_m=1 ;; esac
  # Start window: until CHILD_PID / CHILD_WATCHER_PID are assigned, the signal
  # path finds a just-forked process through $! (compared with the value before).
  CHILD_BANG_BEFORE=$!
  CHILD_STARTING=1
  set -m
  "$@" < /dev/null > "$out" 2> "$err" &
  pid=$!
  CHILD_PID=$pid
  (
    trap - EXIT INT TERM
    sleep "$tmo"
    : > "$flag"
    kill -TERM "$pid" 2>/dev/null
    n=0
    while kill -0 "$pid" 2>/dev/null && [ "$n" -lt "$polls" ]; do
      sleep 0.1
      n=$((n + 1))
    done
    kill -KILL -- "-$pid" 2>/dev/null
  ) < /dev/null > /dev/null 2>&1 &
  wpid=$!
  CHILD_WATCHER_PID=$wpid
  [ -n "$had_m" ] || set +m
  # `wait` also returns when the child stops or a trapped signal arrives: keep
  # waiting until the child is really gone (the watcher ends a stopped child).
  while :; do
    wait "$pid" 2>/dev/null
    rc=$?
    kill -0 "$pid" 2>/dev/null || break
    sleep 0.1
  done
  _vrl_sweep_group "$pid" "$polls"
  kill -TERM -- "-$wpid" 2>/dev/null
  wait "$wpid" 2>/dev/null
  CHILD_RC=$rc
  [ ! -e "$flag" ] || CHILD_TIMED_OUT=1
  rm -f "$flag"
  CHILD_PID=""
  CHILD_WATCHER_PID=""
  CHILD_STARTING=""
  return 0
}

# ---- Postconditions ----------------------------------------------------------------

# _vrl_pc_fail <phase> <reason>: sets POST_PHASE/POST_REASON, prints the reason, 2.
_vrl_pc_fail() {
  POST_PHASE="$1"
  POST_REASON="$2"
  _vrl_err "$2"
  return 2
}

# check_postconditions <verify|revise|runner>: spec "Child calls and
# postconditions" items 1-4, run after every child and before any decision. Uses
# REPO_ROOT, BRANCH, BASE_NAME, BASE_COMMIT, PLAN_ABS, FULL_CMD (as read at start),
# ACCEPTED_FEATURE_FILE (updated after an accepted revise), PRE_CHILD_MANIFEST
# (recorded just before a verify), TMP_DIR and the report globals. Returns 0, or
# 2 with POST_PHASE (verify|revise|tests|commands|fingerprint|report) and
# POST_REASON set and the reason on stderr. Run it from the repo root.
check_postconditions() {
  local kind="${1:-}" phase cur base msg save_f save_full nf nfull post missing rc
  POST_PHASE=""
  POST_REASON=""
  case "$kind" in
    verify) phase=verify ;;
    revise) phase=revise ;;
    runner) phase=tests ;;
    *) _vrl_pc_fail "${SDD_LOOP_PHASE:-preflight}" "check_postconditions: unknown child kind '$kind'"; return 2 ;;
  esac
  # 1. Repository, branch, HEAD, pinned base, submodules, conflicts, plan.
  cur=$(git rev-parse --show-toplevel 2>/dev/null)
  [ "$cur" = "$REPO_ROOT" ] \
    || { _vrl_pc_fail "$phase" "repository root changed (was '$REPO_ROOT', now '$cur')"; return 2; }
  cur=$(current_branch) \
    || { _vrl_pc_fail "$phase" "HEAD became detached (was on '$BRANCH')"; return 2; }
  [ "$cur" = "$BRANCH" ] \
    || { _vrl_pc_fail "$phase" "branch switched from '$BRANCH' to '$cur'"; return 2; }
  git rev-parse --verify -q 'HEAD^{commit}' >/dev/null 2>&1 \
    || { _vrl_pc_fail "$phase" "HEAD is no longer valid"; return 2; }
  base=$(resolve_review_base 2>/dev/null) \
    || { _vrl_pc_fail "$phase" "the review base no longer resolves"; return 2; }
  [ "$base" = "$BASE_NAME $BASE_COMMIT" ] \
    || { _vrl_pc_fail "$phase" "the review base changed (pinned '$BASE_NAME $BASE_COMMIT', now '$base')"; return 2; }
  msg=$(check_submodules_clean 2>&1) \
    || { _vrl_pc_fail "$phase" "${msg#error: }"; return 2; }
  [ -z "$(git ls-files -u 2>/dev/null)" ] \
    || { _vrl_pc_fail "$phase" "the index has unresolved merge conflicts"; return 2; }
  [ -f "$PLAN_ABS" ] && [ -r "$PLAN_ABS" ] \
    || { _vrl_pc_fail "$phase" "plan '$PLAN_REL' is no longer a readable regular file"; return 2; }
  # Re-resolve as validate_plan_path does (cd -P of the directory + basename, no symlinked
  # plan file): it must still be the accepted canonical path, hence inside the worktree.
  cur=$(cd -P "$(dirname "$PLAN_ABS")" 2>/dev/null && pwd -P) || cur=""
  if [ -L "$PLAN_ABS" ] || [ -z "$cur" ] || [ "$cur/$(basename "$PLAN_ABS")" != "$PLAN_ABS" ]; then
    _vrl_pc_fail "$phase" "plan '$PLAN_REL' no longer resolves to the accepted path"; return 2
  fi
  # 2. Test commands: Full suite byte-identical; Feature set superset (revise) or equal.
  save_f="$FEATURE_CMDS_FILE"
  save_full="$FULL_CMD"
  if ! extract_test_commands "$PLAN_ABS"; then
    FEATURE_CMDS_FILE="$save_f"; FULL_CMD="$save_full"
    _vrl_pc_fail commands "the plan's test commands are no longer valid"; return 2
  fi
  nf="$FEATURE_CMDS_FILE"
  nfull="$FULL_CMD"
  FEATURE_CMDS_FILE="$save_f"
  FULL_CMD="$save_full"
  if [ "$nfull" != "$FULL_CMD" ]; then
    rm -f "$nf"
    _vrl_pc_fail commands "the Full suite command changed"; return 2
  fi
  # Fail closed: without a readable accepted set there is nothing to compare to.
  if [ -z "${ACCEPTED_FEATURE_FILE:-}" ] || [ ! -f "$ACCEPTED_FEATURE_FILE" ] \
    || [ ! -r "$ACCEPTED_FEATURE_FILE" ]; then
    rm -f "$nf"
    _vrl_pc_fail commands "the accepted Feature command set is missing or unreadable"; return 2
  fi
  if [ "$kind" = revise ]; then
    missing=$(grep -vxF -f "$nf" "$ACCEPTED_FEATURE_FILE" 2>/dev/null)
    rc=$?
    if [ "$rc" -ge 2 ]; then
      rm -f "$nf"
      _vrl_pc_fail commands "cannot compare the Feature commands with the accepted set"; return 2
    fi
    if [ -n "$missing" ]; then
      rm -f "$nf"
      # Name the accepted command(s) no longer present, one line, capped, so the
      # stop reason says what changed (a segment edited in place shows up here).
      missing=$(printf '%s\n' "$missing" | tr '\n' '|' | sed 's/|$//; s/|/ | /g' | cut -c1-300)
      _vrl_pc_fail commands "revise removed or replaced an accepted Feature command (missing: $missing); add new commands as separate backtick segments and never edit an existing one"; return 2
    fi
  elif [ "$(LC_ALL=C sort -u "$nf")" != "$(LC_ALL=C sort -u "$ACCEPTED_FEATURE_FILE" 2>/dev/null)" ]; then
    rm -f "$nf"
    _vrl_pc_fail commands "the Feature test commands changed during $kind"; return 2
  fi
  # 3. After verify: the manifest is unchanged except for git add -N registrations.
  if [ "$kind" = verify ]; then
    if [ -z "${PRE_CHILD_MANIFEST:-}" ] || [ ! -f "$PRE_CHILD_MANIFEST" ]; then
      rm -f "$nf"
      _vrl_pc_fail verify "no manifest was recorded before verify"; return 2
    fi
    post="${TMP_DIR:-${TMPDIR:-/tmp}}/post-verify.manifest"
    VERIFIED_MANIFEST=""
    if ! write_manifest "$post"; then
      rm -f "$nf"
      _vrl_pc_fail fingerprint "cannot fingerprint the repository after verify"; return 2
    fi
    if ! manifest_verify_transition "$PRE_CHILD_MANIFEST" "$post"; then
      rm -f "$nf" "$post"
      _vrl_pc_fail verify "verify modified the implementation"; return 2
    fi
    # Retain the accepted post-verify manifest: the final test gate must start from it.
    VERIFIED_MANIFEST="$post"
  fi
  # 4. The report is still safe, the same file, and ignored.
  if ! report_path_check; then
    rm -f "$nf"
    _vrl_pc_fail report "report destination unsafe"; return 2
  fi
  if [ "$kind" = revise ]; then
    if ! cp "$nf" "$ACCEPTED_FEATURE_FILE" 2>/dev/null; then
      rm -f "$nf"
      _vrl_pc_fail commands "cannot record the accepted Feature commands"; return 2
    fi
  fi
  rm -f "$nf"
  return 0
}

# gen_uuid: print a lowercase v4 UUID. Sources, in order: uuidgen, the kernel's
# $SDD_LOOP_UUID_PROC (default /proc/sys/kernel/random/uuid), 16 bytes of
# /dev/urandom via od with the v4 version and variant bits set. Returns 2 when
# none yields a valid UUID.
_vrl_uuid_ok() {
  case "$1" in
    ????????-????-????-????-????????????) ;;
    *) return 1 ;;
  esac
  case "$1" in
    *[!0-9a-f-]*) return 1 ;;
  esac
  return 0
}

gen_uuid() {
  local u b v8
  u=$(uuidgen 2>/dev/null | tr 'A-F' 'a-f' | tr -d '\n')
  if _vrl_uuid_ok "$u"; then printf '%s\n' "$u"; return 0; fi
  u=$({ tr 'A-F' 'a-f' < "${SDD_LOOP_UUID_PROC:-/proc/sys/kernel/random/uuid}"; } 2>/dev/null | tr -d '\n')
  if _vrl_uuid_ok "$u"; then printf '%s\n' "$u"; return 0; fi
  b=$(od -An -v -N16 -tx1 /dev/urandom 2>/dev/null | tr -d ' \n')
  case "$b" in
    [0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f][0-9a-f]) ;;
    *) _vrl_err "cannot generate a session id (no uuidgen, /proc uuid or od)"; return 2 ;;
  esac
  # byte 6 (chars 13-14): high nibble 4; byte 8 (chars 17-18): high bits 10.
  v8=$(printf '%x' $(( (0x${b:16:2} & 0x3f) | 0x80 )))
  u="${b:0:8}-${b:8:4}-4${b:13:3}-${v8}${b:18:2}-${b:20:12}"
  printf '%s\n' "$u"
  return 0
}

# _vrl_count_ok <s>: 0 when <s> is a 1-4 digit decimal without leading zeros
# (checked as a string, before any arithmetic).
_vrl_count_ok() {
  case "$1" in
    ""|*[!0-9]*) return 1 ;;
    0) return 0 ;;
    0*) return 1 ;;
  esac
  [ "${#1}" -le 4 ]
}

# _vrl_blank <s>: 0 when <s> is empty or only whitespace.
_vrl_blank() {
  case "$1" in
    *[![:space:]]*) return 1 ;;
  esac
  return 0
}

# _vrl_key_ok <key>: 0 when every byte outside [A-Za-z0-9._/-] is a %XX escape.
_vrl_key_ok() {
  local LC_ALL=C rest
  [ -n "$1" ] || return 1
  rest=$(printf '%s' "$1" | LC_ALL=C sed -e 's/%[0-9A-Fa-f][0-9A-Fa-f]//g')
  case "$rest" in
    *[!A-Za-z0-9._/-]*) return 1 ;;
  esac
  return 0
}

# key_decode <key>: write the percent-decoded bytes of <key> to stdout.
key_decode() {
  local LC_ALL=C rest="$1" hex pre
  while :; do
    case "$rest" in
      *%[0-9A-Fa-f][0-9A-Fa-f]*) ;;
      *) break ;;
    esac
    pre=${rest%%%[0-9A-Fa-f][0-9A-Fa-f]*}
    printf '%s' "$pre"
    hex=${rest:${#pre}+1:2}
    printf "\\x$hex"
    rest=${rest:${#pre}+3}
  done
  printf '%s' "$rest"
}

# validate_verify_response <stdout_file> <issues_out>: spec step 2. Sets
# V_VERDICT (PASS|REVISE|ERROR), V_REASON, V_BASE_NAME, V_BASE_COMMIT and writes
# "n TYPE KEY title" lines (KEY still encoded) to <issues_out>. Returns 0, or 2
# on any protocol violation with the reason on stderr.
validate_verify_response() {
  local LC_ALL=C
  local out="$1" issues="$2" line rest word r2 n expect=1 nbase=0 nverd=0
  local last="" verdict_line="" type key title ok
  V_VERDICT=""; V_REASON=""; V_BASE_NAME=""; V_BASE_COMMIT=""
  : > "$issues" || { _vrl_err "cannot write $issues"; return 2; }
  [ -f "$out" ] || { _vrl_err "protocol error: verify response missing"; return 2; }
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    _vrl_blank "$line" || last=$line
    case "$line" in
      SDD-LOOP-*) ;;
      *) continue ;;
    esac
    case "$line" in
      "SDD-LOOP-BASE: "*)
        rest=${line#SDD-LOOP-BASE: }
        case "$rest" in
          *" "*) ;;
          *) _vrl_err "protocol error: malformed SDD-LOOP-BASE line"; return 2 ;;
        esac
        word=${rest%% *}; r2=${rest#* }
        case "$r2" in
          ""|*" "*) _vrl_err "protocol error: malformed SDD-LOOP-BASE line"; return 2 ;;
        esac
        if [ "$nbase" -ne 0 ] || [ "$expect" -ne 1 ]; then
          _vrl_err "protocol error: SDD-LOOP-BASE must appear exactly once, before the issues"
          return 2
        fi
        if [ "$word" != "${BASE_NAME:-}" ] || [ "$r2" != "${BASE_COMMIT:-}" ]; then
          _vrl_err "protocol error: SDD-LOOP-BASE '$word $r2' does not match the pinned base '${BASE_NAME:-} ${BASE_COMMIT:-}'"
          return 2
        fi
        nbase=1; V_BASE_NAME=$word; V_BASE_COMMIT=$r2
        ;;
      "SDD-LOOP-ISSUE: "*)
        rest=${line#SDD-LOOP-ISSUE: }
        ok=1
        case "$rest" in *" "*) ;; *) ok=0 ;; esac
        if [ "$ok" = 1 ]; then
          n=${rest%% *}; rest=${rest#* }
          case "$rest" in *" "*) ;; *) ok=0 ;; esac
        fi
        if [ "$ok" = 1 ]; then
          type=${rest%% *}; rest=${rest#* }
          case "$rest" in *" "*) key=${rest%% *}; title=${rest#* } ;; *) key=$rest; title="" ;; esac
          _vrl_count_ok "$n" || ok=0
          [ "$n" = "$expect" ] || ok=0
          case "$type" in PLAN|DOD|P0|P1|P2|P3) ;; *) ok=0 ;; esac
          _vrl_key_ok "$key" || ok=0
          ! _vrl_blank "$title" || ok=0
        fi
        if [ "$ok" != 1 ]; then
          _vrl_err "protocol error: malformed or out-of-order SDD-LOOP-ISSUE line (expected ordinal $expect): $(printf '%s' "$line" | tr -d '\000-\037\177' | head -c 200)"
          return 2
        fi
        printf '%s %s %s %s\n' "$n" "$type" "$key" "$title" >> "$issues" \
          || { _vrl_err "cannot write $issues"; return 2; }
        expect=$((expect + 1))
        ;;
      "SDD-LOOP-VERDICT: "*)
        nverd=$((nverd + 1))
        verdict_line=$line
        rest=${line#SDD-LOOP-VERDICT: }
        word=${rest%% *}
        case "$rest" in *" "*) r2=${rest#* } ;; *) r2="" ;; esac
        case "$word" in
          PASS|REVISE|ERROR) V_VERDICT=$word; V_REASON=$r2 ;;
          *) _vrl_err "protocol error: unknown verdict '$word'"; return 2 ;;
        esac
        ;;
      *)
        _vrl_err "protocol error: unexpected or malformed SDD-LOOP line in the verify response"
        return 2
        ;;
    esac
  done < "$out"
  if [ "$nverd" -ne 1 ]; then
    _vrl_err "protocol error: SDD-LOOP-VERDICT must appear exactly once (found $nverd)"
    return 2
  fi
  if [ "$last" != "$verdict_line" ]; then
    _vrl_err "protocol error: SDD-LOOP-VERDICT must be the last non-empty line"
    return 2
  fi
  if [ "$nbase" -eq 0 ] && [ "$V_VERDICT" != ERROR ]; then
    _vrl_err "protocol error: SDD-LOOP-BASE is missing"
    return 2
  fi
  return 0
}

# decide_blocking <issues_file>: spec step 3, using V_VERDICT. Sets BLOCKING_FILE
# (<issues_file>.blocking: the PLAN/DOD/P0/P1/P2 lines). A PASS with blocking
# issues, or a REVISE with no issue lines at all, returns 2.
decide_blocking() {
  local f="$1" line n type rest total=0 blocking=0
  BLOCKING_FILE="$f.blocking"
  : > "$BLOCKING_FILE" || { _vrl_err "cannot write $BLOCKING_FILE"; return 2; }
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    total=$((total + 1))
    n=${line%% *}; rest=${line#* }; type=${rest%% *}
    case "$type" in
      PLAN|DOD|P0|P1|P2) blocking=$((blocking + 1))
        printf '%s\n' "$line" >> "$BLOCKING_FILE" || { _vrl_err "cannot write $BLOCKING_FILE"; return 2; } ;;
    esac
  done < "$f"
  if [ "${V_VERDICT:-}" = PASS ] && [ "$blocking" -gt 0 ]; then
    _vrl_err "protocol error: verdict PASS with $blocking blocking issue(s)"
    return 2
  fi
  if [ "${V_VERDICT:-}" = REVISE ] && [ "$total" -eq 0 ]; then
    _vrl_err "protocol error: verdict REVISE without any issue line"
    return 2
  fi
  return 0
}

# blocking_key_set <issues_file>: print one sorted unique "TYPE KEY word..." line
# per blocking issue; the words are those of its title, so that two different
# findings in the same file stay different.
blocking_key_set() {
  local n type key title
  while read -r n type key title; do
    case "$type" in
      PLAN|DOD|P0|P1|P2) printf '%s %s\t%s\n' "$type" "$key" "$title" ;;
    esac
  done < "$1" | LC_ALL=C awk -F '\t' '
    BEGIN {
      split("an and are as at be by can for from in into is it its not of on or so that the then to when which with", s, " ")
      for (i in s) stop[s[i]] = 1
    }
    # Canonicalize: upper-case the hex digits of each valid %xx escape.
    {
      n = split($1, parts, "%")
      out = parts[1]
      for (i = 2; i <= n; i++) {
        p = parts[i]
        h = substr(p, 1, 2)
        if (h ~ /^[0-9A-Fa-f][0-9A-Fa-f]$/) p = toupper(h) substr(p, 3)
        out = out "%" p
      }
      m = split(tolower($2), w, /[^a-z0-9]+/)
      split("", seen)
      for (i = 1; i <= m; i++)
        if (length(w[i]) > 1 && !(w[i] in stop) && !(w[i] in seen)) {
          seen[w[i]] = 1
          out = out " " w[i]
        }
      print out
    }' | LC_ALL=C sort -u
}

# _vrl_same_findings <set_a> <set_b>: 0 when every line of each set has a line in
# the other with the same TYPE KEY and at least half of their title words in common
# (verify rewords a finding from one run to the next).
_vrl_same_findings() {
  LC_ALL=C awk '
    function similar(a, b,   x, y, na, nb, i, j, common) {
      na = split(a, x, " "); nb = split(b, y, " ")
      if (x[1] != y[1] || x[2] != y[2]) return 0
      for (i = 3; i <= na; i++)
        for (j = 3; j <= nb; j++)
          if (x[i] == y[j]) common++
      if (na == 2 && nb == 2) return 1
      return 2 * common >= (na - 2) + (nb - 2) - common
    }
    FNR == NR { A[++ca] = $0; next }
    { B[++cb] = $0 }
    END {
      for (i = 1; i <= ca; i++) {
        hit = 0
        for (j = 1; j <= cb; j++) if (similar(A[i], B[j])) { hit = 1; matched[j] = 1 }
        if (!hit) exit 1
      }
      for (j = 1; j <= cb; j++) if (!(j in matched)) exit 1
    }' "$1" "$2"
}

# repeat_of <set_file> <k>: compare <set_file> (iteration k's key set) with
# $TMP_DIR/keyset.<j> for j = k-1 down to 1; print the matching j (k-1 is a
# repeat, lower is an oscillation) or "none".
repeat_of() {
  local set="$1" k="$2" j
  j=$((k - 1))
  if [ -s "$set" ]; then
    while [ "$j" -ge 1 ]; do
      if [ -f "$TMP_DIR/keyset.$j" ] && _vrl_same_findings "$set" "$TMP_DIR/keyset.$j"; then
        printf '%s\n' "$j"
        return 0
      fi
      j=$((j - 1))
    done
  fi
  printf 'none\n'
}

# validate_revise_response <stdout_file> <blocking_file>: spec step 6. Sets
# R_FIXED, R_NOT_REAL, R_TOTAL, R_REASON, R_DISP_FILE (<stdout_file>.dispositions,
# "n FIXED|NOT_REAL reason" lines). Returns 0, or 2 on a protocol violation or
# "SDD-LOOP-REVISED: ERROR <reason>" (reason on stderr and in R_REASON).
validate_revise_response() {
  local LC_ALL=C
  local out="$1" blk="$2" line rest n kind reason allowed="" seen=" " nblk=0
  local ndisp=0 nfix=0 nnr=0 nrev=0 last="" revised_line="" f nr t extra a b
  R_FIXED=""; R_NOT_REAL=""; R_TOTAL=""; R_REASON=""
  R_DISP_FILE="$out.dispositions"
  : > "$R_DISP_FILE" || { _vrl_err "cannot write $R_DISP_FILE"; return 2; }
  while read -r a b; do
    [ -n "$a" ] || continue
    allowed="$allowed$a "
    nblk=$((nblk + 1))
  done < "$blk"
  allowed=" $allowed"
  [ -f "$out" ] || { _vrl_err "protocol error: revise response missing"; return 2; }
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    _vrl_blank "$line" || last=$line
    case "$line" in
      SDD-LOOP-*) ;;
      *) continue ;;
    esac
    case "$line" in
      "SDD-LOOP-DISPOSITION: "*)
        rest=${line#SDD-LOOP-DISPOSITION: }
        case "$rest" in
          *" "*) n=${rest%% *}; rest=${rest#* } ;;
          *) _vrl_err "protocol error: malformed SDD-LOOP-DISPOSITION line"; return 2 ;;
        esac
        case "$rest" in
          *" "*) kind=${rest%% *}; reason=${rest#* } ;;
          *) kind=$rest; reason="" ;;
        esac
        if ! _vrl_count_ok "$n" || { [ "$kind" != FIXED ] && [ "$kind" != NOT_REAL ]; } || _vrl_blank "$reason"; then
          _vrl_err "protocol error: malformed SDD-LOOP-DISPOSITION line"
          return 2
        fi
        case "$allowed" in
          *" $n "*) ;;
          *) _vrl_err "protocol error: disposition for ordinal $n, which is not a blocking issue"; return 2 ;;
        esac
        case "$seen" in
          *" $n "*) _vrl_err "protocol error: duplicate disposition for ordinal $n"; return 2 ;;
        esac
        seen="$seen$n "
        ndisp=$((ndisp + 1))
        if [ "$kind" = FIXED ]; then nfix=$((nfix + 1)); else nnr=$((nnr + 1)); fi
        printf '%s %s %s\n' "$n" "$kind" "$reason" >> "$R_DISP_FILE"
        ;;
      "SDD-LOOP-REVISED: "*)
        nrev=$((nrev + 1))
        revised_line=$line
        rest=${line#SDD-LOOP-REVISED: }
        case "$rest" in
          ERROR|"ERROR "*)
            case "$rest" in *" "*) R_REASON=${rest#* } ;; *) R_REASON="" ;; esac
            ;;
          *"  "*) _vrl_err "protocol error: malformed SDD-LOOP-REVISED line"; return 2 ;;
          *)
            f=""; nr=""; t=""; extra=""
            IFS=' ' read -r f nr t extra <<EOF2
$rest
EOF2
            if [ -n "$extra" ] || ! _vrl_count_ok "$f" || ! _vrl_count_ok "$nr" || ! _vrl_count_ok "$t"; then
              _vrl_err "protocol error: malformed SDD-LOOP-REVISED line"
              return 2
            fi
            R_FIXED=$f; R_NOT_REAL=$nr; R_TOTAL=$t
            ;;
        esac
        ;;
      *)
        _vrl_err "protocol error: unexpected or malformed SDD-LOOP line in the revise response"
        return 2
        ;;
    esac
  done < "$out"
  if [ "$nrev" -ne 1 ]; then
    _vrl_err "protocol error: SDD-LOOP-REVISED must appear exactly once (found $nrev)"
    return 2
  fi
  if [ "$last" != "$revised_line" ]; then
    _vrl_err "protocol error: SDD-LOOP-REVISED must be the last non-empty line"
    return 2
  fi
  case "$revised_line" in
    "SDD-LOOP-REVISED: ERROR"|"SDD-LOOP-REVISED: ERROR "*)
      _vrl_err "revise reported an error: ${R_REASON:-no reason given}"
      return 2
      ;;
  esac
  if [ "$ndisp" -ne "$nblk" ]; then
    _vrl_err "protocol error: $ndisp disposition(s) for $nblk blocking issue(s)"
    return 2
  fi
  if [ "$R_FIXED" != "$nfix" ] || [ "$R_NOT_REAL" != "$nnr" ] || [ "$R_TOTAL" != "$nblk" ]; then
    _vrl_err "protocol error: SDD-LOOP-REVISED counts '$R_FIXED $R_NOT_REAL $R_TOTAL' do not match the dispositions '$nfix $nnr $nblk'"
    return 2
  fi
  return 0
}

# ---- Iteration engine -----------------------------------------------------------

# _vrl_reason_from <errfile> <fallback>: copies <errfile> to stderr and prints its
# first line without the "error: " prefix, or <fallback> if it is empty.
_vrl_reason_from() {
  local r=""
  if [ -s "${1:-}" ]; then
    cat "$1" >&2
    r=$(head -n 1 "$1")
    r=${r#error: }
  fi
  printf '%s' "${r:-$2}"
}

# _vrl_split_issues <issues> <blocking-out> <p3-out>: "n TYPE KEY title" lines to
# the report's "TYPE<TAB>KEY<TAB>title" lists.
_vrl_split_issues() {
  local n t k title
  : > "$2" && : > "$3" || { _vrl_err "cannot write the issue lists"; return 2; }
  while read -r n t k title; do
    [ -n "$n" ] || continue
    case "$t" in
      P3) printf '%s\t%s\t%s\n' "$t" "$k" "$title" >> "$3" \
            || { _vrl_err "cannot write $3"; return 2; } ;;
      *) printf '%s\t%s\t%s\n' "$t" "$k" "$title" >> "$2" \
            || { _vrl_err "cannot write $2"; return 2; } ;;
    esac
  done < "$1"
  return 0
}

# _vrl_child_timeout <minutes>: seconds for run_child (minutes x _vrl_time_unit).
_vrl_child_timeout() {
  printf '%s' $((10#$1 * $(_vrl_time_unit)))
}

# _iter_report: writes this iteration's report section once (IT_* globals).
_iter_report() {
  [ -z "${IT_REPORTED:-}" ] || return 0
  IT_REPORTED=1
  report_iteration "$ITER" "$IT_SESSION" "$IT_RAW" "$IT_DECISION" "$IT_BLK" "$IT_P3" \
    "$IT_REVISE" "$IT_CHANGED" "$IT_TEST"
}

# _iter_stop <code> <reason> <phase> [child_rc] [stderr_file]: the iteration
# section first, then the one stop routine (never returns).
_iter_stop() {
  _iter_report
  [ "${1:-}" = 0 ] || printf 'stop (exit %s): %s\n' "${1:-}" "${2:-}" >&2
  finalize "$@"
}

# _iter_postconditions <verify|revise|runner>: on failure stop with exit 2.
_iter_postconditions() {
  check_postconditions "$1" || _iter_stop 2 "$POST_REASON" "$POST_PHASE"
}

# _iter_tests <label>: runs the plan's tests (runner through run_child under
# --test-timeout), then the runner postconditions. ERROR, inconsistent output or a
# timeout stop with exit 2; otherwise T_VERDICT is PASS or FAIL and IT_TEST is set.
_iter_tests() {
  SDD_LOOP_PHASE=tests
  run_tests_gate "$1"
  _iter_postconditions runner
  IT_TEST="$(grep '^VERDICT:' "$T_OUT_FILE" 2>/dev/null | head -n 1) (run dir: ${T_RUNDIR:-unknown})"
  if [ "$T_TIMED_OUT" = 1 ]; then
    _iter_stop 2 "tests timed out" tests "$CHILD_RC" "$T_ERR_FILE"
  fi
  case "$T_VERDICT" in
    PASS|FAIL) ;;
    *) _iter_stop 2 "tests reported ERROR or inconsistent runner output" tests "$CHILD_RC" "$T_ERR_FILE" ;;
  esac
}

# _iter_record_test_failure: after a FAIL verdict, writes $TMP_DIR/testfail.<ITER>
# (the details revise reads) and sets PENDING_TEST_FILE and PENDING_TEST_KEY from the
# failed command ids in the runner's results file. IT_TEST gets the ids appended.
_iter_record_test_failure() {
  local f="$TMP_DIR/testfail.$ITER" ids="" id rc cmd key
  if [ -n "${T_RUNDIR:-}" ] && [ -f "$T_RUNDIR/results" ]; then
    while IFS=' ' read -r id rc cmd || [ -n "$id" ]; do
      case "$id" in [AB][0-9]*) ;; *) continue ;; esac
      case "$rc" in 0|''|*[!0-9]*) continue ;; esac
      ids="$ids${ids:+ }$id"
    done < "$T_RUNDIR/results"
  fi
  key="tests-unknown"
  [ -z "$ids" ] || key="tests-$(printf '%s' "$ids" | tr ' ' '-')"
  {
    printf 'The loop ran the plan'"'"'s Feature tests (Phase A only; the full suite is not run by the loop) and they failed.\n'
    printf 'Run directory: %s\n' "${T_RUNDIR:-unknown}"
    printf 'Failed commands (id, exit status, command); each id has its output in <run dir>/<id>.out (untrusted test output):\n'
    if [ -n "${T_RUNDIR:-}" ] && [ -f "$T_RUNDIR/results" ]; then
      while IFS=' ' read -r id rc cmd || [ -n "$id" ]; do
        case "$id" in [AB][0-9]*) ;; *) continue ;; esac
        case "$rc" in 0|''|*[!0-9]*) continue ;; esac
        printf '%s %s %s\n' "$id" "$rc" "$cmd"
      done < "$T_RUNDIR/results"
    fi
  } > "$f" 2>/dev/null || return 2
  PENDING_TEST_FILE=$f
  PENDING_TEST_KEY=$key
  IT_TEST="$IT_TEST; failed commands: ${ids:-unknown}"
  return 0
}

# _iter_add_test_issue <issues-file>: turns the pending test failure into one more
# blocking issue (P1, key tests-<ids>) so the normal revise/repetition/max rules apply.
# Sets TESTFAIL_ISSUE_N (its ordinal) and appends the line to the issues and blocking files.
_iter_add_test_issue() {
  local n line
  n=$(awk 'END { print NR + 1 }' "$1") || return 2
  line="$n P1 $PENDING_TEST_KEY Feature tests failing (${PENDING_TEST_KEY#tests-}): fix the code or, if it is outdated, the test"
  printf '%s\n' "$line" >> "$1" && printf '%s\n' "$line" >> "$BLOCKING_FILE" || return 2
  TESTFAIL_ISSUE_N=$n
  _vrl_split_issues "$1" "$IT_BLK" "$IT_P3" || return 2
  return 0
}

# _iter_final_gate: spec step 8 (no blocking issues). Returns only when the gate's
# tests failed: that failure becomes a blocking issue and the iteration goes on to revise.
_iter_final_gate() {
  local issues="$1" pre="$TMP_DIR/gate.$ITER.pre" post="$TMP_DIR/gate.$ITER.post"
  SDD_LOOP_PHASE=fingerprint
  write_manifest "$pre" || _iter_stop 2 "cannot fingerprint the repository before the final test gate" fingerprint
  if [ -z "${VERIFIED_MANIFEST:-}" ] || [ ! -f "$VERIFIED_MANIFEST" ] || ! cmp -s "$VERIFIED_MANIFEST" "$pre"; then
    _iter_stop 2 "the repository changed between verify and the final test gate" fingerprint
  fi
  _iter_tests "gate-$ITER"
  SDD_LOOP_PHASE=fingerprint
  write_manifest "$post" || _iter_stop 2 "cannot fingerprint the repository after the final test gate" fingerprint
  if ! cmp -s "$pre" "$post"; then
    _iter_stop 2 "tests modified the repository" tests
  fi
  if [ "$T_VERDICT" = FAIL ]; then
    _iter_record_test_failure && _iter_add_test_issue "$issues" \
      || _iter_stop 2 "cannot record the test failure" tests
    GATE_FAILED=1
    return 0
  fi
  PENDING_TEST_FILE=""
  MANUAL_CHECKS_FILE="$TMP_DIR/manual-checks"
  extract_manual_checks "$PLAN_ABS" > "$MANUAL_CHECKS_FILE" 2>/dev/null || : > "$MANUAL_CHECKS_FILE"
  if [ -s "$LOOP_DISMISSED_FILE" ]; then
    _iter_report
    report_write "- Issues dismissed by investigation during this run (check them before merging):
$(_report_list "$LOOP_DISMISSED_FILE")"
    _iter_stop 0 "PASS with dismissed issues: no confirmed blocking issues and the Feature tests pass (the full suite is left to sdd:finalize)" tests
  fi
  _iter_stop 0 "no blocking issues and the Feature tests pass (the full suite is left to sdd:finalize)" tests
}

# _iter_fixed <issues> <dispositions> <out>: appends one "TYPE KEY title" line per FIXED
# issue (the issue-log "FIXED" bullets).
_iter_fixed() {
  local n kind reason it t k title
  while read -r n kind reason; do
    [ "$kind" = FIXED ] || continue
    it=$(VRL_N="$n" awk '$1 == ENVIRON["VRL_N"]' "$1" | head -n 1)
    read -r _ t k title <<EOF_X
$it
EOF_X
    printf '%s %s %s\n' "$t" "$k" "$title" >> "$3"
  done < "$2"
}

# _iter_dismissed <issues> <dispositions> <out>: one line per NOT_REAL issue,
# "TYPE KEY title: reason".
_iter_dismissed() {
  local n kind reason it t k title
  : > "$3" || return 2
  while read -r n kind reason; do
    [ "$kind" = NOT_REAL ] || continue
    it=$(VRL_N="$n" awk '$1 == ENVIRON["VRL_N"]' "$1" | head -n 1)
    read -r _ t k title <<EOF_D
$it
EOF_D
    printf '%s %s %s: %s\n' "$t" "$k" "$title" "$reason" >> "$3"
  done < "$2"
}

# Every claude call must be a single turn: `--output-format text` prints the
# result of every turn, so a wakeup or a background task's notification would add
# a second marker block and break the parser.
_VRL_CLAUDE=(env CLAUDE_CODE_DISABLE_BACKGROUND_TASKS=1 CLAUDE_CODE_DISABLE_CRON=1
  claude --disallowedTools ScheduleWakeup,CronCreate,Monitor)

# iteration <k>: spec "One iteration k", steps 1-8. Returns 0 to go on with
# iteration k+1; every stop goes through finalize and does not return.
iteration() {
  local k="$1" d="$TMP_DIR" uuid vout verr issues errf j pre post prehead rout rerr rprompt vprompt
  TESTFAIL_ISSUE_N=""; GATE_FAILED=""
  IT_SESSION=""; IT_RAW="n/a"; IT_DECISION="n/a"
  IT_BLK="$d/iter.$k.blocking.tsv"; IT_P3="$d/iter.$k.p3.tsv"
  IT_REVISE="n/a"; IT_CHANGED="$d/iter.$k.changed"; IT_TEST="n/a"
  # Opened last, so an interruption never reports this iteration with stale values.
  IT_REPORTED=""
  LOOP_FIXED_FILE="$d/fixed.lst"
  [ -e "$LOOP_FIXED_FILE" ] || : > "$LOOP_FIXED_FILE"
  LOOP_DISMISSED_FILE="$d/dismissed.lst"
  [ -e "$LOOP_DISMISSED_FILE" ] || : > "$LOOP_DISMISSED_FILE"
  : > "$IT_BLK"; : > "$IT_P3"; : > "$IT_CHANGED"
  errf="$d/iter.$k.validate.err"
  # 1. Verify.
  SDD_LOOP_PHASE=verify
  uuid=$(gen_uuid 2>"$errf") || _iter_stop 2 "$(_vrl_reason_from "$errf" "cannot generate a session id")" verify
  IT_SESSION=$uuid
  PRE_CHILD_MANIFEST="$d/verify.$k.pre"
  SDD_LOOP_PHASE=fingerprint
  write_manifest "$PRE_CHILD_MANIFEST" || _iter_stop 2 "cannot fingerprint the repository before verify" fingerprint
  SDD_LOOP_PHASE=verify
  vout="$d/verify.$k.out"; verr="$d/verify.$k.err"
  vprompt="/sdd:verify $PLAN_REL --loop"
  # After the second opinion was asked for, every verify gets the dismissed list.
  if [ -n "${SECOND_OPINION:-}" ]; then
    case "$LOOP_DISMISSED_FILE" in
      *"'"*|*$'\n'*) _iter_stop 2 "the dismissed list path contains a quote or newline" verify ;;
    esac
    vprompt="$vprompt --dismissed '$LOOP_DISMISSED_FILE'"
  fi
  run_child "$(_vrl_child_timeout "$TIMEOUT_MIN")" "$vout" "$verr" \
    "${_VRL_CLAUDE[@]}" -p --session-id "$uuid" --plugin-dir "$PLUGIN_DIR" \
    --permission-mode bypassPermissions --output-format text "$vprompt" \
    || _iter_stop 2 "cannot start the verify call" verify
  _iter_postconditions verify
  if [ "$CHILD_TIMED_OUT" = 1 ]; then
    _iter_stop 2 "verify timed out" verify "$CHILD_RC" "$verr"
  fi
  if [ "$CHILD_RC" != 0 ]; then
    _iter_stop 2 "verify exited with status $CHILD_RC" verify "$CHILD_RC" "$verr"
  fi
  # 2. Validate the response.
  issues="$d/verify.$k.issues"
  if ! validate_verify_response "$vout" "$issues" 2>"$errf"; then
    _iter_stop 2 "$(_vrl_reason_from "$errf" "protocol error in the verify response")" verify
  fi
  IT_RAW="$V_VERDICT${V_REASON:+ $V_REASON}"
  if [ "$V_VERDICT" = ERROR ]; then
    _iter_stop 2 "verify reported an error: ${V_REASON:-no reason given}" verify
  fi
  # 3. Decide.
  if ! decide_blocking "$issues" 2>"$errf"; then
    _iter_stop 2 "$(_vrl_reason_from "$errf" "protocol error in the verify response")" verify
  fi
  # The tree has now been judged by a consistent verify: no unverified revise is pending.
  UNVERIFIED_REVISE_K=""
  UNVERIFIED_CHANGED_FILE=""
  # A test failure left by the previous revise is a blocking issue of this iteration.
  if [ -n "${PENDING_TEST_FILE:-}" ]; then
    _iter_add_test_issue "$issues" || _iter_stop 2 "cannot record the test failure" tests
  fi
  _vrl_split_issues "$issues" "$IT_BLK" "$IT_P3" || _iter_stop 2 "cannot write the issue lists" verify
  if [ ! -s "$BLOCKING_FILE" ]; then
    IT_DECISION="no blocking issues: final test gate"
    _iter_final_gate "$issues"
  fi
  # 4. Repetition.
  blocking_key_set "$issues" > "$KEYSETS_DIR/keyset.$k" || _iter_stop 2 "cannot record the blocking key set" verify
  j=$(repeat_of "$KEYSETS_DIR/keyset.$k" "$k")
  if [ "$j" != none ]; then
    IT_DECISION="blocking issues: stop (repetition)"
    _iter_stop 1 "suspected repetition (same blocking findings as iteration $j)" verify
  fi
  # 5. Max.
  if [ "$k" -ge "$MAX_ITER" ]; then
    IT_DECISION="blocking issues: stop (max iterations)"
    _iter_stop 1 "max iterations" verify
  fi
  # 6. Revise.
  if [ -n "$GATE_FAILED" ]; then
    IT_DECISION="no blocking issues, final test gate failed: revise"
  else
    IT_DECISION="blocking issues: revise"
  fi
  rprompt="/sdd:revise --loop"
  if [ -n "$TESTFAIL_ISSUE_N" ]; then
    case "$PENDING_TEST_FILE" in
      *"'"*|*$'\n'*) _iter_stop 2 "the test failure file path contains a quote or newline" tests ;;
    esac
    rprompt="/sdd:revise --loop --tests $TESTFAIL_ISSUE_N '$PENDING_TEST_FILE'"
  fi
  pre="$d/revise.$k.pre"; post="$d/revise.$k.post"
  SDD_LOOP_PHASE=fingerprint
  write_manifest "$pre" || _iter_stop 2 "cannot fingerprint the repository before revise" fingerprint
  prehead=$(git rev-parse --verify -q HEAD 2>/dev/null)
  REVISE_PRE_MANIFEST=$pre
  REVISE_PREHEAD=$prehead
  SDD_LOOP_PHASE=revise
  UNVERIFIED_REVISE_K=$k
  UNVERIFIED_CHANGED_FILE=""
  rout="$d/revise.$k.out"; rerr="$d/revise.$k.err"
  run_child "$(_vrl_child_timeout "$TIMEOUT_MIN")" "$rout" "$rerr" \
    "${_VRL_CLAUDE[@]}" -p --resume "$uuid" --plugin-dir "$PLUGIN_DIR" \
    --permission-mode bypassPermissions --output-format text "$rprompt" \
    || _iter_stop 2 "cannot start the revise call" revise
  # Changed paths, while they can still be computed (also for the stop record).
  if write_manifest "$post" 2>/dev/null; then
    manifest_changed_paths "$pre" "$post" "$prehead" | _vrl_paths_to_lines > "$IT_CHANGED"
    UNVERIFIED_CHANGED_FILE=$IT_CHANGED
  else
    rm -f "$post"
  fi
  _iter_postconditions revise
  if [ "$CHILD_TIMED_OUT" = 1 ]; then
    _iter_stop 2 "revise timed out" revise "$CHILD_RC" "$rerr"
  fi
  if [ "$CHILD_RC" != 0 ]; then
    _iter_stop 2 "revise exited with status $CHILD_RC" revise "$CHILD_RC" "$rerr"
  fi
  if ! validate_revise_response "$rout" "$BLOCKING_FILE" 2>"$errf"; then
    if [ -n "${R_REASON:-}" ]; then
      _vrl_reason_from "$errf" "" >/dev/null
      _iter_stop 2 "revise reported an error: $R_REASON" revise
    fi
    _iter_stop 2 "$(_vrl_reason_from "$errf" "protocol error in the revise response")" revise
  fi
  IT_REVISE="fixed $R_FIXED / not real $R_NOT_REAL / total $R_TOTAL"
  LOOP_REVISE_RAN=1
  _iter_fixed "$issues" "$R_DISP_FILE" "$LOOP_FIXED_FILE" || _iter_stop 2 "cannot record the fixed issues" revise
  { _iter_dismissed "$issues" "$R_DISP_FILE" "$d/iter.$k.dismissed" \
    && cat "$d/iter.$k.dismissed" >> "$LOOP_DISMISSED_FILE"; } || _iter_stop 2 "cannot list the dismissed issues" revise
  [ -f "$post" ] || _iter_stop 2 "cannot fingerprint the repository after revise" fingerprint
  # 7. Outcomes.
  if [ "$R_FIXED" = 0 ]; then
    # Without changes there is nothing unverified to point at.
    [ -s "$IT_CHANGED" ] || UNVERIFIED_REVISE_K=""
    _iter_report
    report_write "- Issues dismissed by investigation, pending developer decision:
$(_report_list "$d/iter.$k.dismissed")"
    # One second opinion per run: the next verify judges the dismissals. A dismissed
    # test failure is not eligible, because the failing test would still block the gate.
    if [ -n "${SECOND_OPINION:-}" ] || [ -n "$TESTFAIL_ISSUE_N" ]; then
      _iter_stop 1 "no confirmed defects" revise
    fi
    SECOND_OPINION=1
    report_write "- Next: a second-opinion verify judges the dismissed issues."
    return 0
  fi
  if cmp -s "$pre" "$post"; then
    UNVERIFIED_REVISE_K=""
    _iter_stop 1 "no progress" revise
  fi
  _iter_tests "revise-$k"
  if [ "$T_VERDICT" = FAIL ]; then
    # Not a stop: the failure is fed to the next iteration (verify, then revise with
    # the failure as a blocking issue); --max and the repetition guard bound it.
    _iter_record_test_failure || _iter_stop 2 "cannot record the test failure" tests
  else
    PENDING_TEST_FILE=""
  fi
  _iter_report
  return 0
}

# resolve_tmpdir: make TMPDIR absolute before any mktemp or cd (R25), the way
# run-tests.sh does. Exports the resolved path. Returns 0, or 2 with the reason
# on stderr and nothing on stdout.
resolve_tmpdir() {
  local raw abs
  raw="${TMPDIR:-/tmp}"
  case "$raw" in
    *$'\n'*) _vrl_err "TMPDIR contains a newline"; return 2 ;;
  esac
  # The trailing marker keeps a resolved path ending in a newline intact.
  abs=$(CDPATH= cd -- "$raw" 2>/dev/null && pwd -P && printf x) \
    || { _vrl_err "TMPDIR is not an accessible directory"; return 2; }
  abs="${abs%x}"
  abs="${abs%$'\n'}"
  case "$abs" in
    *$'\n'*) _vrl_err "TMPDIR contains a newline"; return 2 ;;
  esac
  export TMPDIR="$abs"
}

main() {
  local rc
  case "${1:-}" in
    --help)
      usage
      return 0
      ;;
  esac
  ISSUE_LOG_TMP=""
  TMP_DIR=""
  SDD_LOOP_PHASE=preflight
  parse_args "$@" || return 2
  validate_plan_path "$PLAN_ARG" || return 2
  resolve_tmpdir || return 2
  check_repo_state || return 2
  check_tools || { rm -f "$DIRTY_FILE"; return 2; }
  check_submodules_clean || { rm -f "$DIRTY_FILE"; return 2; }
  extract_test_commands "$PLAN_ABS" || { rm -f "$DIRTY_FILE"; return 2; }
  SDD_LOOP_PHASE=lock
  acquire_lock "$PLAN_ABS" || { rm -f "$DIRTY_FILE" "$FEATURE_CMDS_FILE"; return 2; }
  # Spec: SDD-LOOP-EXIT only "from then on" (after SDD-LOOP-RUN); a signal before
  # it still cleans up and exits 143/130, with stdout empty.
  SDD_LOOP_PRE_RUN=1
  install_traps
  init_run_id
  SDD_LOOP_PHASE=preflight
  # Until SDD-LOOP-RUN is printed, a failure leaves stdout empty: no EXIT line.
  rc=0
  setup_tmp || rc=2
  if [ "$rc" = 0 ]; then
    { mv "$DIRTY_FILE" "$TMP_DIR/dirty" && DIRTY_FILE="$TMP_DIR/dirty" \
      && mv "$FEATURE_CMDS_FILE" "$TMP_DIR/feature-initial" && FEATURE_CMDS_FILE="$TMP_DIR/feature-initial" \
      && ACCEPTED_FEATURE_FILE="$TMP_DIR/accepted" && cp "$FEATURE_CMDS_FILE" "$ACCEPTED_FEATURE_FILE"; } \
      || { _vrl_err "cannot set up the private temp dir"; rc=2; }
  fi
  if [ "$rc" = 0 ]; then
    set_report_path "$PLAN_ABS"
    report_path_check || rc=2
  fi
  if [ "$rc" = 0 ]; then
    PLUGIN_DIR=$(cd "$SDD_LOOP_SCRIPT_DIR/.." && pwd -P) \
      || { _vrl_err "cannot resolve the plugin dir"; rc=2; }
  fi
  if [ "$rc" != 0 ]; then
    trap - EXIT TERM INT
    rm -f "$DIRTY_FILE" "$FEATURE_CMDS_FILE"
    cleanup_resources
    return 2
  fi
  KEYSETS_DIR=$TMP_DIR
  emit_run
  report_run_header
  unset CLAUDECODE
  ITER=0
  PENDING_TEST_FILE=""
  SECOND_OPINION=""
  while :; do
    ITER=$((ITER + 1))
    iteration "$ITER"
  done
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  main "$@"
  exit $?
fi
