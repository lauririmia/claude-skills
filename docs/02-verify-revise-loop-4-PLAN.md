# verify-revise-loop Implementation Plan

**For agentic workers:** Use superpowers:subagent-driven-development to implement this plan task-by-task. Each task must follow superpowers:test-driven-development.

**Goal:** Add `verify-revise-loop.sh`, loop mode in `verify`/`revise`, the `refine` skill and a tightened `plan` contract to the sdd plugin, so verify → revise runs unattended until a clear outcome.

**Architecture:** One Bash 3.2 script made of small sourceable functions (argument parsing, preconditions, lock, report, test-command extraction, manifest, child wrapper, protocol validation, issue-log transform) driven by one state machine; every child call goes through one wrapper and every stop through one finalization routine. Skills only emit line markers (`SDD-LOOP-*`); the script is the sole authority on outcomes. Tests use fake `claude`/`codex` on `PATH`.

**Tech Stack:** Bash 3.2 (Linux + macOS), git, plain-bash tests with `test_helpers.sh`, Markdown skills.

**Spec:** `docs/02-verify-revise-loop-2-SPEC.md` (reviewed in `docs/02-verify-revise-loop-3-SPEC-REVIEW.md`). Executors read both.

## Test Commands

- **Feature tests:** `bash -n plugins/spec-driven-development/scripts/verify-revise-loop.sh`, `bash plugins/spec-driven-development/scripts/tests/verify-revise-loop.test.sh`, `bash plugins/spec-driven-development/scripts/tests/skill-text.test.sh`, `grep -q '"version": "1.10.1"' plugins/spec-driven-development/.claude-plugin/plugin.json`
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

## Revisions (from sdd:verify)

- **R1 — cleanup must only touch resources owned by this run.** `ISSUE_LOG_TMP` and `TMP_DIR` are initialized to `""` at script top level (before any trap is installed), so values exported by the caller are never inherited. `cleanup_resources` removes only paths this run allocated. Regression test (in `verify-revise-loop.test.sh`, already a Feature test): an exported `ISSUE_LOG_TMP` pointing at an existing file and an exported `TMP_DIR` pointing at an existing dir survive a normal run and an early-aborted run.
- **R2 — symlink intent-to-add registrations.** `manifest_verify_transition` also accepts an `I 120000 <empty-blob> 0 <path>` index record when the unchanged worktree record for that path is a symlink (`W <path> l <hash>`), so a new untracked symlink registered by verify's `git add -N` does not trigger "verify modified the implementation". Regression test in `verify-revise-loop.test.sh` (already a Feature test): an untracked symlink registered with `git add -N` is accepted; a symlink retargeted or turned into a regular file during verify is still rejected.
- **R3 — refresh the unverified changed-path list.** When the loop stops with an unverified revise (post-revise tests failing, interruption, or the next verify failing its postconditions), the changed-path list in the stop record and issue log is recomputed against `REVISE_PRE_MANIFEST` with the current manifest; the list captured right after revise is kept only as a fallback if fingerprinting fails. Regression test in `verify-revise-loop.test.sh` (already a Feature test): post-revise tests modify a second tracked file and fail → the stop record and issue log list both files.
- **R4 — batch hex-encoding of tracked index entries.** `write_manifest` no longer spawns `od`/`tr` per tracked path: the `git ls-files -s -z` records are encoded in a single streaming pass (one `od`/`awk` pipeline, Bash 3.2 / POSIX awk compatible). The manifest byte format is unchanged. Regression test in `verify-revise-loop.test.sh` (already a Feature test): the manifest of a repo with many tracked files (including names with spaces, tab, newline, repeated identical blocks) is byte-identical to the previous per-path encoding (golden output) and is produced without per-path process launches (e.g. bounded time or a stubbed-`od` call count).
- **R5 — protected-branch guard must use the full branch ref.** The current branch is read with `git symbolic-ref -q HEAD` and only the literal `refs/heads/` prefix is stripped (never `--short`, which returns `heads/main` when a tag named `main` also exists). The same normalization is used in the precondition guard (`main|master` and the `BASE_NAME` comparison) and in the postconditions. Regression test in `verify-revise-loop.test.sh` (already a Feature test): in a repo with both a branch and a tag named `main`, the loop on branch `main` is refused by the protected-branch guard.
- **R6 — manifest status must not depend on rename detection.** `write_manifest` collects status with `git status --porcelain=v1 -z --no-renames ...`, so a tracked file moved without staging stays a deletion plus an untracked destination, and after verify's `git add -N` the destination is reported as ` A` regardless of the user's `status.renames` setting. Regression test in `verify-revise-loop.test.sh` (already a Feature test): a tracked file moved without staging, then registered with `git add -N` by a stub verify, is accepted by `manifest_verify_transition` (also with `status.renames=true` set in the repo config); a real content change during verify is still rejected.
- **R7 — issue-log rewrite must fail closed on write errors.** The issue-log rewrite function checks the exit status of the whole write (every `printf` and the body pipeline, e.g. by running the group so any failing write makes the group fail and by not hiding write errors behind an unchecked last command); on any write failure it removes the temp file, leaves the original log untouched and reports the failure through the existing issue-log-failure path. Regression test in `verify-revise-loop.test.sh` (already a Feature test): with a writer that fails midway (e.g. `printf` shadowed to fail after the heading, or a write to a full `/dev/full`-backed temp path), the original issue log is byte-identical afterwards and no temp file is left behind. Version: `plugin.json` is at `1.10.1` (R6 bump); the Feature-tests version check was updated accordingly.
- **R8 — unverified-revise state is cleared only after the verify verdict is consistent.** In the iteration engine, `UNVERIFIED_REVISE_K` and `UNVERIFIED_CHANGED_FILE` are cleared only after `decide_blocking` accepts the verify response, not before it. A syntactically valid but contradictory response (`PASS` with a blocking issue, `REVISE` with no issue lines) therefore still stops with a protocol error whose report keeps the "changes since revise N are unverified" note and the changed paths. Regression test in `verify-revise-loop.test.sh` covers both contradictory shapes.
- **R9 — changed-path lists keep filename boundaries.** The line-oriented changed-path lists (`IT_CHANGED` in the iteration engine and `UNVERIFIED_CHANGED_FILE` written by `_vrl_refresh_changed`) are no longer produced by a plain `tr '\0' '\n'`. Embedded newlines (and backslashes) in a path are escaped (e.g. as `\n` / `\\`) before the path is written, so one filename always renders as exactly one line in the iteration and unverified-changes reports. Regression test in `verify-revise-loop.test.sh` uses a changed file whose name contains a newline.
- **R10 — symlinked issue logs are rejected, never replaced.** `find_issue_log` / `update_issue_log` refuse an `ISSUE-N-LOG.md` that is a symbolic link (`-L`), handled like the existing unusable-log case (fail closed: the log and the link target are left untouched, the run reports the problem through the same path as other issue-log errors). The atomic `mv -f` therefore can never replace a symlink with a regular file. Regression test in `verify-revise-loop.test.sh` uses a symlinked log and asserts the link is still a symlink and its target is byte-identical afterwards.
- **R11 — no dead rename/copy handling in the manifest.** Because `write_manifest` collects status with `--no-renames` (R6), git never emits `R`/`C` status records, so the rename/copy source-record branch in `_vrl_manifest_body` is removed (and any now-unused variables/comments with it). The behavior stays covered by the existing `git mv` and `status.renames=true` tests, which must keep passing unchanged.
- **R12 — manifest hex paths are compared as strings.** In `manifest_verify_transition` every awk comparison of a hex-encoded path field against the `-v` hex value (status `$3 == h`, index `$5 == h` and similar) forces string comparison by prefixing both operands with a non-numeric character (e.g. `("x" $3) == ("x" h)`), so digit-only hex strings longer than 2^53 (paths such as `aaaaaaaaa` / `aaaaaaaab`) never compare equal through numeric precision loss. Regression test in `verify-revise-loop.test.sh` (already a Feature test): two untracked files named `aaaaaaaaa` and `aaaaaaaab` registered with `git add -N` by a stub verify are accepted by `manifest_verify_transition`; a real content change during verify is still rejected.
- **R13 — plan directory is resolved physically.** `validate_plan_path` resolves the plan's directory with `cd -P` (physical traversal), so a path such as `link/../plan.md` (with `link` a symlink to a subdirectory) resolves to the same file the earlier `-L`/`-f`/`-r` checks examined, and `PLAN_ABS` can never point to a different plan than the one validated. Regression test in `verify-revise-loop.test.sh` (already a Feature test): with `link -> docs/subdir` and two different plans `docs/01-x-1-PLAN.md` and `./01-x-1-PLAN.md`, `validate_plan_path link/../01-x-1-PLAN.md` either sets `PLAN_ABS` to the `docs/` file or is refused — never to the root file.
- **R14 — no unused locals left in `_vrl_manifest_body`.** The `local` declaration of `_vrl_manifest_body` lists only variables the function actually uses as shell variables (`meta`, `blob` and `stage` removed after the R11 cleanup). No new test: this is a behavior-preserving cleanup covered by the existing manifest tests, which must keep passing unchanged.
- **R15 — a tracked file replaced by a directory is recorded as a deletion.** In `_vrl_manifest_body`, a path reported deleted by `git status` (`D` in either column) whose worktree path now exists as a directory (the children appear as untracked entries) is recorded as `W <hex> -` instead of being rejected as "unsupported file type". Other non-regular, non-symlink, non-directory existing paths (FIFO, socket, device) stay rejected with exit 2. Regression test: `test_manifest_tracked_file_replaced_by_dir`; its command is covered by the existing Feature tests entry (`verify-revise-loop.test.sh`).
- **R16 — the private temp dir must not be part of the reviewed worktree.** `setup_tmp` refuses (status 2, reason on stderr, nothing on stdout) when the created `TMP_DIR` resolves (physically) to a path inside `REPO_ROOT` and `git check-ignore -q` does not report it as ignored; the half-created dir is removed. An out-of-repo `TMPDIR`, or an in-repo but git-ignored one, is accepted. Otherwise the loop's own temp files would enter the manifest and cause a false "verify modified the implementation". Regression test: `test_setup_tmp_rejects_unignored_tmpdir_in_repo` (plus accepted-when-ignored and accepted-when-outside cases); covered by the existing Feature tests entry.
- **R17 — the lock-recovery command is shell-quoted.** The refused-lock message prints `rm -r <path>` with the lock path rendered by `printf '%q'` (Bash 3.2-compatible), so a checkout path containing spaces or shell metacharacters yields a command that targets exactly the lock dir. `--` is not needed because the lock path is absolute (`$(git rev-parse --git-common-dir)` resolved to an absolute path); the literal `rm -r <lock-dir>` form pinned by the spec and existing tests is unchanged for ordinary paths. Regression test: `test_lock_refusal_command_quotes_path` (repo under a directory with a space and a `$`/`;` character; the printed command, evaluated with `eval`, removes only the lock dir); covered by the existing Feature tests entry.
- **R18 — feature test commands fail closed on I/O errors.** `extract_test_commands` checks every write of a Feature command to `FEATURE_CMDS_FILE` (a failed `printf`/redirection returns 2 with a reason on stderr), and `write_commands_file` checks the input redirection of the Feature file (an unreadable or missing source returns 2) as well as the output writes, so a commands file with silently dropped `feature:` lines is never handed to `run-tests.sh` (which accepts zero feature commands). Regression tests in `verify-revise-loop.test.sh`: an unreadable Feature source makes `write_commands_file` return 2 and leave no usable commands file; a failing write in `extract_test_commands` (e.g. `FEATURE_CMDS_FILE` pointing at `/dev/full`) returns 2.
- **R19 — manifest transition check fails closed on tooling errors.** `manifest_verify_transition` treats every step that builds its comparison inputs as fallible: the candidate `awk` pass and the appends to the removal-pattern files are checked, and each `grep -vxF -f` filter accepts only status 0 or 1 (1 = nothing left, which is normal) and rejects any other status, returning 1 ("not an allowed transition") before `cmp` runs, so two failed filters that leave empty files can never compare equal. The only caller already maps any non-zero return to "verify modified the implementation" (exit 2), so no caller change. Regression test in `verify-revise-loop.test.sh`: with `grep` shadowed by a stub on `PATH` that exits 2 and writes nothing, a manifest pair that differs (verify changed the implementation) is rejected, where before the fix it was accepted.
- **R20 — blocking key sets compare canonical keys.** The issue-line validator accepts both upper- and lowercase hex digits in `%XX` escapes (the spec only says non-safe bytes are percent-encoded as `%XX`), so `blocking_key_set` canonicalizes each key before the sort/dedup: every valid `%xx` escape has its hex digits upper-cased (Bash 3.2 / POSIX `awk`/`sed`-compatible, byte-wise under `LC_ALL=C`; non-escape characters untouched), so `src/caf%C3%A9.ts` and `src/caf%c3%a9.ts` yield one key and repetition/oscillation detection (`repeat_of`) fires. The validator and the issue-log/report text keep the key exactly as the model wrote it; only the comparison set is canonical. Regression tests in `verify-revise-loop.test.sh`: `blocking_key_set` returns identical output for two issue files that differ only in escape case; a mixed-case key (`%c3%A9`) also collapses; `repeat_of` reports a repeat for two iterations whose keys differ only in hex case; non-escape lowercase letters are not altered.
- **R21 — lock acquisition fails closed when ownership metadata cannot be written.** `acquire_lock` checks the writes of `pid`, `started` and `plan` into the freshly created lock directory. On any failure it removes that directory, prints a reason on stderr, clears `LOCK_DIR` and returns 2 before any child is launched, so no stale lock survives. Regression test `test_acquire_lock_metadata_write_failure` (in `verify-revise-loop.test.sh`, already covered by the Feature tests command) forces a write failure and asserts status 2, no lock directory left, and no child launched.
- **R22 — directory resolution ignores `CDPATH`.** The script runs `unset CDPATH` at the top, before its first `cd` (the script-directory resolution), so every `cd ... && pwd -P` command substitution (script dir, repo top, plan dir, git common dir, temp dir vs. repo root, plugin dir) captures exactly one path even when the caller exports `CDPATH`. Regression test `test_cdpath_ignored` (in `verify-revise-loop.test.sh`, covered by the Feature tests command) exports `CDPATH=.` and asserts that the script, invoked by absolute path with a relative plan path, still resolves the plan, and that a sourced run resolves the same directories as without `CDPATH`.
- **R23 — persisting issue lists fails closed on write errors.** Every append that feeds the blocking decision is checked: the issue-list append in `validate_verify_response`, the `BLOCKING_FILE` append in `decide_blocking`, and the `IT_P3` / `IT_BLK` appends in `_vrl_split_issues`. A failed write prints a reason on stderr and returns 2 (infrastructure error) instead of letting a short or empty file be read as "no blocking issues" and advancing to the final test gate. Regression test `test_blocking_persist_write_failure` (in `verify-revise-loop.test.sh`, covered by the Feature tests command) makes each of these writes fail (for example by pointing the target at `/dev/full`) and asserts status 2 and that `iteration` does not reach the final gate.
- **R24 — test command entries reject trailing text and column-0 continuations.** In `extract_test_commands`, after the backtick segments of a `Feature tests` / `Full suite` entry are extracted, any text after the last segment other than whitespace (e.g. a trailing `\`) makes the extractor return 2 with a reason on stderr; text between segments may only be whitespace and/or commas (the plan's own entries separate commands with `, `). Additionally, a non-blank line that directly follows an entry line (no blank line in between) and is not itself a bullet or heading is a continuation line and is rejected, so a column-0 follow-on line holding another backtick command can no longer be silently dropped. This matches the `plan` skill contract (single line, no trailing `\`, no continuation lines). Regression tests in `verify-revise-loop.test.sh`: a malformed-plan fixture with a trailing `\` plus a column-0 backtick command line (exit 2, nothing extracted), trailing junk after the last segment, junk between segments, and a positive case with comma-separated segments that still passes.
  - R24 note: trailing text that starts with `(` (a parenthetical note, as in `docs/01-test-runner-script-3-PLAN.md`) is tolerated after the last segment; every other trailing text is rejected.
- **R25 — a relative `TMPDIR` is resolved to an absolute path before any `mktemp` or `cd`.** Early in the script (before the preflight creates `DIRTY_FILE` and before the first `cd` to the repo root), `TMPDIR` is resolved the way `run-tests.sh` does it: `${TMPDIR:-/tmp}` is resolved with `cd -- ... && pwd -P` (CDPATH unset, R22) and exported as an absolute path, so `DIRTY_FILE` and `setup_tmp`'s `TMP_DIR` no longer depend on the current directory. If `TMPDIR` names a directory that cannot be resolved, the script fails with status 2, a reason on stderr and nothing on stdout (no EXIT line), like the other preflight failures. Regression test in `verify-revise-loop.test.sh`: run the script from a repository subdirectory with a relative, git-ignored `TMPDIR` inside that subdirectory; the run must get past the temp-file move (no `mv` failure) and leave no `sdd-loop-dirty.*` file behind; plus an unresolvable relative `TMPDIR` that exits 2.
- **R26 — the report destination is validated before the Git exclusion is written.** `report_path_check` is split into a destination-shape part (name is not tracked, `REPORT_PATH` is not a symlink, if it exists it is a regular file with link count 1 and, when `REPORT_INODE` is set, the same inode, and it still exists when `REPORT_INODE` is set) that does not depend on the ignore rule, and the `git check-ignore` check. The startup sequence in `main` runs the shape checks first, calls `ensure_report_ignored` only if they pass, and then runs the full `report_path_check` (shape plus ignore). Callers elsewhere (`report_write`, the iteration-time check) keep the full check. A rejected destination (e.g. an untracked directory with the report's name, a symlink, a tracked file) therefore leaves `.git/info/exclude` untouched. Regression test in `verify-revise-loop.test.sh`: an untracked directory named like the report makes the run exit 2 and the exclude file is byte-identical afterwards and `git status` still lists the directory; a symlink and a tracked file at the report name are likewise rejected without modifying the exclude file; the normal case (no file, or an ordinary regular file) still gets the exclusion.
- **R27 — the index manifest encoding fails closed when `od` fails.** In `_vrl_manifest_body` the `od -An -v -tx1 < "$lsf" | LC_ALL=C awk ...` pipeline checks both stages (e.g. by running `od` into a temp file next to `$lsf` and checking its status before the awk pass, or by a `set -o pipefail` subshell; Bash 3.2-compatible). If `od` fails, the function returns 2 with "cannot encode the index" on stderr and no manifest is accepted. Regression test in `verify-revise-loop.test.sh` (already covered by the Feature tests command): with `od` shadowed on `PATH` by a stub that writes nothing and exits 1, `write_manifest` on a repo with tracked files returns 2 (before the fix it succeeded with an empty index section).
- **R28 — plan filenames require a numeric feature-id and a nonempty slug.** `validate_plan_path` matches the base name against `^[0-9]+-[0-9A-Za-z._-]+-[0-9]+-PLAN(-[0-9]+)?\.md$` (Bash 3.2 `=~`, regex kept in a variable if needed), mirroring `sdd:verify` Step 1 (leading numeric feature-id, slug, numeric file-id), so `notes-3-PLAN.md` and `01-3-PLAN.md` are refused at preflight (status 2, reason on stderr, no `SDD-LOOP-RUN` line) while `01-a-3-PLAN.md` and `01-a-5-PLAN-2.md` stay accepted. Regression tests in `verify-revise-loop.test.sh` (already covered by the Feature tests command): `notes-3-PLAN.md`, `01-3-PLAN.md` and `x-PLAN.md`-style names are rejected; the two valid names are accepted; any existing fixture whose plan name violates the contract is renamed to a conforming name (not the validator loosened).
- **R29 — the final test gate starts from the verified state.** `check_postconditions verify` used to delete the post-verify manifest after comparing it with the pre-verify one, and `_iter_final_gate` then took a fresh baseline, so a tracked-file change between the verify postcondition and the gate snapshot was accepted as reviewed code. The successful post-verify manifest is now retained in `VERIFIED_MANIFEST` (cleared at the start of every verify postcondition, so it always belongs to the verify that produced the gated verdict; the gate only follows a verify, never a revise), and `_iter_final_gate` requires its baseline manifest to be byte-identical to it, otherwise it stops with exit 2 (phase `fingerprint`, reason "the repository changed between verify and the final test gate") before any test runs. Regression test: `test_e2e_gate_baseline_differs_from_verified`; its command is covered by the existing Feature tests entry (`verify-revise-loop.test.sh`).
- **R30 — a Test Commands label is recognized whatever follows it.** `extract_test_commands` matched `- **Feature tests:**` / `- **Full suite:**` only when followed by a space or end of line, so a line such as `- **Full suite:**<TAB>`cmd`` fell through to the generic bullet handler and was never counted: a duplicate entry passed preflight, against the SPEC rule of exactly one of each. The label is now matched by prefix and always counted as an entry; if it is followed by anything other than a space or end of line, the plan is rejected with exit 2 ("label must be followed by a space"). Regression test: `test_extract_label_separator` (tab-separated and backtick-adjacent duplicates, plus a sole malformed label); its command is covered by the existing Feature tests entry (`verify-revise-loop.test.sh`).
- **R31 — the plan must still resolve to the accepted path after every child call.** `check_postconditions` only tested `[ -f "$PLAN_ABS" ] && [ -r "$PLAN_ABS" ]`, which follows symlinks: a revise that replaced the plan with a symlink to a readable plan outside the worktree (or swapped a parent directory for a symlink) passed the check, and later iterations reviewed the external plan, bypassing the preflight `validate_plan_path` containment rule. After each child call the plan is now re-resolved the same way (`cd -P` of its directory plus the basename, no `realpath`), the plan itself must not be a symlink, and the result must equal the accepted `PLAN_ABS` (which is inside the worktree); otherwise the loop stops through the postcondition-failure path (exit 2, "no longer resolves to the accepted path"). Regression test: `test_plan_canonical_postcondition` (symlink swap, parent-directory symlink, and a regular-file replacement at the same path that must still pass); its command is covered by the existing Feature tests entry (`verify-revise-loop.test.sh`).
- **R32 — fenced code blocks are ignored when extracting test commands.** `extract_test_commands` tracked no Markdown fence state, so a column-zero `## Test Commands` line (or a `- **Feature tests:**` / `- **Full suite:**` entry) inside a fenced block (``` or ~~~) was treated as real: a plan quoting an example of the expected format failed preflight with "appears more than once", and if the example was the only match its commands became the test gate. The awk pass now tracks fence state (opening fence of 3+ backticks or tildes at column zero, optionally indented up to 3 spaces; closed by a fence of the same character and at least the same length) and skips every line inside a fence for section and entry recognition. Regression test `test_extract_ignores_fenced_examples` covers both cases: fenced example plus real section (accepted, real commands used) and fenced example as the only section (rejected as missing).
- **R33 — a Test Commands entry's trailing text must be a complete parenthesized annotation.** The trailing-text check in `extract_test_commands` only required the text after the last backticked command to start with `(`, so `` `npm test` (unit tests) && npm run integration `` passed validation while `npm run integration` was silently dropped, letting a run succeed without the full intended gate. The check now requires the whole remainder (after trimming) to be exactly one parenthesized annotation: it starts with `(`, ends with `)` (optionally followed by a single final `.`, which the repo's own plans use), and contains no further backtick, so that anything after the closing parenthesis (or a second annotation followed by other text) is rejected with the existing "unexpected text after test command" style error. Regression test `test_extract_rejects_incomplete_annotation` covers: `` `cmd` (note) `` accepted; `` `cmd` (note) && other `` rejected; `` `cmd` (unclosed `` rejected.
- **R34 — plan symlink resolution preserves trailing newlines in the link target.** `validate_plan_path` read `readlink "$target"` through command substitution, which strips all trailing newlines, so a symlink pointing at a file whose name ends in a newline was resolved to the otherwise identical newline-free sibling and that plan was accepted and run instead of rejecting the disallowed target. The read now appends a marker inside the substitution (`link=$(readlink "$target"; printf x)`) and strips only the marker, as `resolve_tmpdir` does, and the raw link target is checked against the same allowed-character set as the supplied path (a newline or any other disallowed character is refused with status 2 and a reason) before it is used to build the next path. Regression test `test_plan_symlink_target_trailing_newline` covers a symlink to `PLAN.md<newline>` with a newline-free sibling present (must be refused) and a normal symlink (must still resolve as before).
- **R35 — a Test Commands entry's trailing annotation is exactly one parenthesized note.** R33 only required the trailing text to start with `(` and end with `)` (optionally `.`), so `` `a` (note) && b (x) `` and `` `a` (note) ; b (x) `` still passed preflight and `&& b` / `; b` were silently dropped. `extract_test_commands` now rejects any trailing text in which a `)` is followed by anything other than an optional final `.`, so only a single parenthesized note (with no `)` before its end) is accepted. Regression test: extend `test_extract_rejects_incomplete_annotation` with `` `a` (note) && b (x) `` and `` `a` (note) ; b (x) `` (both → status 2). This is a deliberate decision: exactly one note, so the earlier R33 case `` `a` (one) (two) `` (previously accepted as one span) is now rejected and its assertion was updated.
- **R36 — fenced code blocks are ignored when extracting manual checks.** `extract_manual_checks` tracked no Markdown fence state (R32 fixed only `extract_test_commands`), so a `## Manual verification` heading inside a fenced block (``` or ~~~) before the real section was returned instead of the real checks, and a `## ` line inside a fence within the real section truncated it. `extract_manual_checks` now uses the same fence tracking as `extract_test_commands`: fenced lines never start, end or truncate the section, and lines inside a fence within the real section are kept in the output. Regression tests: a fenced example heading before the real section, and a fenced `## ` line inside the real section.
- **R37 — the intent-to-add transition check runs a bounded number of passes.** `manifest_verify_transition` looped over every `??` candidate and, per candidate, ran about nine grep/awk/wc passes over both manifests (quadratic: 100k tracked files with 1k new files meant ~2e9 record inspections and thousands of forks). The per-candidate loop is replaced by one awk pass over the candidate list, the before manifest and the after manifest: it loads only candidate-keyed `S`/`W`/`I` records into awk arrays and, in `END`, applies exactly the previous acceptance rules (one `S` record per side, `S _A` present after, identical non-empty `W` record set on both sides, no `I` record before and exactly one after matching `100644`/`100755`/`120000` with the empty blob at stage 0, a `120000` entry only while the worktree record is a symlink), writing the accepted records to the same `.rb`/`.ra` pattern files. Paths and the empty-blob hash are compared as strings and passed through `ENVIRON`; an awk failure fails closed (status 1). Ternary-with-`in` expressions are avoided for portability across awk implementations. Regression test `test_manifest_transition_bounded_processes` shims `grep` and `awk` on PATH with counting stubs and asserts the launch count for 5 and 60 registered files is identical and at most 6, that both are accepted, and that one edited file among 60 `-N` files is still rejected.
- **R38 — a pending interruption cancels the issue-log commit.** `update_issue_log` checks `FIN_PENDING` immediately before the atomic `mv -f`; if an interruption is pending it removes the temp file, leaves the original log byte-identical and returns without committing (the caller then finalizes as interrupted with `issue log: unchanged`). Previously a signal received while the replacement file was being built was only recorded, and the rename still ran, so the run reported "interrupted" after the new outcome was committed. Regression test `test_issue_log_signal_before_commit_keeps_log` (in `verify-revise-loop.test.sh`, covered by the existing Feature tests entry): a signal delivered while the replacement is built leaves the log byte-identical, no temp file behind, exit 130/143.
- **R39 — an interruption received while the stop record is written still decides the exit code.** `finalize` re-checks `FIN_PENDING` after `record_stop` and `cleanup_resources` and before printing `SDD-LOOP-EXIT`: if a signal arrived in that window, the exit code becomes 130 (INT) or 143 (TERM), consistent with the existing interruption mapping, instead of the original code (e.g. 0). Where possible the stop record notes the interruption (a short appended line is acceptable; a failure to append must not change the code). Exactly one `SDD-LOOP-EXIT` line is still printed. Regression test `test_finalize_signal_during_stop_record` (in `verify-revise-loop.test.sh`, covered by the existing Feature tests entry): a signal delivered during `record_stop` and one during `cleanup_resources` in a run that would otherwise exit 0 produce exit 130/143 and one EXIT line.
- **R40 — manifest output paths keep literal backslashes.** `_vrl_manifest_body` passed the `raw` and `gl` output paths (derived from `TMP_DIR`) to awk through `-v`, which interprets backslash escape sequences, so a valid `TMPDIR` containing a literal `\t` made awk write to a different path than the shell created and fingerprinting failed. The paths are now exported to awk through environment variables and read with `ENVIRON`, as `manifest_verify_transition` already does; no other `-v` assignment in the script may carry a path or other user-controlled string. Regression test `test_manifest_tmpdir_with_backslash` (in `verify-revise-loop.test.sh`, covered by the existing Feature tests entry): `write_manifest` succeeds, with an identical manifest, when `TMPDIR` contains a literal backslash followed by `t` (and `n`).
- **R41 — issue-log heading detection ignores fenced code blocks.** `_vrl_count_headings` and `update_issue_log` treated every literal `## Verification` / `## ` line as a real section boundary, even inside a fenced Markdown block, so a fenced example containing `## Verification` (with no real section) was accepted and overwritten together with the content up to the next `## ` line, and a fenced `## ` line inside the real Verification section ended it early and left stale content behind. Both now track fence state with the same rules as `extract_test_commands` / `extract_manual_checks` (a line of up to 3 spaces of indent followed by 3+ backticks or tildes opens a fence; it closes on the same character, at least as long, with only whitespace after; a backtick fence info string may not contain backticks); lines inside a fence are never headings, they are copied through unchanged (or counted as section body when inside the real section). Regression tests (in `verify-revise-loop.test.sh`, covered by the existing Feature tests entry): `update_issue_log` on a log with a fenced `## Verification` example and a real section replaces only the real section and keeps the fenced example byte for byte; on a log whose only `## Verification` is fenced it fails closed (rc 2, log unchanged); a fenced `## Notes` line inside the real section does not end it (no stale lines remain after the update); `_vrl_count_headings` ignores fenced headings.
