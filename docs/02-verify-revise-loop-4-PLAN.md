# verify-revise-loop Implementation Plan

**For agentic workers:** Use superpowers:subagent-driven-development to implement this plan task-by-task. Each task must follow superpowers:test-driven-development.

**Goal:** Add `verify-revise-loop.sh`, loop mode in `verify`/`revise`, the `refine` skill and a tightened `plan` contract to the sdd plugin, so verify → revise runs unattended until a clear outcome.

**Architecture:** One Bash 3.2 script made of small sourceable functions (argument parsing, preconditions, lock, report, test-command extraction, manifest, child wrapper, protocol validation, issue-log transform) driven by one state machine; every child call goes through one wrapper and every stop through one finalization routine. Skills only emit line markers (`SDD-LOOP-*`); the script is the sole authority on outcomes. Tests use fake `claude`/`codex` on `PATH`.

**Tech Stack:** Bash 3.2 (Linux + macOS), git, plain-bash tests with `test_helpers.sh`, Markdown skills.

**Spec:** `docs/02-verify-revise-loop-2-SPEC.md` (reviewed in `docs/02-verify-revise-loop-3-SPEC-REVIEW.md`). Executors read both.

## Test Commands

- **Feature tests:** `bash -n plugins/spec-driven-development/scripts/verify-revise-loop.sh`, `bash plugins/spec-driven-development/scripts/tests/verify-revise-loop.test.sh`, `bash plugins/spec-driven-development/scripts/tests/skill-text.test.sh`, `grep -q '"version": "1.10.0"' plugins/spec-driven-development/.claude-plugin/plugin.json`
- **Full suite:** `for t in plugins/*/scripts/tests/test_*.sh plugins/*/scripts/tests/*.test.sh; do case "$t" in */test_helpers.sh) continue;; esac; [ -f "$t" ] || continue; bash "$t" || exit 1; done`

## Manual verification

- Task 1 gate results (real `claude`, real network) are recorded in the "Feasibility gate results" section of this plan; if any of (a)–(d) failed, stop and reopen the spec.
- After Task 17, on Linux and on macOS (Bash 3.2): run the script from a terminal on a scratch repo with a deliberately flawed tiny plan under `tmux`; confirm `SDD-LOOP-RUN`/`SDD-LOOP-EXIT` lines, report file, and that `kill -TERM` writes `### Stop: interrupted`.
- In a real Claude Code session run `/sdd:refine <plan> --max 2` and confirm the start line, the free session, and the final 3–5 line summary.

## Global Constraints

- Bash 3.2-compatible, Linux and macOS: no `mapfile`, associative arrays, `${v,,}`, `|&`, `sort -z`, `sha*sum`; try GNU `stat -c` before BSD `stat -f`.
- Files in the repo are English; skill dialogue with the user is Romanian (like the other sdd skills).
- Every `claude` call: `claude -p ... --plugin-dir <script-dir>/.. --permission-mode bypassPermissions --output-format text`, stdin `/dev/null`, preceded by `unset CLAUDECODE`.
- Verify: `claude -p --session-id <uuid> ... "/sdd:verify <repo-relative plan> --loop"`; revise: `claude -p --resume <uuid> ... "/sdd:revise --loop"`.
- Defaults `--max 10`, `--timeout 30`, `--test-timeout 60`; `--max` 1–100, timeouts 1–1440; values are 1–4 digit decimals, normalized `10#$n`.
- Exit codes: 0 success, 1 stopped without success, 2 precondition/protocol/postcondition/environment error, 130/143 interrupted.
- Stdout carries only `SDD-LOOP-RUN: <run-id> <report-path>` and one final `SDD-LOOP-EXIT: <run-id> <code>`.
- Lock dir: `$(git rev-parse --git-common-dir)/sdd-verify-revise-loop.lock`; no automatic stale-lock recovery.
- Report: `<repo root>/<plan name without .md>-VERIFY.md`, uncommitted, append-only, ignored via `git rev-parse --git-path info/exclude`.
- No changes to `run-tests.sh` and none to manual (non-loop-grammar) `verify`/`revise` behavior. No flags or recovery mechanisms beyond the spec.
- Work stays on `feature/verify-revise-loop`; never commit on `main`/`master`. Version bump `1.9.20` → `1.10.0` is part of the same change (Task 17).

## Review Focus

Failure modes the spec implies but no spec section tests directly; each has a test in the owning task.

1. A plan file with CRLF line endings or no trailing newline — `## Test Commands` must still parse (Task 6).
2. A model response that quotes a marker mid-report (a line starting `SDD-LOOP-` that is not well-formed) — must be a protocol error, not silently ignored (Task 9).
3. Unborn branch / empty repository, and a plan path with spaces or unicode — refused cleanly with exit 2, no `SDD-LOOP-RUN` line (Task 3).
4. A Feature command containing `|`, `&&`, quotes or `$` — passed through to the runner commands file byte for byte, never evaluated by the script (Task 6).
5. Two loops started from two linked worktrees of one repository — the second is refused by the repository-wide lock (Task 4).

## File Structure

- Create `plugins/spec-driven-development/scripts/verify-revise-loop.sh` — the loop; sourceable (`main` runs only when executed, not sourced).
- Create `plugins/spec-driven-development/scripts/tests/verify-revise-loop.test.sh` — all script tests, fake `claude`/`codex`.
- Create `plugins/spec-driven-development/skills/refine/SKILL.md`.
- Modify `plugins/spec-driven-development/skills/verify/SKILL.md`, `skills/revise/SKILL.md`, `skills/plan/SKILL.md`.
- Modify `plugins/spec-driven-development/scripts/tests/skill-text.test.sh` — wording checks.
- Modify `plugins/spec-driven-development/.claude-plugin/plugin.json` (version), `README.md`, `CLAUDE.md` (docs).

Test conventions: `. test_helpers.sh` (`assert_eq`, `assert_true`, `assert_false`, `mk_repo`, `test_summary`); the test file sources the script with `. "$SCRIPT"`; functions return status and set globals (named in each task's Interfaces); `SDD_LOOP_FAKE_*` env vars drive the stubs.

---

### Task 1/17: Feasibility gate (real smoke run)

**Files:**
- Modify: this plan, section "Feasibility gate results" (appended at the end).
- Scratch only (not committed): throwaway plugin under the session scratchpad dir.

**Interfaces:**
- Produces: a go/no-go recorded in this plan. No code.

- [ ] **Step 1: Build the throwaway plugin** named `sdd` (`.claude-plugin/plugin.json`, `skills/verify/SKILL.md`, `skills/revise/SKILL.md`). `verify` prints `GATE-VERIFY-MARKER <nonce>` (nonce = first argument), dispatches one trivial `Agent` subagent that must answer `SUBAGENT-OK`, and prints its answer. `revise` prints `GATE-REVISE-MARKER` and `REVISE-SAW: <nonce>` recalled from the conversation.
- [ ] **Step 2: Run from a terminal**, with the real sdd also installed: `claude -p --session-id <uuid> --plugin-dir <gate>/ --permission-mode bypassPermissions --output-format text "/sdd:verify NONCE --loop" </dev/null`, then the same with `--resume <uuid> ... "/sdd:revise --loop"`.
  Expected: (a) both outputs contain the gate markers (throwaway wins over the installed plugin); (b) `REVISE-SAW: NONCE` (same conversation, skill invoked); (c) `SUBAGENT-OK` in print mode.
- [ ] **Step 3: Repeat from inside a Claude Code session** — the Bash tool with `run_in_background: true`, after `unset CLAUDECODE`. Expected: (d) same markers, process starts and finishes.
- [ ] **Step 4: Record results** (command lines, observed markers, pass/fail per (a)–(d), `claude --version`) under "Feasibility gate results" at the end of this plan.
- [ ] **Step 5: Decide.** All four pass → continue. Any failure → stop, tell the user the spec must be reopened; implement nothing else.
- [ ] **Step 6: Commit**

```bash
git add docs/02-verify-revise-loop-4-PLAN.md
git commit -m "docs: record verify-revise-loop feasibility gate results"
```

### Task 2/17: Script skeleton, test harness, argument parsing

**Files:**
- Create: `plugins/spec-driven-development/scripts/verify-revise-loop.sh`
- Create: `plugins/spec-driven-development/scripts/tests/verify-revise-loop.test.sh`

**Interfaces:**
- Produces: `parse_args "$@"` → sets `PLAN_ARG`, `MAX_ITER`, `TIMEOUT_MIN`, `TEST_TIMEOUT_MIN`; returns 0, or 2 with the reason on stderr (nothing on stdout). `usage` (printed by `--help`, exit 0). `main "$@"` runs only when the file is executed (`[ "${BASH_SOURCE[0]}" = "$0" ]`). Test helpers in the test file: `make_fake_bin <dir>` (creates stub `claude` and `codex` in `<dir>`; the `claude` stub logs argv to `$SDD_LOOP_FAKE_LOG`, prints `$SDD_LOOP_FAKE_DIR/claude.<n>.out`, exits with `claude.<n>.rc` (default 0) and first runs `claude.<n>.hook` if present, `<n>` = call counter), `mk_loop_repo` (git repo on branch `feature/x` with an initial commit on `main`, a valid plan file and `scripts` path wiring).

- [ ] **Step 1: Write failing tests** `test_args_defaults` (`parse_args plan.md` → 10/30/60), `test_args_all_flags`, `test_args_normalizes_leading_zeros` (`--max 010` → 10), `test_args_rejects` looping over: missing value, `0`, `abc`, 5 digits, duplicate `--max`, unknown flag, `--max 101`, `--timeout 1441`, no plan, two plans (each → status 2, stderr non-empty, stdout empty), `test_help_states_bypass_permissions` (usage contains `bypassPermissions` and "trusted"), `test_sourcing_runs_nothing`.
- [ ] **Step 2: Run** `bash plugins/spec-driven-development/scripts/tests/verify-revise-loop.test.sh` → FAIL (script missing).
- [ ] **Step 3: Implement** header comment (usage, bypass warning), `usage`, `parse_args` (string-checks digits/length before arithmetic) and the source guard.
- [ ] **Step 4: Run tests** → PASS; `bash -n` the script.
- [ ] **Step 5: Commit**

```bash
git add plugins/spec-driven-development/scripts/verify-revise-loop.sh plugins/spec-driven-development/scripts/tests/verify-revise-loop.test.sh
git commit -m "feat(sdd): verify-revise-loop script skeleton and argument parsing"
```

### Task 3/17: Preconditions (plan path, git state, tools)

**Files:**
- Modify: `verify-revise-loop.sh`, `verify-revise-loop.test.sh`

**Interfaces:**
- Consumes: `parse_args` globals, `mk_loop_repo`.
- Produces: `validate_plan_path <arg>` → `PLAN_ABS`, `PLAN_REL` (canonicalized with `cd … && pwd -P`, no `realpath`); `resolve_review_base` → prints `<name> <commit>` using verify's Step 1b algorithm (`git symbolic-ref --short refs/remotes/origin/HEAD` minus `origin/`, else `main`, else `master`); `check_repo_state` → `REPO_ROOT`, `BRANCH`, `START_HEAD`, `BASE_NAME`, `BASE_COMMIT`, `DIRTY_FILE` (initially dirty paths), then `cd "$REPO_ROOT"`; `check_submodules_clean`; `check_tools` (`claude`, `codex`, `git`, `run-tests.sh` next to the script). All return 2 with a stderr reason.

- [ ] **Step 1: Write failing tests:** plan path refused for whitespace, unicode, `$`/`;`, outside the worktree, symlink-escaping, directory, unreadable, wrong name (`x-PLAN.txt`), relative path resolved against the original cwd; accepted for `01-a-3-PLAN.md` and `01-a-5-PLAN-2.md`. Repo state refused for: detached HEAD, unborn branch (empty repo), branch `main`, branch `master`, branch equal to the resolved base, unresolved merge conflict; dirty tree accepted and listed in `DIRTY_FILE`. `resolve_review_base` for: origin/HEAD set, `main` only, `master` only, none (→ 2). Submodule fixture with a dirty initialized submodule → 2 naming its path; uninitialized submodule accepted. `check_tools` with a `PATH` lacking each of `claude`/`codex`/`git` → 2.
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Implement** the functions; pin base name and commit in globals.
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(sdd): verify-revise-loop preconditions`.

### Task 4/17: Lock, private temp dir, run id, finalization skeleton

**Files:**
- Modify: `verify-revise-loop.sh`, `verify-revise-loop.test.sh`

**Interfaces:**
- Consumes: Task 3 globals.
- Produces: `acquire_lock` / `release_lock` (atomic `mkdir`; writes `pid`, start time, plan path files inside; release only if the stored PID is this run's); `setup_tmp` → `TMP_DIR` (`mktemp -d`, mode 700, removed by the exit trap); `RUN_ID` = start timestamp + PID; `emit_run` prints the single `SDD-LOOP-RUN: $RUN_ID $REPORT_PATH`; `finalize <code> <reason> <phase> [child_rc] [stderr_file]` — the only stop routine: records stop (Task 5 hook), releases lock, prints exactly one `SDD-LOOP-EXIT: $RUN_ID <code>`, exits; guard against re-entry. Trap installed only after lock acquisition.

- [ ] **Step 1: Write failing tests:** lock acquired and metadata present; second acquire (same repo) → refused 2, output contains the lock contents and `rm -r <lock-dir>`; stale lock (no metadata) still refused; lock from a **linked worktree** of the same repo is refused (Review Focus 5); release leaves a lock owned by another PID; `TMP_DIR` mode 700 and gone after exit on success, error and `TERM` paths; `finalize` prints exactly one `SDD-LOOP-EXIT` even when called twice; nothing else on stdout.
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Implement.** `finalize` is written so Tasks 5 and 11 add steps in the order fixed by the spec (issue log → stop record → EXIT line).
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(sdd): verify-revise-loop lock, temp dir and finalization`.

### Task 5/17: The report

**Files:**
- Modify: `verify-revise-loop.sh`, `verify-revise-loop.test.sh`

**Interfaces:**
- Produces: `report_path_check` (refuses tracked, symlink, non-regular, link count > 1, changed inode, not ignored); `ensure_report_ignored` (escaped root-anchored rule appended to `git rev-parse --git-path info/exclude`, newline separator, `git check-ignore -q` confirmation); `md_inline <s>` (control chars stripped, rendered as inline code); `diag_excerpt <file>` (≤ 20 lines, ≤ 2 KB, control chars stripped, 4-space-indented block); `report_write <text>` (checked append; failure → `finalize 2 … report`); `report_run_header`, `report_iteration <k> …`, `report_stop <reason> <phase> <code> [child_rc] [stderr_file]` (includes the "remaining issues = last verified findings (iteration k); changes since revise k started are unverified" note and changed paths when applicable, and the manual checks on success).

- [ ] **Step 1: Write failing tests:** path safety (tracked, symlink, directory, hardlink, inode swap between writes, negation rule `!/…` in `.gitignore` → exit 2); exclude rule escaping for names with `\ * ? [ ! #` and leading space (via `git check-ignore`); exclude file missing / without trailing newline; linked worktree writes to its own `info/exclude`; run header lists branch, start HEAD, options and initial dirty paths; heading-injection test (title `# x` and `\n## y` render as inline code, no new heading); diagnostics excerpt limits; unwritable report (`chmod 444`) → status 2 and stderr reason; append-only (two runs → two `## Run` sections, first untouched).
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(sdd): verify-revise-loop report`.

### Task 6/17: Test commands, manual checks, runner call

**Files:**
- Modify: `verify-revise-loop.sh`, `verify-revise-loop.test.sh`
- Test fixtures: written into the test's temp dir, plus the real `docs/01-test-runner-script-3-PLAN.md`.

**Interfaces:**
- Produces: `extract_test_commands <plan>` → `FEATURE_CMDS_FILE` (one command per line), `FULL_CMD`; returns 2 (phase `preflight`/`commands` chosen by the caller) on: section absent or duplicated, duplicate/missing `Feature tests`/`Full suite` entry, continuation lines, Full with ≠ 1 segment, Feature with 0 segments, empty/multi-line/placeholder (`<…>`)/`TO CONFIRM` command. `extract_manual_checks <plan>` → text between `## Manual verification…` and the next `## ` (or the "no manual verification section in the plan" sentence). `write_commands_file <out>` (`feature:`/`full:` lines). `run_tests_gate <label>` → `T_VERDICT` (PASS|FAIL|ERROR), `T_RUNDIR`; accepts only runner exit 0/1/3 with exactly one unprefixed `VERDICT:` line, otherwise `ERROR`.

- [ ] **Step 1: Write failing tests:** the real `01-test-runner-script-3-PLAN.md` parses; malformed variants listed above; CRLF plan and plan without trailing newline (Review Focus 1); a Feature command containing `|`, `&&`, `'`, `"` and `$HOME` lands in the commands file byte for byte and is not expanded (Review Focus 4); manual-checks extraction with a heading `## Manual verification (extra)`; fake runner outputs for PASS/FAIL/ERROR, two `VERDICT:` lines, exit 2, missing verdict → `ERROR`.
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Implement** (parsing with `awk`/`sed`, no `eval`).
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(sdd): verify-revise-loop test-command extraction and runner call`.

### Task 7/17: Change manifest

**Files:**
- Modify: `verify-revise-loop.sh`, `verify-revise-loop.test.sh`

**Interfaces:**
- Produces: `write_manifest <outfile>` (HEAD record, `git ls-files -s -z`, `git status --porcelain=v1 -z --untracked-files=all` with rename/copy source and destination records, worktree content records via `git hash-object --no-filters` + executable bit, symlinks via `readlink | git hash-object --stdin`, deleted → `-`; paths hex-encoded with `od -An -v -tx1`; `LC_ALL=C sort`); returns 2 (phase `fingerprint`) for other file types, hash failure, dirty submodule or an inconsistent snapshot. `manifest_changed_paths <old> <new> <old-head>` → decoded paths differing plus `git diff --name-only -z <old-head> HEAD`. `manifest_verify_transition <before> <after>` implementing postcondition 3 (only `??` → ` A` intent-to-add with identical content record is allowed).

- [ ] **Step 1: Write failing tests:** identical state → identical manifests; edit, mode change, new untracked file, deletion, staging, rename, new commit, symlink retarget (including target with trailing newline) each change the manifest; filenames with spaces, tab and newline; repeated identical blocks not collapsed (`-v`); FIFO/socket → 2; dirty submodule → 2; `git add -N` transition accepted; `git add` of an empty file rejected; content change after `-N` rejected.
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(sdd): verify-revise-loop change manifest`.

### Task 8/17: Child wrapper and postconditions

**Files:**
- Modify: `verify-revise-loop.sh`, `verify-revise-loop.test.sh`

**Interfaces:**
- Consumes: Tasks 3, 6, 7.
- Produces: `run_child <timeout_seconds> <stdout_file> <stderr_file> <cmd> [args…]` → `CHILD_RC`, `CHILD_TIMED_OUT` (own process group via `set -m`, watcher, TERM → 10 s → KILL of the group, group sweep after normal end, then watcher kill/reap; a recorded timeout wins over output); `check_postconditions <verify|revise|runner>` (spec "Child calls and postconditions" items 1–4: repo root/branch/HEAD, pinned base, submodules/conflicts, plan readable; Full suite byte-identical, Feature set superset after revise / equal after verify and runner; manifest equality after verify except the `-N` transition; report still safe/same inode/ignored) → 0 or 2 with phase. The `SDD-LOOP-BASE` comparison is done in Task 9 validation, before any decision.

- [ ] **Step 1: Write failing tests:** normal exit and non-zero exit codes captured; stdout/stderr go to separate files; timeout kills a `sleep` child and its grandchild; child ignoring `TERM` is `KILL`ed after the grace period (test uses a short override variable `SDD_LOOP_KILL_GRACE`); descendants left in the group are swept; a timeout wins over valid-looking output; a runner killed before its trap leaves an orphan test command in its own process group (documents the known limitation). Postconditions: each of — branch switched, detached HEAD, new commit (allowed), base branch moved, Full suite changed, Feature command removed after revise, Feature changed after verify, manifest changed by verify, report replaced/unignored, plan deleted — gives the expected status.
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Implement** (Bash 3.2: avoid `wait -n`, `${!var}`; test on Linux, note the macOS manual check).
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(sdd): verify-revise-loop child wrapper and postconditions`.

### Task 9/17: Protocol validation, decision, repetition

**Files:**
- Modify: `verify-revise-loop.sh`, `verify-revise-loop.test.sh`

**Interfaces:**
- Produces: `gen_uuid` (uuidgen → `/proc/sys/kernel/random/uuid` → 16 bytes of `od` with v4/variant bits; failure → 2). `validate_verify_response <stdout_file> <issues_out>` → `V_VERDICT` (`PASS|REVISE|ERROR`), `V_REASON`, `V_BASE_NAME`, `V_BASE_COMMIT`; writes `n TYPE KEY title` lines; returns 2 on any protocol violation (malformed `SDD-LOOP-` line, gaps/duplicates in ordinals, bad `TYPE`, unencoded `KEY` byte, empty title, `BASE` not exactly once before the issues or not matching the pinned base, verdict not last/not once, counts over 4 digits). `decide_blocking <issues_file>` → `BLOCKING_FILE` (`PLAN|DOD|P0|P1|P2`); PASS with blocking or REVISE with none → 2. `blocking_key_set <issues_file>` → sorted unique `TYPE KEY` lines; `repeat_of <set_file> <k>` → iteration j or none. `validate_revise_response <stdout_file> <blocking_file>` → `R_FIXED`, `R_NOT_REAL`, `R_TOTAL`, dispositions file (exactly one per blocking ordinal; no P3/unknown/duplicate; `REVISED` last and once with matching counts; `REVISED: ERROR <reason>` → 2 with reason). Percent-encoding helper `key_decode`.

- [ ] **Step 1: Write failing tests:** every accepted/rejected shape above; `PASS` without issues; `REVISE` with P3 only (accepted, no blocking); `ERROR` with and without `BASE`; a stray line `SDD-LOOP-NOTE: x` or a quoted `SDD-LOOP-ISSUE` with a bad ordinal in the middle of prose → status 2 (Review Focus 2); trailing CR on marker lines; `%25`/`%2F`-style keys decode round-trip; repetition equal to k−1 (repeat) and to j<k−1 (oscillation); revise `FIXED`/`NOT_REAL` counts mismatch → 2.
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(sdd): verify-revise-loop protocol validation and decision rules`.

### Task 10/17: Iteration engine and `main`

**Files:**
- Modify: `verify-revise-loop.sh`, `verify-revise-loop.test.sh`

**Interfaces:**
- Consumes: everything above.
- Produces: `main` order: `parse_args` → `validate_plan_path` → `check_repo_state` → `check_tools` → `check_submodules_clean` → `extract_test_commands` → `acquire_lock` → trap → `setup_tmp` → `ensure_report_ignored`/`report_path_check` → `emit_run` → `unset CLAUDECODE` → loop `iteration <k>` implementing spec steps 1–8 (verify via `run_child` with `--timeout`; validate; decide; repetition; max; revise; outcomes; tests with `--test-timeout`; final gate). Every stop goes through `finalize` with the spec's reason strings: `max iterations`, `no progress`, `no confirmed defects`, `suspected repetition (same blocking keys as iteration j)`, `tests failing after revise`, `verify found no blocking issues but tests fail`, `tests modified the repository`.

- [ ] **Step 1: Write failing end-to-end tests with fake `claude`** (hooks mutate the repo; a fake `run-tests.sh` via a `SDD_LOOP_RUNNER` test override variable is **not** added — use the real runner with trivial `true`/`false` plan commands): PASS on iteration 1 + tests pass → 0; REVISE → revise fixes (hook edits file) → tests pass → verify PASS → 0 with 2 iterations; `--max 1` with blocking → exit 1 `max iterations` and no revise call; repetition (j = k−1) and oscillation; all NOT_REAL → exit 1 `no confirmed defects` with dismissals listed; revise leaves manifest unchanged → `no progress`; tests FAIL after revise → 1; final gate FAIL → 1; tests that modify the repo → 2; verify exit non-zero/`ERROR`/protocol error/verify modifying a file → 2; verify/revise timeout (`--timeout 1` with a sleeping stub, using `SDD_LOOP_TIME_UNIT` override of 60 s → 1 s for tests only); revise adds a Feature command (accepted) and removes one (→ 2); argv logged by the stub equals the exact spec command lines (`--session-id`, `--resume` with the same uuid, `--plugin-dir`, `--permission-mode bypassPermissions`, `--output-format text`); stdout contains exactly one RUN and one EXIT line; report contains per-iteration sections and a stop record.
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Implement** `iteration`, `main`; keep loop state in globals (`ITER`, `ACCEPTED_FEATURE_FILE`, `KEYSETS_DIR`).
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(sdd): verify-revise-loop iteration engine`.

### Task 11/17: Issue-log update and finalization order

**Files:**
- Modify: `verify-revise-loop.sh`, `verify-revise-loop.test.sh`

**Interfaces:**
- Produces: `find_issue_log <plan>` (Algorithm B glob `docs/<feature-id>-<slug>-*-ISSUE-<N>-LOG.md`, highest file-id; only for `…-PLAN-<N>.md`); `render_verification <outcome>` (bullets per spec: `Verified` / `Verified after fixes` with FIXED bullets and final-verify P3 bullets labeled non-blocking; `Discrepancies remain` with stop reason first, last blocking issues, dismissed issues labeled "dismissed by investigation, pending developer decision", failed commands from `<run-dir>/results` or "failed commands unavailable, see <run-dir>", unverified-changes note); `update_issue_log <log>` (exactly one `## Verification` heading else untouched + exit 2 phase `issue-log`; write temp file in the same dir, check, copy permissions, `mv`). `finalize` now: (1) provisional outcome, (2) issue-log update (commit point; failure → code 2 phase `issue-log`), (3) stop record with `issue log: updated|unchanged|failed`, (4) `SDD-LOOP-EXIT`. Exit 2 and interrupted leave the log unchanged.

- [ ] **Step 1: Write failing tests:** byte-for-byte preservation of everything outside the section (including trailing text without newline and CRLF); zero or two `## Verification` headings → untouched + exit 2; success with and without revise; exit 1 variants including a failed-test gate with a `results` file, a missing `results` file and a malformed line; permissions preserved; temp file removed; no log for non-issue plans (`issue log: unchanged`); stop record write failure after commit point → exit 2 and EXIT line still printed; interruption after commit → log updated, recorded as interrupted.
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Implement.**
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(sdd): verify-revise-loop issue-log update`.

### Task 12/17: Interruption and remaining scenarios

**Files:**
- Modify: `verify-revise-loop.sh`, `verify-revise-loop.test.sh`

**Interfaces:**
- Produces: `TERM`/`INT` traps → cancel current child through the wrapper, `finalize 143|130 interrupted`; `unset CLAUDECODE` verified; temp dir removal on every path.

- [ ] **Step 1: Write failing tests:** `TERM` while the fake `claude` sleeps (script started in background) → `### Stop: interrupted`, one EXIT line with 143, lock removed, child gone, temp dir gone; `INT` in foreground → 130; `TERM` during the runner call; `TERM` after revise started → report carries the unverified-changes note; env var `CLAUDECODE` is absent in the stub's environment; second run after crash-leftover lock refused.
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Implement** the handlers (set a flag, kill the child group, finalize once).
- [ ] **Step 4: Run** the whole script test file → PASS.
- [ ] **Step 5: Commit** `feat(sdd): verify-revise-loop interruption handling`.

### Task 13/17: Loop mode in `verify`

**Files:**
- Modify: `plugins/spec-driven-development/skills/verify/SKILL.md`, `plugins/spec-driven-development/scripts/tests/skill-text.test.sh`

**Interfaces:**
- Produces: a "Loop mode" section whose wording is pinned by `test_verify_loop_mode`.

- [ ] **Step 1: Write failing test** `test_verify_loop_mode` in `skill-text.test.sh`, grepping `verify/SKILL.md` for: `<plan-path> --loop`, `SDD-LOOP-BASE:`, `SDD-LOOP-ISSUE:`, `SDD-LOOP-VERDICT:`, `ERROR`, the types `PLAN`/`DOD`/`P0`…`P3`, `percent-encoded` (key rule), "skipped" for Steps 6 and 7, "must not modify". Add a negative check that Step 6/7 text for manual mode is unchanged (a grep for the existing finalize-offer sentence).
- [ ] **Step 2: Run** `bash plugins/spec-driven-development/scripts/tests/skill-text.test.sh` → FAIL.
- [ ] **Step 3: Edit `verify/SKILL.md`:** add the section per spec "Loop mode in `verify`" (exact grammar, ask-points → `ERROR`, markers after the usual report, key rules, English titles, Steps 6–7 skipped, no file changes except Step 1b `git add -N`). Manual path untouched.
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(sdd): loop mode in verify`.

### Task 14/17: Loop mode in `revise`

**Files:**
- Modify: `plugins/spec-driven-development/skills/revise/SKILL.md`, `plugins/spec-driven-development/scripts/tests/skill-text.test.sh`

- [ ] **Step 1: Write failing test** `test_revise_loop_mode`: `revise/SKILL.md` contains `--loop`, `SDD-LOOP-DISPOSITION:`, `SDD-LOOP-REVISED:`, `FIXED|NOT_REAL`, "P3" not addressed, "does not touch" / `## Verification` owned by the script, `## What was built` still updated, and that Steps 3–4 are replaced in loop mode. Existing `test_loop_skill` checks must still pass.
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Edit `revise/SKILL.md`** per spec "Loop mode in `revise`" (grammar exactly `--loop`; a pasted description containing `--loop` among other text stays manual; ask-points → `SDD-LOOP-REVISED: ERROR <reason>`; no test run).
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(sdd): loop mode in revise`.

### Task 15/17: `refine` skill

**Files:**
- Create: `plugins/spec-driven-development/skills/refine/SKILL.md`
- Modify: `skill-text.test.sh`

- [ ] **Step 1: Write failing test** `test_refine_skill`: file exists with frontmatter `name: refine`; contains `--max`, `[A-Za-z0-9._/-]+`, `bypassPermissions`, `trusted`, `run_in_background`, `120`, `SDD-LOOP-RUN:`, `SDD-LOOP-EXIT:`, `## Run`, "SIGKILL", "lock", Romanian-dialogue statement, and that it does no finalize/merge/push.
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Write the skill** per spec "The `refine` skill": argument validation before building any command (refuse, never escape), one-time warning, start command `bash "<base>/../../scripts/verify-revise-loop.sh" '<plan>' [--max N]` with `run_in_background: true`, ≤ 120 s polling for `SDD-LOOP-RUN:`, the three outcomes, completion summary of 3–5 lines from the matching `## Run <run-id>` section only, abnormal-termination report, terminal command for overnight runs.
- [ ] **Step 4: Run** → PASS.
- [ ] **Step 5: Commit** `feat(sdd): add refine skill`.

### Task 16/17: Tightened `plan` contract

**Files:**
- Modify: `plugins/spec-driven-development/skills/plan/SKILL.md` (OVERRIDE 9), `skill-text.test.sh` (`test_plan_override_9`)

- [ ] **Step 1: Extend `test_plan_override_9`** with required strings: `exactly one`, `single line`, `backtick-delimited`, `continuation`, `## Manual verification`. Keep the existing strings passing.
- [ ] **Step 2: Run** → FAIL.
- [ ] **Step 3: Edit OVERRIDE 9:** exactly one `- **Feature tests:**` and one `- **Full suite:**` entry, each a single line with every command a separate backtick-delimited segment, no continuation lines; manual checks under `## Manual verification`. (Keep the existing "single-line", "non-interactive", "manual checks", "exit 0", "! grep" wording.)
- [ ] **Step 4: Run** `skill-text.test.sh` and confirm `docs/01-test-runner-script-3-PLAN.md` still passes `extract_test_commands` (Task 6 test) → PASS.
- [ ] **Step 5: Commit** `feat(sdd): tighten plan test-commands contract`.

### Task 17/17: Version bump, docs, full suite

**Files:**
- Modify: `plugins/spec-driven-development/.claude-plugin/plugin.json` (`1.9.20` → `1.10.0`), `README.md` (skills table: `refine`; script and `--loop` mode; trusted-repo warning), `CLAUDE.md` (tests list: `verify-revise-loop.test.sh`).

- [ ] **Step 1: Verify the version check fails** — `grep -q '"version": "1.10.0"' plugins/spec-driven-development/.claude-plugin/plugin.json` → non-zero.
- [ ] **Step 2: Edit** the three files.
- [ ] **Step 3: Run feature tests** (all four commands in `## Test Commands`) → PASS.
- [ ] **Step 4: Run the full suite** (the loop in `## Test Commands`) → all PASS, including the pre-existing 344 checks.
- [ ] **Step 5: Commit** `chore(sdd): bump to 1.10.0 and document verify-revise-loop`.

---

## Feasibility gate results

Run date: 2026-12-22. `claude --version`: 2.1.352 (Claude Code). The real `sdd@claude-skills` 1.9.16 (user scope) was installed during all runs. Throwaway plugin `sdd` (skills `verify`, `revise`) was loaded with `--plugin-dir`.

Environment note: all runs were made through the Bash tool of an outer Claude Code session. Step 2 ran in the foreground of that tool (stdin `</dev/null`, `CLAUDECODE` still set by the outer session, so it is not a pure terminal run). Step 3 ran with `unset CLAUDECODE` and `run_in_background: true`.

Commands (`$G` = throwaway plugin dir, cwd = repo root):

- Step 2 (nonce `8b207f33c38fd811`, session `7fa42580-7e2c-40a9-a3a9-c5aaf3698a0e`):
  - `claude -p --session-id <uuid> --plugin-dir $G/ --permission-mode bypassPermissions --output-format text "/sdd:verify 8b207f33c38fd811 --loop" </dev/null`
  - `claude -p --resume <uuid> --plugin-dir $G/ --permission-mode bypassPermissions --output-format text "/sdd:revise --loop" </dev/null`
  - Observed: verify text output was only the final message `SUBAGENT-ANSWER: SUBAGENT-OK`. Text mode prints just the last assistant message, so `GATE-VERIFY-MARKER` was not in stdout. It was confirmed in the session transcript (`GATE-VERIFY-MARKER 8b207f33c38fd811`) and in a stream-json rerun (nonce `4851b0052bc8d93f`: marker present, `Agent` tool_use present, `SUBAGENT-OK` present). Revise output: `GATE-REVISE-MARKER` and `REVISE-SAW: 8b207f33c38fd811`.
  - The verify marker string exists only in the throwaway skill, so the throwaway won over the installed sdd.
- Step 3 (nonce `a235ce66e96a9979`), after `unset CLAUDECODE`, Bash `run_in_background: true`: same two commands, verify with `--output-format stream-json --verbose`, revise with `text`. Both exited 0. Observed: `GATE-VERIFY-MARKER a235ce66e96a9979` in the stream, `SUBAGENT-OK` in the stream, revise output `GATE-REVISE-MARKER` and `REVISE-SAW: a235ce66e96a9979`.

Results:

- (a) PASS: both gate markers observed, throwaway wins over installed plugin. Caveat: in `--output-format text` only the last message is printed, so the verify marker is visible via transcript or stream-json, not in plain text stdout. Later tasks must not assert on intermediate markers in text output.
- (b) PASS: `REVISE-SAW` echoed the nonce from the resumed conversation.
- (c) PASS: `SUBAGENT-OK` returned in print mode via the `Agent` tool.
- (d) PASS: same markers from inside a Claude Code session (background, `CLAUDECODE` unset); process started and exited 0.

Decision: GO.
