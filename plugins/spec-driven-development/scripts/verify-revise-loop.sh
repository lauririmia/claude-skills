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
