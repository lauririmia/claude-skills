# Intent: verify-revise-loop
Confirmed: 2026-12-22

## Outcome
A bash script in the sdd plugin that runs the verify → revise loop unattended: every verify runs in a fresh `claude -p` process (clean context, equivalent to `/clear`), and every revise continues that verify's session (`claude -p --resume <session_id>`), so revise sees the REVISE findings exactly as in today's manual flow. Plus a thin skill in the spec-driven-development plugin that starts the script in the background in the current session and reports a summary when it ends. The script stays runnable directly from a terminal (e.g. overnight).

## User
The developer who runs the sdd pipeline on any project, including unattended overnight runs.

## Why Now
The manual cycle `/clear` → `/sdd:verify` → `/sdd:revise` repeats many times per feature and needs the developer present at every iteration.

## Success Criteria
The loop stops on its own and leaves a report:
- Success: verify returns PASS, or REVISE where every remaining issue is a Codex P3 finding (fixed rule, not configurable). Any plan-compliance issue, unchecked DoD item, or Codex P0–P2 finding blocks and triggers another revise.
- Stop conditions: max iterations (default 10, `--max N`); no progress (revise changes nothing); the same blocking issues on two consecutive iterations; environment error (Codex unavailable, non-zero `claude` exit, tests failing after revise); per-call `claude -p` timeout (default 30 min, configurable; exceeding it stops the loop).
- Report: `<PLAN file name>-VERIFY.md` (e.g. `01-test-runner-script-3-PLAN-VERIFY.md`, `...-PLAN-2-VERIFY.md`) in the root of the verified project's repo, uncommitted; appended, one section per run with date/time; per iteration: verdict, blocking issues, what revise fixed; plus the stop reason. The script adds the pattern `*-VERIFY.md` to `.git/info/exclude` if missing, so verify's `git add -N` never picks the report up.

## Constraints
- verify/revise change only through a "loop mode" the script enables explicitly (machine-readable verdict line, verify Step 7 skipped, revise asks no questions); manual `/sdd:verify` and `/sdd:revise` behave exactly as today.
- Every `claude -p` call gets `--permission-mode bypassPermissions` explicitly.
- Preconditions: refuse on `main`/`master`, if the PLAN file does not exist, or if `claude`/`codex` are not on PATH. A dirty working tree does not block the start.
- Bash 3.2-compatible, Linux and macOS.
- The thin skill is named `refine`: invoked as `/sdd:refine <plan> [--max N]`.
- When the implementation is done, the sdd plugin version goes to `1.10.0` (from 1.9.20).

## Out of Scope
Automatic merge, push or `sdd:finalize` (finalize stays manual); Telegram notifications; full per-call logs; a dedicated stdout summary from the script; any change to the manual behavior of verify/revise.
