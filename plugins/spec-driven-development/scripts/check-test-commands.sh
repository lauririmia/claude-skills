#!/usr/bin/env bash
# check-test-commands.sh - check a plan's `## Test Commands` section with the same
# rules as verify-revise-loop.sh, so a plan that sdd:refine would reject is caught
# when it is written or implemented.
#
# Usage: check-test-commands.sh <plan.md>
# Exit 0: valid. Exit 2: invalid or unreadable, with the reason on stderr.
# Bash 3.2-compatible; works on Linux and macOS.

unset CDPATH

[ "$#" -eq 1 ] || { echo "error: usage: check-test-commands.sh <plan.md>" >&2; exit 2; }
# The loop script is sourceable: its main runs only when it is executed.
. "$(dirname "${BASH_SOURCE[0]}")/verify-revise-loop.sh" || exit 2
extract_test_commands "$1" || exit 2
rm -f "$FEATURE_CMDS_FILE"
echo "test commands: OK"
