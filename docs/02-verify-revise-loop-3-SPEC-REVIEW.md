# Spec Review Log: verify-revise-loop
Act 1 (brainstorming) complete — spec locked with user. MAX_ROUNDS=5.

## Round 1 — Codex
# Adversarial review — verify-revise-loop

**The architecture is reasonable, but the spec is not ready for implementation planning.** It contains several paths to false success, indefinite execution, unintended repository changes, and misleading reports.

I checked the existing `verify`, `revise`, and `plan` skills, the actual `run-tests.sh` implementation, and the [Claude Code CLI reference](https://code.claude.com/docs/en/cli-reference).

## P0 — Critical blockers

| # | Flaw | One-line fix |
|---|---|---|
| 1 | **Unbounded test execution.** The claim that the runner has its own timeout mechanisms is false. `run-tests.sh` waits indefinitely for a running command. Stall detection belongs to the `Monitor` workflow being removed. One hanging test defeats overnight operation. | Add a separate configurable test timeout with process-tree termination and exit 2. |
| 2 | **Contradictory PASS semantics.** Existing `verify` treats Codex findings as advisory. A `PASS` accompanied by `P1` is therefore possible, and the script accepts it despite the stated blocking rule. | Reject `PASS` containing any blocking issue as a protocol error. |
| 3 | **Malformed findings can produce false success.** A malformed `P1` line alongside a valid `P3` line gets silently discarded, potentially converting a blocking REVISE into success. | Reject every malformed reserved-prefix line and validate the entire response before evaluating success. |
| 4 | **Unrestricted unattended execution.** `bypassPermissions` gives model-controlled agents broad authority while processing potentially untrusted repository contents, review findings, and instructions. | Require an explicitly trusted execution environment with isolated credentials, restricted filesystem access and appropriately limited network access. |
| 5 | **Model-editable shell commands.** Revise can rewrite the plan, after which the script executes its new commands through `bash -c` without independent authorization or validation. | Define a trusted command policy and reject unauthorized changes to executable commands, especially replacement of the full suite. |
| 6 | **No protection for existing developer changes.** Dirty trees are accepted while revision agents may edit or commit files containing unrelated work. Fingerprinting detects changes only after they happen. | Require a clean worktree for unattended operation or provide an isolated worktree with an explicit policy for importing existing changes. |
| 7 | **Core execution contract remains unproven.** Skill invocation, plugin precedence, session resumption and nested execution are foundational dependencies currently deferred to manual verification. Stubs cannot establish them. | Make a real end-to-end feasibility spike a prerequisite for locking the implementation design. |

## P1 — Correctness and reliability

### Loop semantics

| # | Flaw | One-line fix |
|---|---|---|
| 8 | **Initial PASS can bypass deterministic testing entirely.** The first verify can return PASS without the script ever executing the declared tests. | Require a successful test run against the current implementation before returning exit 0. |
| 9 | **Progress fingerprint misses untracked file contents.** Editing an existing untracked file without changing its path can leave both porcelain status and `git diff HEAD` unchanged. | Include content hashes of relevant untracked files in the fingerprint. |
| 10 | **Progress can be entirely administrative.** Editing only the plan or issue log, or creating an empty commit, satisfies the fingerprint requirement without fixing anything. | Distinguish implementation/test changes from administrative changes and record which class produced progress. |
| 11 | **Revise may legitimately fix zero issues.** Existing `revise` investigates findings and may classify all of them as NOT REAL. The proposed loop has no meaningful outcome for that case. | Define a distinct stop reason for zero confirmed defects and report dismissed findings. |
| 12 | **Revision counts are unchecked.** `SDD-LOOP-REVISED: 99 2` or `0 0` could be accepted despite an earlier list of five findings. | Require nonnegative integers, `fixed ≤ total`, and consistency with the findings handed to revise. |
| 13 | **P3 handling is ambiguous during mixed revisions.** The script ignores P3 for stopping, but resumed revise processes all findings, potentially expanding scope and cost. | Explicitly specify whether mixed revisions address blocking findings only or all findings. |
| 14 | **Repetition can stop a successful sequence of fixes.** Two different P1 defects in the same file produce identical keys even when the previous defect was fixed. This is acknowledged, but the report cannot distinguish the cases. | Include a stable issue identifier or normalized title in the repetition key, or label the stop as suspected repetition. |
| 15 | **Oscillation is undetected.** A→B→A→B continues until MAX despite an obvious cycle. | Compare against previous blocking sets within the run and report recurring cycles. |
| 16 | **The reviewed branch can change mid-run.** The starting branch check does nothing if a user or agent subsequently switches branches or detaches HEAD. | Revalidate branch identity and repository root before every mutating step and after every external call. |
| 17 | **Detached HEAD and unborn branches are unspecified.** Neither necessarily matches `main` or `master`, yet fingerprinting and review scope require a valid branch and HEAD. | Require a named branch, valid HEAD and resolvable review base during preflight. |

### Git, locking and reports

| # | Flaw | One-line fix |
|---|---|---|
| 18 | **The lock is worktree-local.** `git rev-parse --git-dir` identifies different directories for linked worktrees, contradicting the same-repository exclusion guarantee. | Use `git rev-parse --git-common-dir` for repository-wide locking or explicitly define worktree-local concurrency. |
| 19 | **Stale locks survive crashes.** `SIGKILL`, power loss and machine crashes bypass traps, permanently blocking subsequent runs. | Store ownership metadata and define safe stale-lock detection and recovery. |
| 20 | **Lock cleanup ownership is unspecified.** An unconditional EXIT trap installed before successful acquisition could remove another process's lock. | Register cleanup only after acquisition and remove only the lock owned by the current run. |
| 21 | **`.git/info/exclude` fails in linked worktrees.** `.git` is commonly a file there. | Resolve the exclusion file through `git rev-parse --git-path info/exclude`. |
| 22 | **The wildcard exclusion is unnecessarily broad.** `*-VERIFY.md` permanently hides unrelated legitimate files anywhere in the repository. | Store reports outside the working tree or exclude only the exact root-relative report filename. |
| 23 | **Ignoring does not protect tracked reports.** A pre-existing tracked report remains visible to Git and can contaminate review, fingerprinting and commits. | Reject tracked report destinations before writing anything. |
| 24 | **Report destinations can be symlinks.** Appending to a predictable repository-controlled path can modify an unrelated file. | Require a safe regular-file destination in a trusted directory and reject symlinks. |
| 25 | **Report writes are assumed infallible.** Disk exhaustion, permission errors or filesystem failures could allow unattended changes without an audit trail. | Check every report write and stop with exit 2 if durable reporting fails. |
| 26 | **Report identity is ambiguous.** Different plans in different directories with identical basenames share the same report. | Derive report identity from the canonical repository-relative plan path. |
| 27 | **Relative plan paths break after `cd`.** Launching from `docs/` with a local filename changes its meaning when the script moves to the repository root. | Resolve the plan against the original cwd before changing directories and require it to remain inside the target worktree. |

### Process supervision

| # | Flaw | One-line fix |
|---|---|---|
| 28 | **Process-group termination is insufficient for the existing runner.** `run-tests.sh` uses `set -m` and creates separate command process groups. Killing the runner group does not necessarily kill its active test command. | Signal the runner first, allow its cleanup trap to finish, and explicitly verify descendant termination before releasing the lock. |
| 29 | **The interruption contract overpromises SIGINT.** Background shells may inherit ignored SIGINT, a limitation already documented in the existing revise skill. | Define TERM as the supported background cancellation mechanism and test INT separately for foreground execution. |
| 30 | **Watcher lifecycle is unspecified.** A watcher left alive after normal completion can later signal an unrelated reused process group. | Cancel and reap every watcher on every completion path before starting another call. |
| 31 | **Timeout and completion can race.** A call finishing at the deadline may emit valid markers while the watcher simultaneously records a timeout. | Define a single authoritative completion state and give confirmed timeout precedence over parsed output. |
| 32 | **Background execution durability is assumed.** Closing Claude Code, terminating its parent session or restarting the machine may end the job or lose its completion notification. | Define the supported lifetime of background runs and document direct terminal execution for independent overnight operation. |

## P1 — Integration with existing skills

These are concrete discrepancies with the repository.

| # | Flaw | One-line fix |
|---|---|---|
| 33 | **Lost test coverage.** Existing `revise` Step 3 includes every automated per-task verification command, with duplicates removed. The new script extracts only the two summary entries. | Preserve the existing coverage contract or explicitly require and validate complete aggregation in `## Test Commands`. |
| 34 | **Lost command validation.** Existing `revise` rejects empty commands, placeholders, unresolved `TO CONFIRM` values and ambiguous expected-failure commands. Backtick extraction alone accepts several of these. | Reproduce the current command validation contract in the script. |
| 35 | **The plan producer does not guarantee the parser's grammar.** `plan/SKILL.md` describes a command or short list without guaranteeing the exact single-line, backtick-delimited representation required here. | Update the plan generation contract and add representative compatibility fixtures. |
| 36 | **Missing manual verification checks.** Existing revise reports manual checks after successful tests. The new workflow silently loses them. | Include outstanding manual checks in the report and completion summary. |
| 37 | **Skipped Step 3 leaves Step 4 inconsistent.** Existing revise Step 4 expects actual test results and recommends a subsequent action, neither of which fits the proposed loop response. | Explicitly replace revise Steps 3–4 in loop mode with the machine-readable completion response. |
| 38 | **An issue log may claim discrepancies remain after successful completion.** A P3-only REVISE remains a REVISE in verify Step 6, while the script exits successfully. | Define a consistent issue-log status for accepted non-blocking findings. |
| 39 | **Missing agent dependencies.** Checking `claude` and `codex` does not establish availability of `feature-dev:code-reviewer` or other agents and skills used by the existing workflow. | Treat unavailable required agents, failed dispatches and incomplete reviews as explicit loop errors. |
| 40 | **`--loop` collides with existing revise arguments.** Manual revise accepts arbitrary pasted problem descriptions, potentially including the literal `--loop`. | Recognize loop mode only through a precisely defined invocation grammar. |

## P2 — Ambiguities and missing requirements

| # | Flaw | One-line fix |
|---|---|---|
| 41 | **Numeric argument validation is undefined.** Zero, negative numbers, missing values, overflow and duplicate flags have no specified outcome. | Accept bounded positive decimal integers and reject malformed, duplicate or unknown arguments with exit 2. |
| 42 | **Whitespace in issue keys is unsupported.** Valid repository paths can contain spaces, making the key/title boundary ambiguous. | Use structured JSON findings or an explicitly reversible key encoding. |
| 43 | **Combining stdout and stderr weakens the protocol.** Diagnostic messages can introduce duplicate, misleading or malformed markers. | Parse stdout exclusively and capture stderr separately for bounded diagnostics. |
| 44 | **The last-line requirement is unenforced.** The spec requires terminal markers but only describes counting matching lines anywhere in the output. | Require the verdict or revised marker to be the final nonempty stdout line. |
| 45 | **Temporary-file handling is unspecified.** Review outputs may contain proprietary source code, and abandoned files can accumulate overnight. | Use a private `mktemp` directory with restrictive permissions and guaranteed cleanup on normal and trapped exits. |
| 46 | **Precondition failures can produce stale summaries.** If the script exits before creating a new run section, refine may summarize yesterday's successful run. | Generate a unique run ID before launch and summarize only a matching report section. |
| 47 | **Completion notifications can race subsequent runs.** Another run may acquire the lock before the previous notification is handled, making the last report section incorrect. | Correlate completion events with the originating run ID instead of selecting the latest section. |
| 48 | **Remaining issues are unknowable after an unverified revision.** A timeout or test failure after revise leaves only the previous verify's findings available. | Distinguish last verified findings from current unverified changes in reports and summaries. |
| 49 | **macOS compatibility is underspecified.** Avoiding GNU `timeout` alone does not establish compatibility with macOS's system Bash or available hashing utilities. | Declare minimum Bash and utility requirements and test on the supported Linux and macOS environments. |
| 50 | **The error taxonomy is incomplete.** Git failures, UUID generation failures, malformed runner output and failed command extraction have no consistently specified report fields. | Define a common failure record containing phase, reason, underlying exit status and bounded diagnostics. |

## Simpler alternatives

Four design changes would eliminate a substantial portion of the complexity.

1. **Store reports under Git's administrative directory.** This removes the exclusion-file mutation, wildcard pollution, tracked-report conflicts and most fingerprint contamination.

2. **Use a structured response contract.** Claude Code exposes JSON output and JSON schema options in its [CLI reference](https://code.claude.com/docs/en/cli-reference). Validate their compatibility with these skills in the feasibility spike. This could eliminate much of the fragile line-oriented parsing.

3. **Make the existing test runner responsible for test deadlines.** Add an optional timeout to its existing process-management machinery, preserving current behavior by default. Avoid duplicating process supervision in two scripts.

4. **Make the shell script the sole authority for outcomes.** Skills report findings and actions. The script determines blocking status, validates consistency, enforces limits and writes the definitive result.

## Minimum acceptance tests missing from the spec

The proposed stub-based approach is appropriate for deterministic behavior, but the spec needs explicit coverage requirements.

- PASS with a blocking issue, malformed blocking issue alongside P3, duplicate markers and valid markers with nonzero process exit.
- Initial PASS with failing tests, hanging tests and tests spawning child processes.
- Interrupted verify, interrupted revise, interrupted runner and timeout immediately before normal completion.
- Concurrent acquisition, failed acquisition without removing another lock, stale lock and linked worktrees.
- Dirty tracked files, untracked content-only changes, administrative-only changes and branch changes during execution.
- Invalid plan commands, duplicate sections, unresolved placeholders and regression commands added during revise.
- Existing report followed by a failed precondition, delayed notification and a subsequent run.
- Manual verify/revise behavior without `--loop`.
- A separate real integration smoke test covering skill resolution, installed-plugin conflicts, session continuity, required subagents and nested invocation.

## Recommendation

Reopen the locked spec before planning. The most consequential defects are the **unbounded test runner, contradictory success criteria, unrestricted execution against mutable repository content, and unverified Claude integration contract**.

The accepted tradeoffs around coarse repetition detection, iteration counting and stopping on test failure are defensible. They do not compensate for those blockers.

No files were modified.

VERDICT: REVISE
### Claude's response
Accepted (spec revised): 1 (`--test-timeout`, runner signaled with TERM then group KILL), 2/3 + alt 4 (script is sole authority; whole-response validation; PASS with blocking lines = protocol error), 5 (full-suite command frozen at start), 7 (feasibility gate as first plan task, with fallback/reopen rules), 8 (final test gate before exit 0), 9 (untracked content hashed), 11 (`fixed = 0` → "no confirmed defects"), 12/13 (count validation; revise addresses blocking issues only), 15 (compare against all earlier sets → oscillation), 16/17 (named branch, valid HEAD, base resolvable; root/branch re-checked after every call), 18–25 (git-common-dir lock with PID + stale reclaim, owner-only cleanup, `--git-path info/exclude`, exact root-anchored exclude, tracked/symlink/non-regular report refused, checked writes), 27 (plan path resolved before `cd`), 28–31 (TERM child then KILL group, TERM as supported background cancel, watcher reaped, timeout precedence), 32 (session lifetime documented; terminal command for overnight), 34 (revise Step 1 command validation reproduced), 35 (fixtures from real plans), 36 (manual checks in stop record), 37 (revise Steps 3–4 replaced in loop mode), 38 (P3-only REVISE → `Verified` in loop mode), 39 (failed subagent dispatch → ERROR), 40 (exact loop-mode argument grammar), 41–50 (argument validation, `%20` in keys, stdout-only parsing, final-line markers, private temp dir, run-id correlation via `SDD-LOOP-RUN:`, unverified-changes note, `git hash-object` for hashing, structured stop record).
Partially accepted: 4 (bypassPermissions is a user constraint; added trusted-repo warning + safety checks, no sandboxing), 14 (coarse key kept per user decision; stop labeled "suspected repetition"), 6 (dirty tree stays allowed per user decision; starting status and per-revise diff --stat recorded).
Rejected: 10 (plan/log-only changes may legitimately resolve PLAN issues; next verify judges), 26 (plan names are unique by the sdd naming scheme), 33 (Feature tests is by plan contract already the union of per-task commands), alt 1 (user wants the report in the repo root), alt 2 (line markers kept: stub-friendly; strict validation addresses fragility), alt 3 (no change to run-tests.sh; timeout lives in the loop script's watcher).

## Round 2 — Codex
# Adversarial re-review — verify-revise-loop

**The revision resolves most of the original objections.** The architecture is substantially better, and most remaining problems can be addressed through localized specification changes.

However, several material correctness issues remain, including a control-flow bug that bypasses safety checks, a race in stale-lock recovery, and a mismatch between the intended and actual test coverage.

## 1. Status of previous findings

| Area | Status | Assessment |
|---|---|---|
| Unbounded test execution | ✅ Resolved | Dedicated test timeout introduced. |
| Contradictory PASS semantics | ✅ Resolved | Blocking findings override the verdict. |
| Malformed protocol responses | 🟡 Partial | Verify validation improved, revise validation remains asymmetric. |
| Unrestricted permissions | ✅ Accepted risk | Explicit user constraint and documented trust model. |
| Model-editable commands | 🟡 Partial | Full suite frozen, Feature command removal remains possible. |
| Dirty working tree | ✅ Accepted risk | Explicit user decision, although reporting still needs improvement. |
| Unproven Claude integration | ✅ Resolved for planning | Feasibility gate is an appropriate first implementation task. |
| Initial PASS without tests | ✅ Resolved | Final test gate covers iteration one. |
| Untracked file fingerprinting | ✅ Resolved | Content hashes included. |
| Administrative-only progress | ✅ Accepted tradeoff | Legitimate PLAN fixes justify this decision. |
| Zero confirmed defects | ✅ Resolved | Explicit stop condition. |
| Revision counts and P3 handling | ✅ Resolved | Blocking-only contract established. |
| Repetition and oscillation | ✅ Resolved | Historical comparison and qualified stop reason. |
| Repository identity checks | 🟡 Partial | Checks exist but can be bypassed by the specified control flow. |
| Worktree-aware locking | 🟡 Partial | Correct lock location, unsafe stale-lock recovery. |
| Report safety | 🟡 Partial | Several edge cases remain. |
| Process supervision | 🟡 Partial | Runner cooperation improved, descendant cleanup remains incomplete. |
| Test coverage preservation | 🟡 Partial | Depends on a stronger plan-format guarantee than currently exists. |
| Manual verification checks | 🟡 Partial | Extraction algorithm remains ambiguous. |
| Argument validation | ✅ Resolved | Bounds and error behavior specified. |
| Run identity and stale summaries | ✅ Resolved | Explicit run identifiers address both races. |
| Background-session durability | ✅ Resolved | Supported lifetime clearly documented. |
| Platform compatibility | ✅ Resolved for planning | Linux and macOS Bash 3.2 explicitly targeted. |

I would not reopen the accepted decisions around dirty worktrees, coarse repetition keys, unrestricted permissions, or stopping on failed tests.

## 2. P0 — Remaining blockers

### P0-1. Safety checks are bypassed by the specified control flow

Step 8 says safety checks happen after every Claude call. The actual iteration sequence contradicts that requirement.

Consider:

1. Verify changes the branch or modifies the Full suite command.
2. Verify returns PASS.
3. Step 3 jumps directly to Step 9.
4. The script runs tests and potentially exits successfully.

Likewise, repetition, max iterations, zero confirmed defects and no-progress stops occur before Step 8.

More seriously, a verify that changes branches and returns REVISE can cause the subsequent revision to modify the wrong branch before the safety check runs.

**Fix:** Make repository identity and Full suite validation an unconditional postcondition of each Claude invocation, before parsing outcomes, branching, stopping or launching another child.

### P0-2. Stale-lock reclamation breaks mutual exclusion

Two processes can simultaneously observe a dead PID:

```text
A reads stale lock
B reads stale lock
A removes stale lock
A acquires new lock
B removes A's new lock
B acquires new lock
```

Both loops now run against the same repository.

There is also a window between `mkdir` and writing the PID during which another process encounters a lock with missing metadata.

**Fix:** Either serialize stale-lock reclamation with a separate atomic recovery mechanism or, more simply, refuse stale and incomplete locks with explicit manual recovery instructions.

### P0-3. Feature test coverage can silently shrink

The Full suite is protected, but nothing prevents revise from replacing:

```markdown
- **Feature tests:** `bash regression.sh` `bash integration.sh`
```

with:

```markdown
- **Feature tests:** `true`
```

This can happen through an accidental plan rewrite, even in a completely trusted repository.

The full suite may not include those particular checks. The loop can therefore report success after losing the exact regression coverage it was supposed to preserve.

This is separate from the accepted risk of adding model-generated commands.

**Fix:** Require each post-revise Feature command set to be a superset of the previous accepted set, allowing additions while rejecting silent removal or replacement.

### P0-4. The issue log can declare success before the final test gate

Verify Step 6 writes `Verified` for a P3-only REVISE. Existing PASS behavior also updates the issue log.

The following sequence is possible:

```text
Verify: PASS
Issue log: Verified
Final tests: FAIL
Loop: exit 1
```

The persistent issue log now contradicts the authoritative loop outcome. This matters because downstream skills and developers may consume the log without reading the loop report.

**Fix:** Defer successful issue-log status updates until the final test gate passes, or use an explicit pending-tests status until then.

## 3. P1 — Correctness and reliability

| # | Flaw | One-line fix |
|---|---|---|
| 1 | **HEAD identity is ambiguous.** Step 8 says a named-branch HEAD must remain unchanged, while progress explicitly includes HEAD changes and revisions may create commits. | Require the same symbolic branch with a valid HEAD and explicitly permit new commits created by revise. |
| 2 | **Tests can change repository state.** A passing test command can modify tracked files, switch branches or rewrite the plan after the last verification. | Revalidate repository identity and protected inputs after every runner call and refuse final success if reviewed implementation files changed. |
| 3 | **Revise protocol validation is weaker than verify validation.** Two `SDD-LOOP-REVISED:` lines, with a valid one last, satisfy the stated final-line rule. | Require exactly one revised marker and reject every other malformed or unexpected reserved-prefix line. |
| 4 | **Partial revision outcomes are undefined.** `2 5` might mean three dismissed findings, three failed fixes or three abandoned investigations. | Require every blocking issue to be classified as fixed or NOT REAL, with any unresolved or failed investigation producing ERROR. |
| 5 | **Revised commands are validated too late.** An invalid Feature section can be concealed by a zero-fixed or repetition stop before Step 9. | Validate the complete current test-command contract immediately after every Claude call. |
| 6 | **`git diff --stat` cannot reconstruct a previous dirty worktree from a fingerprint.** A hash is not a diffable snapshot, and ordinary `git diff --stat` also misses committed changes. | Define a temporary pre-revise content snapshot or replace the promised diffstat with a comparison of per-file content manifests. |
| 7 | **Starting porcelain status cannot distinguish existing edits from subsequent edits to the same file.** The spec overstates what the report proves. | Describe starting status as a list of initially dirty paths and explicitly disclaim line-level attribution. |
| 8 | **PID reuse defeats stale-lock detection.** An unrelated process can inherit the dead owner's PID. | Validate recorded process identity where supported or provide safe manual stale-lock recovery. |
| 9 | **The report exclusion is not guaranteed.** An overriding ignore rule can make the report visible despite `info/exclude`, and Git patterns treat some filename characters specially. | Escape Git ignore metacharacters and verify the resulting exclusion with `git check-ignore`. |
| 10 | **Report-path safety is checked only once.** An agent can replace the report with a symlink during execution, after which subsequent appends follow it. | Open and retain a validated append descriptor or revalidate destination identity before subsequent writes. |
| 11 | **Report identity remains basename-based.** Two plans in different directories with identical names share a report, and the specified run header omits the canonical plan path. | Record the canonical repository-relative plan path in every run header. |
| 12 | **Failures after START may leave no EXIT line.** Report-write failure and interruption handling do not explicitly preserve the stdout lifecycle contract. | Guarantee exactly one final `SDD-LOOP-EXIT` for every emitted START on every catchable termination path. |

## 4. P1 — Process supervision

### P1-13. Killing the direct Claude child can leave descendants running

The timeout procedure sends TERM to the child, then KILL to its process group after ten seconds.

Suppose Claude receives TERM, exits immediately, and leaves a subprocess running. The specification also requires the watcher to be killed and reaped immediately when the child ends.

Those two requirements conflict. The watcher may disappear before it kills the surviving descendants.

**Fix:** On cancellation or timeout, complete process-group cleanup independently of the direct child's termination, then reap the watcher.

### P1-14. The runner's hard-kill fallback cannot guarantee cleanup

I checked the existing `run-tests.sh`. It creates a separate process group for each test command and uses its TERM trap to terminate that group, with approximately five seconds of grace.

Your ten-second grace period accommodates normal cleanup.

However, if the runner is stopped, wedged or killed before its trap completes, killing the runner's process group does not necessarily terminate the separate test-command group.

**Fix:** Specify cooperative runner termination as the supported guarantee, test stopped and unresponsive runners, and explicitly document any residual orphan-process limitation if changing the runner remains out of scope.

### P1-15. The UUID fallback can read forever

The proposed fallback:

```bash
od -An -tx1 /dev/urandom
```

has no byte limit. `/dev/urandom` does not reach EOF.

If implemented literally, UUID generation hangs before the Claude timeout even begins.

**Fix:** Read exactly 16 random bytes and construct a valid UUID with the required version and variant bits.

### P1-16. Fingerprinting can hang or fail outside the timeout

The fingerprint hashes every untracked, non-ignored path.

Git can enumerate symlinks, and repositories may contain special filesystem entries. Blindly hashing paths can follow symlinks outside the repository or encounter unsupported file types.

Furthermore, the spec does not define the outcome of an individual hashing failure.

**Fix:** Hash regular files and symlink targets using explicit file-type handling, reject unsupported entries, and treat any incomplete fingerprint as exit 2.

## 5. P1 — Plan parsing and skill integration

### P1-17. OVERRIDE 9 does not establish the exact parser grammar

The existing `plan/SKILL.md` guarantees that Feature tests include automated verification commands. That resolves the conceptual coverage concern for compliant plans.

It does **not** fully guarantee the exact Markdown serialization required by this script.

The following reasonable representation could silently lose the second command:

```markdown
- **Feature tests:** `bash unit.sh`
  - `bash regression.sh`
- **Full suite:** `bash all.sh`
```

The first Feature line is valid, so the proposed parser accepts an incomplete command set.

**Fix:** Amend the plan-generation contract to require exactly one single-line Feature entry and one single-line Full entry, and reject ambiguous continuation or duplicate entries.

### P1-18. Manual-check extraction is still undefined

The specification describes manual checks as:

> lines from the plan's task steps that are not commands

Most task steps contain prose, implementation instructions, acceptance criteria and examples that are not manual tests.

The actual fixture `docs/01-test-runner-script-3-PLAN.md` has a dedicated `## Manual verification (after implementation, once)` section outside the task steps.

The proposed extraction rule could miss exactly the section it should report.

**Fix:** Define a dedicated manual-verification heading and extraction grammar, with an explicit fallback for older plans.

### P1-19. Paths containing spaces break the exact invocation grammar

The script accepts canonical paths inside the worktree without restricting directory names.

For example:

```text
docs/New Features/01-auth-3-PLAN.md
```

The resulting prompt contains more than the two tokens required by verify's loop grammar.

Shell quoting the entire prompt does not resolve its internal argument ambiguity.

**Fix:** Define a quoted path grammar shared by the script and skill, or explicitly reject unsupported plan paths during preflight.

### P1-20. The feasibility gate does not test the actual production invocation

The smoke commands omit several production details, particularly:

- Explicit `--session-id` creation.
- `--plugin-dir` on resumed invocation.
- Permission mode.
- Exact stdout protocol.
- Execution of the actual background launcher.

Additionally, the gate is scheduled before building the loop, when the new loop-mode skills may not yet exist.

**Fix:** Use a minimal instrumented throwaway plugin with recognizable markers and execute the exact production command lines, including a nested background launch.

### P1-21. The plugin fallback is incomplete

If `--plugin-dir` loses precedence, the fallback assumes an installed version of at least 1.10.0 is sufficient.

It does not specify what happens when:

- No marketplace version is installed.
- Several installations exist.
- The installed version cannot be determined.
- A newer installed plugin uses an incompatible protocol.

There is also a bootstrap problem when testing an unreleased 1.10.0 against an older installed version.

**Fix:** Require a demonstrably compatible resolved plugin and fail closed when its identity or supported loop protocol cannot be established.

## 6. P2 — Smaller ambiguities

| # | Flaw | One-line fix |
|---|---|---|
| 1 | Duplicate Feature or Full entries have undefined behavior. | Require exactly one entry of each kind. |
| 2 | Additional backtick segments on the Full line are silently ignored. | Reject ambiguous multiple command segments on the Full line. |
| 3 | `%20` collides with literal `%20` in filenames. | Escape `%` before encoding whitespace. |
| 4 | Decimal values such as `08` can trigger Bash octal interpretation. | Normalize validated numbers explicitly as base 10 before arithmetic. |
| 5 | The report's last 20 stderr lines may contain credentials, terminal controls or forged Markdown headings. | Sanitize control characters, bound bytes as well as lines, and render diagnostics as inert data. |
| 6 | A pre-existing `info/exclude` without a trailing newline can corrupt the appended exclusion. | Ensure a separating newline before adding the exact rule. |
| 7 | `refine` has no specified startup handshake timeout. | Bound waiting for START and distinguish startup timeout from child termination. |
| 8 | The report phase enum omits fingerprinting, locking and command validation. | Define their mapping to existing phases or add explicit phases. |
| 9 | The report mentions max as a possible unverified-revise stop, although max is evaluated before revise. | Remove that example and derive unverified status from actual completed steps. |
| 10 | The risks section says two feasibility outcomes can force reopening, while the gate lists three. | Correct the count or remove it. |
| 11 | The final report does not explicitly require the raw verify verdict anymore. | Record both the emitted verdict and the script's effective decision. |
| 12 | An existing report could be untracked but hard-linked to another file. | Reject multiply linked report destinations if maintaining the stated file-safety guarantee. |

## 7. Missing acceptance tests

The revised spec should explicitly require these cases in addition to the earlier test matrix.

| Scenario | Expected result |
|---|---|
| Verify switches branch and returns PASS | Exit 2, no tests launched |
| Verify switches branch and returns REVISE | Exit 2, no revise launched |
| Verify rewrites Full suite and returns PASS | Exit 2, altered command never executed |
| Revise removes an existing Feature command | Exit 2 |
| Final tests fail after verify PASS | Exit 1, issue log does not claim successful verification |
| Two processes simultaneously encounter a stale lock | At most one process enters the loop |
| Lock exists without PID metadata | Deterministic refusal or safe recovery |
| Revise prints two valid revised markers | Exit 2 |
| Claude exits on TERM while a descendant survives | Descendant cleanup completed before lock release |
| Runner is stopped during timeout | Defined cleanup and termination behavior |
| UUID generation reaches the `od` fallback | Valid UUID generated within bounded time |
| Existing dirty file is edited and committed during revise | Report identifies the changed file |
| Feature commands continue onto another Markdown line | Explicit rejection, no silently omitted command |
| Successful verification followed by tests modifying implementation | No unconditional success |
| Report write fails after START | Exit 2 and correlated EXIT marker |

## 8. Scope and simplification

Three simplifications would improve reliability without expanding the feature materially.

- **Refuse stale locks automatically.** Manual recovery after a crash is preferable to implementing an unreliable cross-platform lock-reclamation protocol.
- **Replace diffstat with a per-file change manifest.** The fingerprint already needs file-level information. Reusing it avoids reconstructing arbitrary dirty Git states.
- **Centralize child postconditions.** Every external call should pass through the same repository checks, timeout handling, cleanup and output validation before the state machine processes its result.

I would keep structured JSON, sandboxing, automatic test-failure repair and changes to `run-tests.sh` out of this iteration. They are unnecessary to resolve the principal remaining issues.

## Final assessment

The revised spec is close. The remaining blockers are concentrated in four areas:

1. Unconditional safety-check ordering.
2. Atomic lock recovery.
3. Preservation of existing test coverage.
4. Consistency between the issue log and final test outcome.

Resolve those, tighten process supervision and define the missing parser contracts. The remaining minor details can then reasonably move into implementation planning.

No files were modified.

VERDICT: REVISE
### Claude's response
Accepted (spec revised): P0-1 (one child wrapper; postconditions — branch/root, test-command contract, report safety — run before any parsing or decision, after every claude AND runner call), P0-2 + P1-8 (no automatic stale-lock reclamation: any existing lock → exit 2 with manual recovery command), P0-3 (Feature command set append-only; removal/replacement → exit 2), P0-4 (loop-mode verify and revise no longer touch the issue log; the script writes `## Verification` once at the stop from the authoritative outcome), P1-1 (same symbolic branch, new commits allowed), P1-2 (postconditions after runner; final gate requires the test run not to change the repo), P1-3 (exactly one revised marker), P1-4 (`SDD-LOOP-REVISED: <fixed> <not_real> <total>`, sum must match; unfinished investigation → ERROR), P1-5 (command validation in every postcondition), P1-6/P1-7 (per-path change manifest replaces diff --stat; dirty state recorded as a path list with explicit disclaimer), P1-9 (escaped exact rule + `git check-ignore` confirmation), P1-10 + P2-12 (report safety re-checked before every write, link count 1), P1-11 (canonical plan path in run header), P1-12 (exactly one `SDD-LOOP-EXIT` on every catchable termination), P1-13 (process group cleaned after every child, before the watcher is reaped), P1-14 (cooperative runner termination; orphan limitation documented and tested), P1-15 (`od -N16` with v4/variant bits), P1-16 (explicit file-type handling, symlinks never followed, hashing failure → exit 2), P1-17 (plan skill OVERRIDE 9 tightened: exactly one single-line entry each, no continuation lines; parser rejects violations), P1-18 (`## Manual verification` heading), P1-19 (whitespace in plan path refused), P1-20 (gate uses an instrumented throwaway plugin and the exact production command lines, incl. nested background start), P1-21 (fallback dropped: any gate failure reopens the spec), P2-1..P2-11 (exactly one entry/segment, `%25` before `%20`, base-10 normalization, sanitized bounded diagnostics in a code block, newline before the exclude rule, 120 s startup handshake in refine, phase enum extended, unverified-status example corrected, risk count fixed, raw verdict + effective decision recorded).
Rejected: none this round.

## Round 3 — Codex
# Adversarial re-review — verify-revise-loop

**The spec is substantially closer to approval.** All four blockers from the previous review have been addressed at the design level. However, the revised issue-log ownership and manifest design introduce several new correctness problems, including one requirement that is impossible to implement with the current protocol.

## 1. Previous findings

| Previous finding | Status |
|---|---|
| Safety checks bypassed by control flow | ✅ Resolved through centralized postconditions |
| Stale-lock reclamation race | ✅ Resolved through manual recovery |
| Silent removal of Feature commands | ✅ Resolved through append-only command sets |
| Premature issue-log success | ✅ Resolved through deferred updates |
| HEAD identity ambiguity | ✅ Resolved |
| Tests modifying repository state | 🟡 Partial — manifest coverage remains incomplete |
| Asymmetric protocol validation | ✅ Resolved |
| Partial revision outcomes | 🟡 Partial — counts are validated, identities are missing |
| Dirty-state diff reconstruction | ✅ Resolved through manifests |
| Report exclusion and destination safety | ✅ Resolved within the trusted-repository assumption |
| UUID fallback | ✅ Resolved |
| Process-group cleanup | ✅ Resolved within documented limitations |
| Plan command grammar | ✅ Resolved |
| Manual verification extraction | ✅ Resolved |
| Plan-path whitespace | ✅ Resolved |
| Feasibility gate realism | ✅ Resolved |
| Plugin fallback ambiguity | ✅ Resolved by removing the fallback |
| Startup handshake timeout | ✅ Resolved |
| Completion lifecycle markers | ✅ Resolved for the specified termination paths |

The accepted tradeoffs remain reasonable. I would not reopen them.

## 2. P0 — Material blockers

### P0-1. The script cannot identify which issues were fixed

The revised protocol communicates aggregate counts only.

Suppose verify reports three blocking defects:

```text
SDD-LOOP-ISSUE: P1 auth.ts Incorrect session expiration
SDD-LOOP-ISSUE: P2 auth.ts Missing null check
SDD-LOOP-ISSUE: DOD Tests Missing regression coverage
```

Revise returns:

```text
SDD-LOOP-REVISED: 2 1 3
```

The script knows two issues were fixed and one dismissed. It cannot determine which ones.

Nevertheless, the issue-log specification requires:

> a bullet per non-blocking P3 finding and per fixed issue

The coarse repetition keys cannot solve this because multiple findings may share the same type and key. Parsing the human-readable revised response would undermine the explicit protocol.

**Fix:** Assign each blocking finding an iteration-local ordinal and require one machine-readable `FIXED` or `NOT_REAL` disposition per ordinal, validating completeness and uniqueness before accepting the aggregate result.

### P0-2. The manifest can miss actual repository changes

The manifest records HEAD, paths and worktree content hashes. It does not record index contents, porcelain status codes or executable permissions.

Consider an initially dirty tracked file:

```text
Before final tests:
 M src/auth.ts    hash=A

After final tests:
M  src/auth.ts    hash=A
```

The test ran `git add src/auth.ts`. The index changed, but the path and worktree hash remained identical.

Likewise, changing executable permissions on an already dirty file may produce an identical manifest.

The final gate can therefore return success despite repository changes, contradicting its explicit requirement.

**Fix:** Include porcelain status codes, index blob IDs and modes, and worktree executable state in each relevant manifest entry.

### P0-3. Verify can modify the reviewed implementation and still produce a successful result

The final manifest baseline is recorded **after** verify returns.

A possible execution:

1. Verify reviews implementation A.
2. Verify or one of its subagents inadvertently edits the implementation to B.
3. Verify returns PASS.
4. The script records B as the baseline.
5. Tests pass without further changes.
6. The loop exits successfully.

Implementation B never received the review represented by the verdict.

The existing verification skill legitimately uses `git add -N`, so a naive prohibition on every index change would also break its intended behavior.

**Fix:** Compare implementation content before and after verify, reject unexpected content or HEAD changes, and explicitly permit verify's documented intent-to-add index registrations.

## 3. P1 — Issue-log integration

The new decision to transfer issue-log ownership to Bash deserves particular scrutiny. It introduces responsibilities previously handled by the model.

| # | Flaw | One-line fix |
|---|---|---|
| 1 | **Existing revision behavior is lost.** `revise/SKILL.md` Step 2c also updates `## What was built` when fixes affect files, models, routes or contracts that future issues depend on. The new script updates only `## Verification`. | Preserve the conditional `What was built` update in revise while deferring only verification status to the script. |
| 2 | **Final test failure can produce an empty discrepancy list.** If verify returns PASS and tests fail, there are zero blocking findings to include under `Discrepancies remain`. | Include the actual stop reason and failed test information whenever no blocking findings explain exit 1. |
| 3 | **Dismissed findings can be recorded as confirmed discrepancies.** When every issue is NOT REAL, the script exits 1 and writes the last blocking issues as discrepancies. | Label dismissed findings explicitly as rejected by investigation and pending developer adjudication. |
| 4 | **Successful issue-log updates can survive a subsequent report failure.** The log says `Verified`, but the final report write fails and the script exits 2, contradicting the rule that exit 2 leaves the log unchanged. | Define a commit order and rollback policy, or explicitly distinguish verification outcome from subsequent reporting failure. |
| 5 | **Interrupted script updates can truncate an existing issue log.** The specification does not require atomic replacement. | Write the updated log to a temporary file in the same directory, validate it, preserve permissions and atomically rename it. |
| 6 | **Malformed issue logs are undefined.** A missing or duplicated `## Verification` heading could cause unintended replacement of unrelated sections. | Require exactly one target section and fail without modification if the structure is ambiguous. |
| 7 | **Language requirements can regress.** Existing skills require English issue-log deliverables while user dialogue is Romanian; machine-readable finding titles have no specified language. | Require English machine-readable issue titles and disposition descriptions used in persistent documents. |

### Simpler alternative

Retain the current division of responsibility for semantic content:

- Revise updates `## What was built` when necessary.
- Revise emits structured per-issue dispositions.
- The script owns only the final `## Verification` status and corresponding bullets.

This preserves the existing skill's domain knowledge and keeps Bash responsible for deterministic operations.

## 4. P1 — Manifest and execution details

| # | Flaw | One-line fix |
|---|---|---|
| 8 | **Manifest serialization is ambiguous.** `<path> <hash>` cannot safely represent arbitrary Git filenames containing newlines, tabs or spaces without an explicit encoding. | Use deterministic NUL-delimited records or reversible path encoding throughout manifest generation and comparison. |
| 9 | **Porcelain rename records need special handling.** `git status --porcelain=v1 -z` can represent a rename with two paths, and its ordering differs from human-readable output. | Specify handling of both source and destination paths for rename and copy records. |
| 10 | **Untracked directories can trigger false fingerprint errors.** Default porcelain output can collapse untracked contents into a directory entry, which the manifest rejects as an unsupported file type. | Use `git status --porcelain=v1 -z --untracked-files=all` or exclude untracked entries from status and enumerate them exclusively through `git ls-files`. |
| 11 | **Dirty submodules appear as directories.** The current unsupported-file rule can prevent execution in repositories with modified submodules. | Define submodule handling explicitly or reject dirty submodules during preflight with a clear diagnostic. |
| 12 | **Git hashing can normalize content.** `git hash-object` on a pathname can apply configured clean filters, potentially concealing worktree byte changes. | Use `git hash-object --no-filters` for regular-file worktree fingerprints. |
| 13 | **Manifest equality depends on record ordering.** Combining multiple Git outputs without canonical ordering can produce differences unrelated to repository content. | Require deterministic ordering, unique path entries and explicit comparison of metadata fields. |
| 14 | **Interrupted revise can leave unreported changes.** The unverified-changes rule refers to a completed revise, but a killed revise may already have modified several files. | Mark changes as potentially unverified from the moment revise starts until a subsequent successful verification judges them. |
| 15 | **The append-only Feature set can change during verify or tests.** The wrapper accepts new commands from every child, although only revise is supposed to add regression commands. | Permit Feature-set growth only after revise and require exact equality after verification and runner calls. |
| 16 | **An indefinitely large numeric argument can overflow Bash arithmetic.** `10#$n` resolves octal interpretation but does not prevent integer wraparound. | Reject oversized decimal strings before arithmetic normalization and range checking. |

## 5. P2 — Remaining ambiguities

### P2-1. Report failure handling in `refine`

The script correctly promises an EXIT marker even when report writing fails. However, refine is instructed to read the matching report section for its summary.

That section may be missing, incomplete or lack a stop record.

**Fix:** If the matching section is missing or incomplete, summarize the EXIT marker and available stderr diagnostics without inferring an outcome from partial report content.

### P2-2. Missing EXIT after an uncatchable termination

A process killed with SIGKILL cannot emit its completion marker. The background task may still send a completion notification.

**Fix:** Treat a missing EXIT marker after task termination as abnormal termination, report the task's observed status and mention possible stale-lock recovery.

### P2-3. Non-blocking P3 scope in the final issue log

It is unclear whether successful completion records every P3 observed throughout the run or only those remaining in the final verification.

Historical P3 findings might already have disappeared incidentally.

**Fix:** Record only final-verification P3 findings as outstanding, retaining historical findings in the run report.

### P2-4. Review-base identity is not pinned

The script checks that a base exists, but each verify independently resolves it. An overnight fetch or branch update can change the review scope across iterations.

**Fix:** Record the initial base ref and commit and define whether subsequent base changes invalidate the run or are intentionally accepted.

### P2-5. Potential shell interpretation of the plan argument

Rejecting whitespace does not reject shell metacharacters. The `refine` invocation template still shows an unquoted `<plan>` argument.

**Fix:** Require safe shell quoting of every user-supplied argument in refine and its displayed terminal command.

### P2-6. Special whitespace in finding keys

Encoding spaces and percent signs does not cover valid paths containing tabs or newlines.

**Fix:** Encode every whitespace/control byte in machine-readable keys or specify an explicit unsupported-path policy.

## 6. Additional acceptance tests

These are the most valuable additions to the revised test plan.

| Scenario | Expected result |
|---|---|
| Three blocking issues, two fixed, one dismissed | Exact identities preserved in the issue log |
| Duplicate or missing issue disposition | Protocol error, exit 2 |
| Final tests stage an already dirty file | Repository mutation detected |
| Final tests change executable permissions on a dirty file | Repository mutation detected |
| Verify modifies implementation and returns PASS | Exit 2 |
| Verify performs only its documented `git add -N` | Accepted |
| Untracked nested directory containing ordinary files | Manifest succeeds |
| Rename with a filename containing spaces | Both affected paths handled correctly |
| Final verification PASS followed by test FAIL | Issue log describes the test failure |
| Every finding dismissed as NOT REAL | Issue log distinguishes dismissal from confirmed defects |
| Revise killed after modifying a file | Report warns about unverified changes |
| Runner adds a Feature command | Postcondition failure |
| Report write fails during finalization | Defined, consistent issue-log and completion behavior |
| Background task killed without EXIT marker | Refine reports abnormal termination |

## 7. Final assessment

The architecture is now sufficiently mature. There is no need for another broad redesign or expansion of scope.

I would require three corrections before implementation planning:

1. **Per-issue revision dispositions**, because aggregate counts cannot fulfill the issue-log requirements.
2. **A complete, deterministic change manifest**, because the current representation can miss real repository mutations.
3. **Verification integrity checks**, because the final test gate currently accepts implementation changes made during verification.

The remaining items are localized specification clarifications and implementation constraints.

No files were modified.

VERDICT: REVISE
### Claude's response
Accepted (spec revised): P0-1 (iteration-local ordinals on `SDD-LOOP-ISSUE`; revise emits one `SDD-LOOP-DISPOSITION: <n> FIXED|NOT_REAL <reason>` per blocking ordinal, validated for completeness/uniqueness and against the totals), P0-2 (manifest now covers the whole index via `ls-files -s`, porcelain XY codes with both rename paths, worktree content with `--no-filters`, and the executable bit), P0-3 (manifest snapshot before every verify; after verify only intent-to-add registrations may differ, anything else → exit 2), P1-1 + simpler alternative (revise keeps updating `## What was built`; the script owns only `## Verification`), P1-2/P1-3 (exit-1 log content: stop reason first, failed tests, dismissed issues labeled as pending developer decision), P1-4 (stop record → issue log → confirmation line ordering, with the one documented exception), P1-5 (atomic temp+rename preserving permissions), P1-6 (exactly one `## Verification` heading or no modification + exit 2), P1-7 (English titles/reasons required by the protocol), P1-8..P1-13 (NUL-delimited sorted records, rename/copy both paths, `--untracked-files=all`, dirty submodules refused, `--no-filters`, canonical ordering), P1-14 (unverified from the moment revise starts), P1-15 (Feature set may grow only after revise; exact equality after verify/runner), P1-16 (max 4 digits checked as strings), P2-1/P2-2 (refine handles missing/incomplete section and missing EXIT), P2-3 (only final-verify P3s in the log), P2-4 (review base ref+commit pinned; change → exit 2), P2-5/P2-6 (plan path restricted to `[A-Za-z0-9._/-]`, refine single-quotes arguments, keys percent-encode every byte outside that set).
Rejected: none this round.

## Round 4 — Codex
# Adversarial re-review — verify-revise-loop

**All three blockers from the previous review have been addressed.** The per-issue disposition protocol, expanded manifest and verification integrity checks resolve the fundamental design problems identified earlier.

The specification is close to implementation-ready. I found two remaining material correctness issues, several narrower integration problems and some implementation details that can reasonably be settled during planning.

## 1. Previous findings

| Previous finding | Status |
|---|---|
| Cannot identify fixed versus dismissed issues | ✅ Resolved through ordinal dispositions |
| Manifest misses staging and permission changes | ✅ Resolved for ordinary Git-visible changes |
| Verify can modify implementation before final tests | ✅ Resolved through pre/post verification manifests |
| Lost `What was built` updates | ✅ Resolved |
| Empty discrepancy list after failed final tests | ✅ Resolved |
| Dismissed issues recorded as confirmed defects | ✅ Resolved |
| Issue-log update and report-write ordering | 🟡 Partial — final outcome inconsistency remains |
| Interrupted issue-log writes | ✅ Resolved through atomic replacement |
| Malformed issue logs | ✅ Resolved |
| English persistent deliverables | ✅ Resolved |
| Arbitrary filenames in manifests | ✅ Resolved at the contract level |
| Rename and copy records | ✅ Resolved |
| Untracked directory enumeration | ✅ Resolved |
| Dirty submodules | 🟡 Partial — incorrect detection mechanism |
| Git content normalization | ✅ Resolved for fingerprinted worktree files |
| Deterministic manifest ordering | ✅ Resolved |
| Interrupted revision reporting | ✅ Resolved |
| Feature command growth outside revise | ✅ Resolved |
| Numeric overflow in CLI arguments | ✅ Resolved |
| Missing reports and completion markers | ✅ Resolved |
| Historical versus outstanding P3 findings | ✅ Resolved |
| Review-base pinning | 🟡 Partial — pinned and actual review bases can differ |
| Shell argument escaping | 🟡 Partial — validation occurs after shell interpretation |
| Whitespace in finding keys | ✅ Resolved |

## 2. P1 — Remaining material issues

### P1-1. The pinned review base can differ from the actual review base

The script records and pins a review-base ref and commit. However, loop-mode verify continues to execute its existing Step 1b algorithm independently.

The current `verify/SKILL.md` explicitly says:

> Try `git symbolic-ref --short refs/remotes/origin/HEAD` (strip the `origin/` prefix)

Suppose:

```text
origin/HEAD → origin/main
origin/main → commit A
main        → commit B
```

The script can pin `origin/main` at A while verify actually reviews against local `main` at B.

A subsequent update to local `main` changes the review scope without changing the pinned remote ref. All postconditions can pass despite different verification iterations reviewing different bases.

The reverse problem also exists if `origin/HEAD` changes its symbolic target while the previously pinned ref remains unchanged.

**Fix:** Define one canonical base-resolution algorithm shared by preflight and loop-mode verify, and require verify to report the actual resolved base ref and commit for comparison against the pin.

### P1-2. The report can record success when the authoritative outcome is failure

The issue-log finalization order remains internally inconsistent.

Consider an existing issue log containing duplicate `## Verification` headings:

1. Verify returns PASS.
2. Final tests pass.
3. The script writes the successful stop record with exit 0.
4. Issue-log validation fails.
5. The script appends an issue-log failure line.
6. The script exits 2.

The resulting report contains contradictory authoritative information:

```text
### Stop: success
exit code: 0
issue log: failed
```

Meanwhile, `refine` receives:

```text
SDD-LOOP-EXIT: <run-id> 2
```

The same inconsistency occurs if the issue-log rename fails.

This is distinct from the explicitly accepted case where the final report append itself fails.

**Fix:** Distinguish the provisional verification outcome from the definitive run outcome and write the authoritative stop reason and exit code only after issue-log finalization, with the stdout EXIT marker authoritative if reporting itself fails.

## 3. P1 — Additional integration problems

### P1-3. `git submodule status` does not detect all dirty submodules

The specification says:

> No submodule is dirty or uninitialized-but-modified (`git submodule status` shows no `+`/`-`/`U` prefix)

Those conditions are not equivalent.

According to the [Git submodule documentation](https://git-scm.com/docs/git-submodule), those prefixes indicate:

| Prefix | Meaning |
|---|---|
| `-` | Uninitialized submodule |
| `+` | Checked-out commit differs from the superproject index |
| `U` | Merge conflict |

A submodule can have modified tracked files or new untracked files while remaining checked out at the expected commit.

The prefix check will miss those modifications. Conversely, it rejects every uninitialized submodule, even when there are no modifications.

The manifest might subsequently catch some of these cases through the superproject's status, but that is not guaranteed by the specified precondition.

**Fix:** Explicitly check recursive submodule worktree dirtiness with ignore settings overridden, and separately define whether all uninitialized submodules are refused.

### P1-4. Single-quoting raw arguments in `refine` is insufficient

The script restricts plan paths to a safe character set. That is sensible.

However, `refine` constructs a shell command before the script can validate those arguments.

A user-supplied argument containing a literal single quote can terminate the quoted shell argument. The same applies to the command displayed for direct terminal use.

This affects both the path and `--max`.

**Fix:** Validate raw skill arguments against the allowed grammar before constructing either shell command, or apply proper shell escaping that handles embedded single quotes.

### P1-5. Intent-to-add exceptions need an explicit identification rule

The manifest records `git ls-files -s -z` entries and porcelain status.

An intent-to-add entry can share the empty-blob object ID with a genuinely staged empty file. The index object ID alone therefore does not prove that the registration was intent-to-add.

The exception must never allow ordinary staging under the guise of verify Step 1b.

**Fix:** Define the exact permitted porcelain and index transition for intent-to-add, including an empty-file fixture, and reject ordinary staging even when the blob is empty.

### P1-6. Failed-command reporting needs an additional runner contract

The issue log requires the runner's failed commands.

I checked the existing `run-tests.sh`. Its stdout failure summary contains:

```text
FAILED: <count> (ids in <run-dir>/results)
VERDICT: FAIL
```

It does not provide the complete failed command list directly. The script must read and interpret the runner's `results` file.

That file is a new integration dependency absent from the acceptance contract.

**Fix:** Specify how to locate, validate and parse failed entries from `<run-dir>/results`, including the fallback when the file is unavailable or malformed.

## 4. P2 — Narrow specification gaps

These are suitable for resolution during implementation planning.

| # | Flaw | One-line fix |
|---|---|---|
| 1 | Protocol ordinals and revision counts remain unbounded decimal strings despite CLI overflow protection. | Validate numeric marker fields against the observed issue count before arithmetic. |
| 2 | A one-record-per-path manifest cannot directly represent multiple index stages for an unresolved merge conflict. | Reject unresolved index conflicts during preflight and postconditions. |
| 3 | The manifest's pseudo-record for HEAD could collide with a real filename if implemented as an ordinary path. | Reserve a distinct record type for repository metadata. |
| 4 | NUL-delimited sorting is specified without a portable Bash 3.2/macOS implementation strategy. | Require a tested byte-safe implementation and avoid assuming GNU `sort -z` availability. |
| 5 | The report must remain ignored throughout execution, but its explicit ignore check is only described at preflight. | Revalidate `git check-ignore` after every child alongside destination safety. |
| 6 | Interrupted finalization after atomic issue-log replacement can violate the promise that interruption leaves `## Verification` unchanged. | Define the atomic rename as the finalization commit point and document cancellation behavior after it. |
| 7 | The report destination can be recreated as a different regular file during a child call, losing earlier report sections while passing the current safety checks. | Record and validate report file identity after initial creation. |
| 8 | Allowed plan-path characters do not establish that the canonical path points to a readable regular file. | Require a readable regular plan file during preflight and subsequent command validation. |
| 9 | A test failure after an entirely successful verification can leave the summary's remaining-issues field empty. | Represent the failed test gate itself as the outstanding blocker. |
| 10 | The specification requires English marker contents but does not distinguish syntactic validation from model compliance. | Treat English as a skill-writing requirement rather than attempting deterministic language detection in Bash. |

## 5. Scope creep assessment

The main remaining architectural risk is complexity.

The original request was an unattended verify–revise loop. The proposed Bash implementation now also owns:

- Process supervision and cancellation.
- A machine-readable model protocol.
- Git index and worktree snapshots.
- Markdown parsing and section replacement.
- Repository-wide locking.
- Test-runner integration.
- Persistent issue-log reconciliation.
- Background task lifecycle reporting.

Each responsibility has a justification. Together, they make this a considerably more substantial implementation than a simple orchestration script.

I would establish three planning constraints:

1. **Keep the feasibility gate first.** Do not invest in manifest or protocol infrastructure until the real Claude execution path works.
2. **Separate deterministic functions from orchestration.** Argument parsing, command extraction, response validation, manifest generation and issue-log transformation should be independently testable.
3. **Maintain one state machine.** Centralize child execution, termination and finalization so that individual failure paths cannot bypass cleanup or produce conflicting outcomes.

I would not add further features, configuration flags or recovery mechanisms.

## 6. Additional acceptance tests

| Scenario | Expected result |
|---|---|
| Local `main` and `origin/main` point to different commits | Verify demonstrably uses the pinned base |
| `origin/HEAD` changes while the previously pinned ref remains unchanged | Review-scope inconsistency detected |
| Issue-log validation fails after successful final tests | Authoritative report and EXIT marker both indicate exit 2 |
| Issue-log atomic rename fails | Existing issue log preserved, exit 2 reported consistently |
| Submodule contains modified files at the expected commit | Preflight refuses execution |
| Empty untracked file receives legitimate `git add -N` | Accepted |
| Empty untracked file is ordinarily staged during verify | Rejected |
| Failed runner results contain multiple failed commands | Every failed command appears in the issue log |
| Raw refine argument contains a single quote | Rejected before shell execution |
| Issue-log replacement completes immediately before cancellation | Defined finalization behavior |

## Final assessment

The specification has reached a stable architecture. The original three blockers are resolved, and most remaining details belong in the implementation plan.

I would make one final targeted revision addressing:

- **Actual review-base pinning**, so every verification demonstrably reviews the intended scope.
- **Authoritative finalization ordering**, so the report and process exit cannot disagree during ordinary issue-log failures.
- **Correct submodule detection and safe launcher argument handling.**

These are localized corrections. No further architectural redesign is warranted.

No files were modified.

VERDICT: REVISE
### Claude's response
Accepted (spec revised): P1-1 (script pins the base with verify's exact Step 1b algorithm; loop-mode verify reports `SDD-LOOP-BASE: <branch> <commit>`, compared against the pin; re-resolved after every child), P1-2 (finalization: provisional outcome → issue log (rename = commit point; failure turns the outcome into exit 2) → stop record with definitive code → `SDD-LOOP-EXIT`), P1-3 (`--ignore-submodules=none` + recursive `submodule foreach` status; uninitialized submodules allowed), P1-4 (refine validates raw arguments against the grammar before building any command; no escaping), P1-5 (only `??` → ` A` with identical worktree record is permitted; ordinary staging `A ` never matches), P1-6 (failed commands parsed from `<run-dir>/results`, with fallback), P2-1..P2-10 (bounded marker numbers, unresolved conflicts refused, typed metadata record, hex-encoded records + `LC_ALL=C sort`, check-ignore after every child, rename as commit point incl. interruption, report inode recorded, plan must be a readable regular file, failed test gate as the outstanding blocker, English as a skill-text requirement only). Added an "Implementation constraints" section reflecting the scope assessment (gate first, separately testable functions, one state machine, no further features).
Rejected: none this round.

## Round 5 — Codex
# Adversarial re-review — verify-revise-loop

**The previous material findings are resolved at the architectural level.** The revised specification establishes a coherent execution model, authoritative finalization, explicit integration boundaries and a sensible feasibility gate.

I found one remaining protocol inconsistency and several implementation-level edge cases. They are sufficiently localized to address during implementation planning.

## 1. Previous findings

| Previous finding | Status |
|---|---|
| Pinned base differs from actual review base | ✅ Resolved through shared resolution and reported base |
| Contradictory report and process outcomes | ✅ Resolved through provisional and definitive outcomes |
| Incorrect dirty-submodule detection | ✅ Resolved through recursive status checks |
| Unsafe launcher argument construction | ✅ Resolved through validation before interpolation |
| Ambiguous intent-to-add exception | ✅ Resolved through explicit status transitions |
| Failed-command reporting dependency | ✅ Resolved through the runner results contract |
| Numeric marker overflow | ✅ Resolved |
| Unresolved index conflicts | ✅ Resolved |
| HEAD metadata collision | ✅ Resolved |
| Portable manifest sorting | ✅ Resolved through hexadecimal path encoding |
| Report exclusion revalidation | ✅ Resolved |
| Interruption after issue-log replacement | ✅ Resolved through an explicit commit point |
| Report file replacement | ✅ Resolved for ordinary replacement |
| Readable regular plan file | ✅ Resolved |
| Failed test gate as outstanding blocker | ✅ Resolved |
| English-language validation responsibility | ✅ Resolved |
| Implementation structure and scope control | ✅ Resolved |

## 2. Remaining protocol inconsistency

### P1-1. Verify's producer contract omits `SDD-LOOP-BASE`

The response validator requires exactly one:

```text
SDD-LOOP-BASE: <branch> <commit>
```

However, the **Loop mode in `verify`** section instructs the skill to emit only issue lines followed by the verdict.

An implementer following that section literally will produce a skill whose successful responses are always rejected.

There is also a smaller contradiction: the wrapper must validate the base marker before parsing any output, although validating that marker necessarily requires parsing output.

Finally, an ERROR caused by failure to determine the base cannot supply a truthful base marker.

**Fix:** Explicitly require verify to emit the base marker before issue lines when the base is resolved, permit its absence on early ERROR, and perform marker-dependent postconditions during protocol validation before outcome decisions.

This is a straightforward contract correction. It does not require another architectural decision.

## 3. Additional implementation findings

| # | Severity | Flaw | One-line fix |
|---|---|---|---|
| 1 | P2 | `od` can suppress repeated input blocks using `*`, undermining deterministic hexadecimal path encoding. | Use `od -An -v -tx1` and remove formatting whitespace. |
| 2 | P2 | Bash command substitution strips trailing newlines, potentially corrupting unusual symlink targets before hashing. | Hash the exact target bytes through a byte-preserving mechanism. |
| 3 | P2 | A clean tracked file subject to Git filters or ignored mode changes may escape status-based worktree hashing. | Define manifest equality as Git-visible state plus explicitly fingerprinted worktree content, avoiding a claim of exhaustive filesystem equality. |
| 4 | P2 | The manifest is collected through multiple Git and filesystem operations without an atomic snapshot. Concurrent editor changes can produce inconsistent observations. | Document that concurrent repository mutation is unsupported and fail on detected inconsistent snapshots. |
| 5 | P2 | Preflight identifies the review base but does not explicitly reject the current branch being that base when it has a name other than `main` or `master`. | Reject equality between the current branch and resolved review base during preflight. |
| 6 | P2 | Repository exclusion setup occurs before lock acquisition, allowing concurrent invocations to modify `info/exclude` simultaneously. | Acquire the repository lock before the first filesystem mutation, including exclusion setup. |
| 7 | P2 | The issue-log update contract does not explicitly preserve original content outside the target section byte-for-byte. | Test that replacement changes only the content of `## Verification`, preserving every other section. |
| 8 | P2 | Filenames are encoded safely in manifests but can still introduce Markdown headings or control characters when rendered in reports. | Escape repository-derived paths and other untrusted multiline values before Markdown rendering. |
| 9 | P2 | The direct terminal invocation does not explicitly warn about `bypassPermissions`, while `refine` does. | Document the trusted-repository requirement prominently in the script's usage header and terminal usage documentation. |
| 10 | P2 | A report's inode alone is not a permanent identity guarantee because deleted inodes can be reused. | Treat inode comparison as ordinary replacement detection within the documented trusted-repository model. |

None of these warrants expanding the feature's scope.

## 4. Acceptance tests worth adding

The implementation plan should capture the following cases explicitly.

| Scenario | Expected result |
|---|---|
| Valid PASS without a base marker | Protocol error |
| ERROR before base resolution | Original error preserved |
| Valid verdict with a different reported base | Exit 2 |
| Current branch is a custom default branch such as `develop` | Preflight rejection |
| Filename containing repeated identical 16-byte sequences | Unique, lossless hexadecimal encoding |
| Symlink target ending in a newline | Exact target fingerprint preserved |
| Concurrent startup attempts | Only the lock owner modifies exclusion configuration |
| Unusual filename containing Markdown syntax | Report structure remains intact |
| Issue-log replacement | All unrelated sections remain unchanged |
| Successful verification followed by issue-log validation failure | Report and EXIT marker consistently indicate exit 2 |

## 5. Scope assessment

The specification has reached the point where additional adversarial revision cycles risk diminishing returns.

The remaining unknowns are appropriately assigned to implementation:

- Real Claude CLI and plugin interoperability belong in the feasibility gate.
- Bash portability and signal semantics belong in platform tests.
- Manifest correctness belongs in deterministic fixture tests.
- Protocol consistency belongs in producer/consumer contract tests.
- Process termination limitations are explicitly documented and accepted.

The decisions to retain dirty-worktree support, coarse repetition detection, model-added Feature commands, unrestricted permissions in trusted repositories and manual stale-lock recovery are deliberate product constraints. I would not reopen them.

## Final assessment

**The spec is sound enough to proceed to implementation planning.** Include the missing base-marker producer instruction in the plan's contract work and incorporate the remaining edge cases into acceptance tests.

Approval here means the design is ready for planning. Production feasibility remains conditional on passing the mandatory first-task smoke test.

No files were modified.

VERDICT: APPROVED
### Claude's response
APPROVED. Applied the remaining contract correction and the cheap edge cases anyway: verify's loop-mode section now requires `SDD-LOOP-BASE` before the issue lines (absence accepted only on an ERROR raised before base resolution); marker-dependent postconditions run during response validation, before any decision; `od -An -v`; symlink targets hashed byte-exactly without command substitution; manifest equality scoped to git-visible state + fingerprinted content, concurrent mutation unsupported, inconsistent snapshot → exit 2; current branch must not be the resolved base; lock acquired before the `info/exclude` setup; issue-log replacement preserves everything outside `## Verification` byte for byte; Markdown escaping of repository-derived values; bypassPermissions warning in the script's usage header; inode check described as replacement detection only. The suggested acceptance tests go into the implementation plan.
