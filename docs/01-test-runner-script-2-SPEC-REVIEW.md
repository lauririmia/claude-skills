# Spec Review Log: test-runner-script
Act 1 (brainstorming) complete — spec locked with user. MAX_ROUNDS=5.

## Round 1 — Codex
# Adversarial review — `test-runner-script`

The architectural direction is sound. A deterministic runner is a good replacement for an LLM whose primary job is executing commands and reporting exit codes. The spec still has material problems around execution safety, failure handling, and compatibility with the existing skills.

## Blockers

| # | Flaw | One-line fix |
|---|---|---|
| B1 | **The stall detector cannot reliably find the log.** The script generates its own random log path and publishes it in the final summary. A hung script may never publish it. | Publish the absolute log path before executing the first command and specify how the main agent retrieves it while the run is active. |
| B2 | **The stall detector assumes a wake-up mechanism.** A completion notification cannot wake the agent after ten minutes if the process never completes. | Specify and verify a supported timed polling mechanism for background Bash tasks. |
| B3 | **Shell commands cross two shell interpretation boundaries.** With `--feature "<cmd>"`, embedded `$()`, backticks, variables and quotes can be evaluated by the outer shell before the runner receives them, potentially bypassing logging and working-directory isolation. | Define a lossless shell-argument encoding convention and test commands containing quotes, substitutions, variables and pipelines. |
| B4 | **`RERUN:` creates an unvalidated arbitrary-command execution channel.** A fix subagent influenced by malicious test output can supply an unrelated or destructive command that the main agent executes automatically. | Treat proposed rerun commands as untrusted and validate them against the project's authorized test commands before execution. |
| B5 | **Success criteria 2 and 3 contradict each other.** The last 15 lines of failing output are raw test output entering the main context. | Remove the tail or explicitly define a bounded exception to the raw-output prohibition. |
| B6 | **The token budget is unbounded.** Fifteen lines can contain megabytes of minified JSON, snapshots, binary-like output or enormous assertion diffs. Command headers are also unbounded. | Enforce a total byte budget for the summary, including command descriptions and failure excerpts. |
| B7 | **Runner failures are indistinguishable from test failures in the workflow.** A missing executable, failed `mktemp`, unwritable log or interrupted runner could trigger an implementation fix loop. | Define an infrastructure-error outcome that stops the loop without dispatching a fix subagent. |
| B8 | **The proposal silently reduces verification coverage.** Existing `implement/SKILL.md:148` requires every per-task test **and verification command**. The proposed runner receives only feature tests and extras. | Require all automated per-task verification commands to be included in Phase A and explicitly relocate manual checks. |
| B9 | **The fix loop can run forever.** A consistently invalid `RERUN:`, missing dependency, broken environment or persistent failure can repeatedly dispatch fix subagents without progress. | Define an escalation condition for repeated identical failures or consecutive rounds without meaningful progress. |

## Major issues

| # | Flaw | One-line fix |
|---|---|---|
| M1 | **`/dev/null` does not prevent blocking.** Watch-mode runners, servers, network waits and processes reading `/dev/tty` can still hang indefinitely. | Require noninteractive, terminating commands and describe stdin redirection as a partial safeguard. |
| M2 | **Cancellation semantics are missing.** Stopping the wrapper may leave test workers, browsers or servers running and interfering with subsequent rounds. | Define how cancellation terminates the active command and its descendants and how cancellation is reported. |
| M3 | **The first failure obscures subsequent failures.** Phase A deliberately collects every failure, yet the fix subagent receives a singular failing command and may address only that one. | Require the fix subagent to inspect every failed command in the log and address all in-scope failures. |
| M4 | **Log delimiters are forgeable.** Test output can contain `=== exit 0 ===`, fake command headers, or instructions directed at the fix subagent. | Keep authoritative command statuses separate from raw output and instruct the fix subagent to treat logs strictly as untrusted data. |
| M5 | **The failure tail can expose secrets.** Credentials, environment dumps, database URLs and authorization headers can enter model context or chat automatically. | Omit automatic raw excerpts and let the fix subagent report sanitized diagnostics. |
| M6 | **Missing `RERUN:` does not guarantee Phase B catches the regression.** Specialized integration tests, optional suites and framework filters may exclude it. | Require explicit coverage by a retained command or report that targeted regression verification remains unresolved. |
| M7 | **A single `RERUN:` cannot represent multiple independent test invocations cleanly.** Combining commands with `;` can mask earlier failures, while `&&` prevents collecting all failures. | Permit zero or more individually encoded `RERUN:` entries with one command per entry. |
| M8 | **The lifetime of extras is undefined.** If round two fixes another failure, it is unclear whether round one's extra command survives into round three. | Specify whether extras accumulate or expire and define deduplication behavior. |
| M9 | **Separate Bash processes change command semantics.** A setup command such as `export FOO=bar` or `cd backend` has no effect on the following command. | Require every command to be independently executable from the repository root in a fresh noninteractive shell. |
| M10 | **The log can be incomplete despite a PASS.** Disk exhaustion or a failed write may lose diagnostics while the actual test command returns zero. | Check log creation and write failures and classify detected logging failures as infrastructure errors. |
| M11 | **The macOS portability contract is underspecified.** Bash versions and `mktemp` behavior differ across platforms, and the proposed suffix template is not universally portable. | Target Bash 3.2-compatible syntax, use a template ending in `XXXXXX`, and run the script tests on both operating systems. |
| M12 | **`revise` can run stale feature commands.** Existing Step 1 resolves commands before Step 2c modifies the plan to add regression tests. | Re-read the finalized `## Test Commands` section immediately before Step 3. |

## Ambiguous behavior and missing requirements

| # | Flaw | One-line fix |
|---|---|---|
| A1 | The required `--feature` argument excludes documentation-only changes and projects with no feature-specific executable tests. | Define whether zero feature commands are permitted and what Phase A reports in that case. |
| A2 | Empty strings and whitespace-only commands can exit successfully without running anything. | Reject empty and whitespace-only command values with exit 2. |
| A3 | Duplicate `--full`, unknown options, missing values and unexpected positional arguments have no defined behavior. | Specify strict argument validation and reject malformed invocations before executing anything. |
| A4 | `PHASE B: SKIPPED (exit <n>)` assigns an exit code to a command that never executed. | Emit `PHASE B: SKIPPED` without an exit code. |
| A5 | Multiple Phase A failures have no defined exit-code representation in the summary, despite criterion 2. | Define Phase A's reported exit code as the first nonzero command exit and retain all statuses in the log. |
| A6 | The working-directory promise says “wherever it is called from,” but Git discovery depends on the caller's current directory. | Require invocation from inside the target worktree or accept an explicit repository directory. |
| A7 | A relative `$TMPDIR` conflicts with the promised absolute log path and may resolve differently after `cd`. | Resolve the temporary directory to an absolute path before changing directories. |
| A8 | The spec does not define whether feature and extra commands execute in argument order or grouped by type. | Specify deterministic ordering for repeated and interleaved arguments. |
| A9 | Existing plans can contain prose, manual checks or shell placeholders even when `## Test Commands` exists. | Validate resolved commands for legacy and new plans before launching the runner. |
| A10 | The assumption that logs are small and cleared on reboot is unjustified, especially for custom `$TMPDIR` locations. | Document potentially large, persistent, sensitive logs and require private file permissions. |

## Existing skill integration gaps

I checked the repository's current skill instructions. Updating only the named steps will leave contradictory instructions.

| Location | Problem | One-line fix |
|---|---|---|
| `implement/SKILL.md:46–66` | Timeout rules explicitly reference the testing subagent and its escalation behavior. | Remove all testing-subagent references while preserving implementation and fix escalation. |
| `implement/SKILL.md:128` | Step 3 still directs the agent to proceed to the testing subagent. | Change the transition to the script-based verification step. |
| `implement/SKILL.md:211–213` | Global rules prohibit inline test execution and require the testing subagent to own Phase B. | Rewrite the global rules to authorize the runner and reserve Phase B for it. |
| `implement/SKILL.md:166` and `revise/SKILL.md:96` | Existing reporting rules request pass/fail counts without distinguishing test counts from command counts. | Require explicitly labelled command counts throughout both skills. |
| `plan/SKILL.md:145` | Feature tests are defined as the union of per-task test commands, excluding other automated verification commands. | Expand the definition to preserve existing automated verification coverage. |

## Missing acceptance tests

The seven proposed scenarios establish the happy path and basic failure propagation. They do not adequately protect the new execution contract.

Add tests for:

- **Multiple Phase A failures** — every command executes, all failures are recorded, and Phase B never executes.
- **Tail isolation** — the excerpt contains only the first failing command's output, even when later commands produce substantial output.
- **Output containment** — successful commands emitting stdout and stderr never leak into the summary.
- **Large output** — a multi-megabyte single line cannot exceed the summary budget.
- **Argument preservation** — embedded quotes, spaces, `$`, substitutions and pipelines survive transport unchanged.
- **Repository discovery** — invocation from a nested directory, a repository path containing spaces, and outside a repository.
- **Malformed arguments** — empty commands, duplicate `--full`, unknown flags and missing values.
- **Infrastructure failure** — invalid temporary directory, unavailable runner and interrupted execution cannot produce PASS.
- **Concurrent runs** — distinct private logs with no cross-contamination.
- **Background integration** — the actual skill can discover the live log, monitor a silent process and recognize completion.
- **Platform compatibility** — execute the suite on Linux and macOS.

## Simpler alternatives

### 1. Remove the failure tail entirely

This is the strongest simplification. The fix subagent already reads the log. The main agent needs only the verdict and enough metadata to dispatch the fix.

```text
PHASE A: FAIL (3/5 commands passed)
PHASE B: SKIPPED
FIRST_FAILURE: A2 (exit 1)
VERDICT: FAIL
LOG: /tmp/sdd-tests-a1b2c3
```

This removes tail extraction, raw-output leakage, unbounded excerpts and much of the summary parsing complexity.

### 2. Defer `RERUN:` to a separate change

The primary objective is eliminating repeated testing-subagent dispatches. Introducing a machine-consumed shell-command protocol from a fix subagent adds a separate execution and trust problem.

For the first version, rerun the established Phase A commands followed by Phase B. Measure the additional runtime before introducing targeted regression reruns. This trades some execution time for a considerably smaller implementation.

### 3. Let the caller allocate the log

Have the skill create a private temporary log before launching background Bash and pass its path to the runner through an explicitly defined interface. The main agent then knows the log path immediately, eliminating the discovery problem.

## Recommendation

Keep the deterministic two-phase runner, exit-code verdict, background execution and framework independence. Those decisions are coherent.

Before implementation planning, resolve the **background monitoring mechanism, command trust boundary, output isolation, infrastructure-error handling and preservation of existing verification coverage**. These affect correctness and security, and should not be left to implementation discretion.

VERDICT: REVISE
### Claude's response
Accepted:
- B1 + alt 3: `LOG:` is printed as the first stdout line before any command runs; the agent reads it from the background task output.
- B2: the test-run stall check reuses the wake-up mechanism the skill already uses for subagent progress checks.
- B3: commands move from argv to a commands file written with a quoted heredoc (lossless); argument-preservation test added.
- B5/B6: criterion 2 now a hard bound (25 lines, 3 KB); criterion 3 names the excerpt as its only exception; excerpt bounded per line and in bytes.
- B7/M10: exit 2 = ERROR covers runner/infrastructure failures, stops the loop, never dispatches a fix.
- B8: automated per-task verification commands are included as `feature:` lines; plan OVERRIDE 9 updated accordingly.
- B9: loop stops after 3 consecutive rounds with the same failing ids.
- M1, M2, M3, M4, M7, M8, M9, M11, M12; A1–A8, A10; all integration gaps; most added tests.
Rejected:
- B4: `RERUN:` is not a new trust boundary — the fix subagent already has unrestricted shell access in the same repo.
- M5 / alt 1 (drop the tail): the user explicitly chose to see the failing tail; kept but bounded. Exposure equals today's subagent excerpt.
- alt 2 (defer `RERUN:`): user decision; kept with defined lifetime and multi-line form.
- A9 (validate prose in commands): only obvious placeholders/`TO CONFIRM`/empty are rejected; command quality stays the plan's responsibility.
- Automated background-integration and macOS test runs: out of scope; manual check once, Bash 3.2 syntax for macOS.

## Round 2 — Codex
# Re-review — `test-runner-script` v2

The revision resolves most of the original findings. The commands file, explicit infrastructure outcome, private logs, verification coverage and expanded test matrix are substantial improvements.

However, **two requirements are internally incompatible, and several failure-handling rules still permit incorrect behavior.** I would not proceed to implementation planning yet.

## 1. Previous findings — resolution status

| Previous finding | Status | Assessment |
|---|---|---|
| B1 — Live log discovery | ✅ Resolved | Early `LOG:` publication provides a usable discovery mechanism. |
| B2 — Stall wake-up mechanism | ⚠️ Partial | The existing skill provides watchers, but their existing stall conditions cannot be reused unchanged. |
| B3 — Double shell interpretation | ✅ Resolved | The commands file removes the outer shell expansion problem for single-line commands. |
| B4 — Arbitrary `RERUN:` execution | ⚠️ Accepted risk | The same-authority argument is reasonable, provided both agents actually operate under equivalent permissions. |
| B5 — Raw-output contradiction | ✅ Resolved | The bounded excerpt is now an explicit exception. |
| B6 — Unbounded summary | ❌ Unresolved | Command statuses alone can exceed both limits. |
| B7 — Infrastructure failures | ⚠️ Partial | Exit 2 exists, but classification and abnormal termination remain underspecified. |
| B8 — Verification coverage | ✅ Resolved | Automated per-task verification is explicitly preserved. |
| B9 — Infinite fix loop | ⚠️ Partial | Positional command IDs make the new escalation rule unreliable. |
| M1–M3 — Blocking, cancellation, multiple failures | ✅ Mostly resolved | Cancellation still needs stronger acceptance tests. |
| M4 — Forgeable log delimiters | ⚠️ Partial | Verdict integrity is protected, but the excerpt and diagnostic boundaries remain vulnerable to ambiguous framing. |
| M5 — Sensitive excerpts | ⚠️ Accepted risk | Private logs help, but excerpts can still expose credentials. |
| M6–M9 — Reruns, lifetime, command independence | ✅ Mostly resolved | The fallback behavior is explicit, though one risk statement is inaccurate. |
| M10 — Log write failures | ⚠️ Partial | Required behavior is specified without covering the difficult mid-run failure case. |
| M11 — macOS portability | ⚠️ Accepted risk | The compatibility target is explicit, and the lack of automated macOS testing is disclosed. |
| M12 — Stale revise commands | ✅ Resolved | Re-reading immediately before Step 3 addresses it. |
| Previous skill integration gaps | ✅ Resolved | The cleanup scope is sufficiently explicit. |

## 2. Remaining blockers

### B1 — The summary contract is mathematically impossible

The spec requires all three:

- Unlimited Phase A commands.
- One stdout line per completed command.
- At most 25 stdout lines.

With 22 Phase A commands and a successful full suite:

| Output | Lines |
|---|---:|
| Log path | 1 |
| Phase A statuses | 22 |
| Phase B status | 1 |
| Final block | 3 |
| **Total** | **27** |

This exceeds the limit without printing a single line of test output.

Even 10 successful Phase A commands followed by a failing Phase B leave room for only 10 excerpt lines. A sufficiently large command list also exceeds 3 KB independently of the excerpt.

Truncating statuses would violate the requirement that the fix subagent receive every failing command ID.

**Fix:** Store authoritative per-command statuses in a separate private results file, emit only aggregate counts, paths and a bounded excerpt on stdout, and let the fix subagent retrieve all failing IDs from the results file.

### B2 — Positional command IDs cannot establish repeated failures

Consider three Phase B rounds:

| Round | Failing ID | Actual failure |
|---|---|---|
| 1 | B1 | Authentication regression |
| 2 | B1 | Database migration regression |
| 3 | B1 | API serialization regression |

The fix subagent may have successfully fixed two independent problems. The third round still triggers escalation because the full suite is always `B1`.

Conversely, an unchanged failure can receive different IDs when extras change. Alternating failures can also continue indefinitely.

The rule measures repeated command positions, not repeated failures or lack of progress.

**Fix:** Replace the identical-ID rule with a simple maximum number of consecutive failed rounds per invocation, explicitly described as a cost limit rather than failure identification.

### B3 — Infrastructure errors can still trigger implementation fixes

The distinction between test failure and infrastructure error remains incomplete.

| Event | Likely result | Intended behavior |
|---|---|---|
| Test assertion fails | Child exits 1 | FAIL |
| Test executable missing | Child exits 127 | Unspecified |
| Executable permission denied | Child exits 126 | Unspecified |
| Invalid shell syntax | Child exits 2 | Unspecified |
| Runner killed with `SIGKILL` | No final verdict | Unspecified |
| Background task terminated externally | Possibly no summary | Unspecified |

The runner's exit 2 must also remain distinct from a test command's exit 2. Some test frameworks legitimately return that code.

Exit-code-only classification cannot reliably distinguish every environmental failure from an application failure.

**Fix:** Explicitly distinguish runner-detected errors from child-command failures, define the treatment of child exits 126/127, and require missing, malformed or inconsistent completion results to stop the loop without dispatching a fix.

### B4 — The first failure excerpt has no reliable boundary

The log format defines a header followed by arbitrary output. A failed command can print an identical header, omit a final newline, or emit binary data.

If the runner reconstructs the excerpt by searching the combined log for command headers, it can select the wrong output. This also undermines the acceptance test requiring the first failure's output exclusively.

**Fix:** Capture each command's output boundaries independently using byte offsets or a private per-command capture file, and never reconstruct boundaries by parsing raw output.

## 3. New and residual issues

| # | Flaw | One-line fix |
|---|---|---|
| N1 | **Verification commands may run twice.** OVERRIDE 9 now includes automated verification in `Feature tests`, while the runner's command source independently adds every automated per-task verification command. | Deduplicate exact commands while preserving first occurrence and execution order. |
| N2 | **The existing watcher has the wrong stall condition.** `implement/SKILL.md:50` describes a watcher that detects inactivity when there is no live test process. The new rule specifically targets a live but silent process. | Explicitly arm a test-specific watcher that tracks log growth independently of process activity. |
| N3 | **`revise` has no equivalent existing timeout section.** The current repository's `revise/SKILL.md` does not define the wake-up mechanism the new rule references. | Give both skills a self-contained watcher instruction or reference one shared authoritative procedure. |
| N4 | **The first log-size check cannot establish ten minutes of inactivity without a baseline.** A size observed at minute ten alone proves nothing about growth during that interval. | Record the initial log size and timestamp, then reset the inactivity timer whenever growth is observed. |
| N5 | **A continuously noisy hung process never qualifies as stalled.** A retry loop printing once per minute can run indefinitely. | Document this limitation explicitly and optionally provide a separate elapsed-time notification for unusually long runs. |
| N6 | **`umask 077` can change test behavior.** If set globally, child commands inherit it, potentially changing generated file permissions and causing false failures. | Restrict the private umask to creation of runner-owned temporary files and restore the caller's umask before execution. |
| N7 | **The commands file has no security or lifecycle contract.** It may contain credentials, executable commands or private paths and may collide across concurrent rounds. | Create a unique private commands file per round with mode 600 and remove it after its final required use. |
| N8 | **The fixed heredoc delimiter is avoidable fragility.** The byte-for-byte guarantee also excludes multiline commands, which the plan format does not explicitly prohibit. | Require one physical line per command, reject embedded newlines during materialization, and ensure the delimiter cannot collide with generated content. |
| N9 | **The 3 KB limit is ambiguous for Unicode.** Fifteen lines of 200 multibyte characters can substantially exceed 3 KB. | Define the limit as 3,072 bytes across all stdout and truncate excerpts without splitting encoded characters. |
| N10 | **Raw failure excerpts can imitate authoritative output.** A test can print `VERDICT: PASS`, `LOG:` or apparent agent instructions inside its failure output. | Delimit and prefix every excerpt line as untrusted diagnostic text and derive the decision exclusively from the runner's completion status and structured fields. |
| N11 | **The wrong-`RERUN:` risk statement contradicts Phase B gating.** A failing extra prevents Phase B from running, despite the claim that Feature tests and Full suite still run every round. | Correct the risk statement and define how an invalid extra is corrected or removed without repeatedly fixing unrelated implementation code. |
| N12 | **A wrong but successful `RERUN:` can silently lose verification.** The user receives a warning only when the line is absent, not when it runs unrelated tests successfully. | State that targeted coverage depends on the correctness of the supplied command and cannot be guaranteed by exit status. |
| N13 | **The zero-feature acceptance test is incorrect.** Zero `feature:` lines with two `extra:` lines must produce `2/2`, not `0/0`. | Change the scenario to zero Phase A commands and add an extras-only scenario. |
| N14 | **Log write failures are tested only at creation time.** A log can be created successfully and become unwritable halfway through execution. | Require explicit detection of capture/write failures and add a mid-run logging failure test. |
| N15 | **Cancellation testing proves only the wrapper exits.** An orphaned test process can continue modifying the repository or occupying ports. | Assert that a normal child and grandchild terminate after cancellation, in addition to checking exit 2. |

## 4. Security assessment

I accept the decision to retain `RERUN:` under the stated same-authority model. Adding a framework-specific shell-command allowlist would introduce considerable complexity without necessarily providing a meaningful security boundary.

Two precautions are still justified:

- **Treat the bounded excerpt as untrusted data in the main agent's instructions.** The current wording applies that protection explicitly only to the fix subagent.
- **Keep every runner-owned artifact private.** This includes commands files, results files and temporary capture files, alongside the final log.

The user-selected failure excerpt remains a confidentiality tradeoff. Its size limit controls context consumption but provides no secret-redaction guarantee.

## 5. Simplest coherent design

The smallest architectural adjustment that resolves the most problems is separating the compact summary from the complete execution record.

**Main-agent stdout:**

```text
LOG: /tmp/sdd-tests.aBc123
RESULTS: /tmp/sdd-results.dEf456
PHASE A: FAIL (37/40 commands passed)
PHASE B: SKIPPED
VERDICT: FAIL
--- FIRST FAILURE: A7 (exit 1) ---
| AssertionError: expected 200, received 500
```

**Private results file:**

```text
A1 0
A2 0
A3 0
A4 0
A5 0
A6 0
A7 1
```

The fix subagent receives the results path and log path. The main agent never needs an unbounded list of failing IDs. The runner retains deterministic exit-code semantics, and the summary stays bounded regardless of command count.

No framework parser, additional runtime dependency or new subagent is necessary.

## 6. Minimum changes before approval

I would require these five changes before implementation planning:

1. Resolve the incompatible stdout and per-command status requirements.
2. Replace positional-ID escalation with a reliable, explicitly defined loop limit.
3. Define runner errors, child failures and abnormal background completion separately.
4. Specify reliable failure-excerpt boundaries and mid-run logging failure behavior.
5. Define the actual test-specific stall watcher and inactivity baseline for both skills.

The remaining items can be incorporated into implementation planning or explicitly accepted as documented limitations. The architectural direction does not need another redesign.

VERDICT: REVISE
### Claude's response
Accepted (all five minimum changes):
- B1: per-command statuses moved to a private `results` file in a run directory; stdout has only aggregates, a failure count, the verdict and the bounded excerpt — no per-command lines.
- B2: identical-ID escalation replaced by a cap of 3 consecutive FAIL rounds per invocation (a cost limit).
- B3: runner exit code is now 3 for ERROR (distinct from a child's exit 2); child 126/127 → ERROR; missing `VERDICT:` line → ERROR; ERROR never dispatches a fix.
- B4: one `.out` file per command; the excerpt is read from that file, never by parsing a combined log.
- N2–N5: a self-contained, test-specific `Monitor` watcher in both skills, with a baseline reset on growth, `STALL` after 10 minutes without growth, and `LONG` notices every 30 minutes for noisy hangs (limitation documented).
- N1, N6, N7, N8, N9 (bytes; multibyte split accepted), N10 (prefix + verdict before excerpt + untrusted for main agent), N11, N12, N13, N14, N15.
Kept as accepted risks: B4 (`RERUN:` same authority), M5 (excerpt confidentiality, no redaction), M11 (no automated macOS run).

## Round 3 — Codex
# Re-review — `test-runner-script` v3

The revision resolves the major architectural problems from v2. The private run directory, separate command outputs, aggregate summary and explicit cost limit form a coherent design.

There are **two remaining material issues**, both involving failure handling, plus several smaller corrections suitable for implementation planning.

## 1. Previous findings — resolution status

| Previous finding | Status | Assessment |
|---|---|---|
| B1 — Impossible summary contract | ✅ Resolved | Per-command statuses moved into `results`. |
| B2 — Positional-ID escalation | ✅ Resolved | Three consecutive failed rounds provide an explicit cost limit. |
| B3 — Infrastructure classification | ⚠️ Partial | Child exit semantics are clear, but inconsistent completion results remain unhandled. |
| B4 — Failure excerpt boundaries | ✅ Resolved | Separate `.out` files eliminate ambiguous log parsing. |
| N1 — Duplicate verification commands | ✅ Resolved | Exact deduplication is specified. |
| N2–N4 — Stall watcher and baseline | ✅ Mostly resolved | Self-contained watcher with explicit growth tracking. One lifecycle gap remains. |
| N5 — Noisy hangs | ✅ Resolved | Explicit limitation and periodic notifications. |
| N6 — Inherited restrictive umask | ✅ Resolved | Directory privacy preserves child permission behavior. |
| N7 — Commands file security | ⚠️ Partial | Private creation is specified, but the original file's lifecycle remains undefined. |
| N8 — Heredoc and multiline commands | ✅ Resolved | Physical-line restriction and delimiter constraint are explicit. |
| N9 — Unicode byte budget | ✅ Resolved | Byte-based truncation and its limitation are explicit. |
| N10 — Forged verdicts | ✅ Mostly resolved | Prefixed excerpts prevent ordinary line-based spoofing. |
| N11–N12 — Incorrect extras | ✅ Resolved | Limitations and recovery behavior are documented. |
| N13 — Extras-only test | ✅ Resolved | Both empty and extras-only scenarios are covered. |
| N14 — Mid-run write failures | ❌ Unresolved | The proposed detection mechanism cannot guarantee the promised behavior. |
| N15 — Cancellation descendants | ✅ Resolved | The acceptance test now checks descendants. |

## 2. Remaining material issues

### B1 — Direct output redirection cannot guarantee detection of write failures

The spec promises:

> an `.out` or `results` write fails at any point during the run (checked after every command)

But with direct redirection:

```bash
bash -o pipefail -c "$cmd" > "$output" 2>&1
```

the child performs the output writes. The runner receives the child's exit status, which does not necessarily indicate whether every write succeeded.

For example, the filesystem fills during a long test. The test process ignores a failed diagnostic write and exits successfully. The filesystem subsequently has enough room for the small `results` append. The runner can report PASS despite losing output.

The proposed acceptance test also does not reliably exercise this condition. Removing write permission from a directory does not prevent writes to an already-open file.

Two reasonable approaches exist:

- Introduce a runner-owned output capture process and independently check its exit status.
- Narrow the guarantee to runner-observable failures, explicitly accepting undetected child-side write failures.

The first approach preserves the stronger guarantee but adds complexity around process groups, cancellation and exit-status collection.

**Fix:** Specify either independently monitored output capture or a narrower observable-write-failure guarantee, then test an actual failed write rather than only changing directory permissions.

### B2 — The main agent trusts the verdict without checking completion consistency

The spec defines two authoritative-looking signals:

- The script's process exit code.
- The `VERDICT:` line.

It then instructs the agent to decide from the verdict alone.

Consider these outcomes:

| Exit code | Printed verdict | Required handling |
|---|---|---|
| 0 | PASS | PASS |
| 1 | FAIL | FAIL |
| 3 | ERROR | ERROR |
| 137 | PASS | Currently ambiguous |
| 3 | FAIL | Currently ambiguous |
| 0 | Missing | ERROR |
| 1 | FAIL followed by ERROR | Currently ambiguous |

A runner can be interrupted after printing its verdict but before completing execution. Cancellation also risks emitting a second verdict if a signal arrives during summary generation.

The runner's own exit code is available specifically to distinguish successful completion from abnormal termination. Ignoring it weakens the central correctness guarantee.

**Fix:** Accept only completed tasks with exactly one unprefixed verdict and a matching exit-code pair (`0/PASS`, `1/FAIL`, `3/ERROR`), treating every other combination as ERROR without dispatching a fix.

## 3. New and residual findings

These are concrete issues, but I would allow them to be resolved during implementation planning.

| # | Flaw | One-line fix |
|---|---|---|
| N1 | **The watcher exits permanently after `STALL`.** If the user declines cancellation, no further stall detection or `LONG` notifications occur. | Re-arm the watcher on continued execution, resetting the inactivity baseline while preserving total elapsed time. |
| N2 | **A killed runner can leave its watcher alive.** A process killed before printing `VERDICT:` never satisfies the watcher's completion condition. | Stop the watcher explicitly whenever the background task reaches a terminal state, including abnormal termination. |
| N3 | **Watcher startup races with run-directory creation.** The watcher can start before `RUN:` exists or while the runner is failing validation. | Wait for either a valid `RUN:` line or task termination before inspecting directory sizes. |
| N4 | **ERROR output is undefined before initialization.** An invalid commands file or failed `mktemp` cannot provide the normal `RUN:` and phase lines. | Define a minimal pre-execution error format containing only a bounded reason and `VERDICT: ERROR`. |
| N5 | **A long run-directory path can violate the stdout contract.** Removing per-command lines solves command-count growth, but `$TMPDIR` remains variable-length and may even contain newlines. | Reject run-directory paths that cannot be represented safely within the reserved summary budget. |
| N6 | **The total stdout cap could truncate structural fields.** A generic output truncation stage could remove the verdict or excerpt terminator. | Reserve the complete structural output first and allocate only the remaining byte budget to excerpt content. |
| N7 | **The original commands file remains after copying.** The run directory already holds a private copy, so the first temporary file becomes redundant. | Assign cleanup of the original commands file to the invoking skill after runner completion. |
| N8 | **Deduplication scope is slightly ambiguous.** A feature command identical to `full:` could be interpreted as eliminating Phase B. | State explicitly that deduplication applies within Phase A only and Phase B always executes its declared command when eligible. |
| N9 | **The environment-error success criterion overpromises.** The tradeoffs acknowledge that missing services and other environment failures can enter the fix loop. | Change criterion 4 to say “runner errors and recognized environment errors.” |
| N10 | **An invalid extra returning 126/127 cannot reach the correction workflow.** It becomes ERROR immediately, while the risks section implies the fix subagent can correct a failing extra. | Clarify that automatic correction applies only to extras classified as FAIL. |
| N11 | **Cancellation has no escalation behavior.** Sending `TERM` to a process group does not guarantee that processes trapping or ignoring it terminate. | Specify a short cancellation grace period followed by `KILL` for surviving group members. |
| N12 | **`set -m` can produce shell-generated job diagnostics on stderr.** Background tooling may expose these alongside stdout, undermining the compact-output goal. | Define how runner stderr is captured or suppressed and manually verify the actual background-task output. |

## 4. Acceptance tests worth adding

The test matrix is now strong. I would add these cases without expanding the feature's scope:

- A successful command that produces enough output to trigger a genuine capture-write failure.
- Identical Phase A and Phase B commands, confirming Phase B still executes.
- A child that ignores `TERM`, confirming cancellation escalation.
- `INT` cancellation, since the current test covers only `TERM`.
- A failing command producing exactly 15 long multibyte lines, checking the complete byte budget.
- A malformed commands file containing valid commands before the malformed final line, confirming validation precedes execution.
- A relative commands-file path supplied from a nested directory, confirming that changing to the repository root does not break input discovery.

For the existing manual background integration check, include both a silent stalled run that the user allows to continue and a runner terminated without a verdict. Those exercise the two most important watcher lifecycle paths.

## 5. Scope assessment

I would retain the current decisions on:

- Background Bash execution.
- The commands-file interface.
- Separate command-output files.
- Aggregate stdout with a bounded excerpt.
- Exit-code-based test classification.
- Three consecutive failed rounds.
- Linux-only automated testing with documented macOS compatibility risk.
- No framework parsing, automatic cleanup or script-level timeout.

There is no need to reopen those decisions.

## Recommendation

The spec is close to approval. Resolve the **output-write guarantee** and **exit-code/verdict consistency rule** before locking it. Both affect whether the runner can incorrectly certify a successful run. The remaining findings are sufficiently localized to handle during implementation planning.

VERDICT: REVISE
### Claude's response
Accepted:
- B1: guarantee narrowed to runner-observable writes (opening `.out`, appending `results`, copying the commands file); undetected child-side write failures documented as a limitation; test changed to a real failed `results` append.
- B2: exit-code/verdict consistency rule — only `0/PASS`, `1/FAIL`, `3/ERROR` with exactly one unprefixed verdict from a completed task are accepted; everything else is ERROR; the runner ignores signals once a verdict is printed.
- N1–N12 all applied (watcher re-arm, stop on any terminal state, wait for `RUN:`; pre-execution error format; `TMPDIR` path limits; structural lines reserved before excerpt bytes; commands file deleted by the skill; Phase A–only dedup; criterion 4 narrowed; 126/127 extras go to the user; TERM→5 s→KILL; runner stderr to `runner.err`). Suggested tests added; manual check covers the two watcher lifecycle paths.

## Round 4 — Codex
# Re-review — `test-runner-script` v4

**The spec is sufficiently complete to proceed to implementation planning.** Both remaining blockers from v3 are resolved. The revision also addresses all 12 residual findings without introducing unnecessary architectural complexity.

## 1. Previous findings — resolution status

| Previous finding | Status | Assessment |
|---|---|---|
| B1 — Undetectable child-side write failures | ✅ Resolved | The guarantee is correctly limited to runner-observable failures. The remaining limitation is explicit. |
| B2 — Exit-code/verdict inconsistency | ✅ Resolved | Exact matching pairs, completed-task requirement and rejection of missing or duplicate verdicts. |
| N1 — Watcher exits permanently after STALL | ✅ Resolved | Explicit re-arming with preserved start time. |
| N2 — Orphaned watcher | ✅ Resolved | Cleanup covers every terminal state. |
| N3 — Watcher startup race | ✅ Resolved | Waits for run-directory publication or task termination. |
| N4 — Pre-execution error format | ✅ Resolved | Minimal, bounded two-line format. |
| N5 — Oversized run-directory paths | ✅ Resolved | Explicit path restrictions. |
| N6 — Truncated structural fields | ✅ Resolved | Structural output takes priority over excerpt content. |
| N7 — Original commands-file lifecycle | ✅ Resolved | Explicit cleanup after completion. |
| N8 — Deduplication scope | ✅ Resolved | Phase A only, with an explicit regression test. |
| N9 — Environment-error overpromise | ✅ Resolved | Success criterion now matches recognized error semantics. |
| N10 — Invalid extra returning 126/127 | ✅ Resolved | Explicit distinction between FAIL and ERROR recovery. |
| N11 — Cancellation escalation | ✅ Resolved | Five-second grace period followed by process-group `KILL`. |
| N12 — Runner stderr leakage | ✅ Resolved | Dedicated `runner.err` and pre-initialization suppression. |

All seven additional acceptance scenarios recommended in v3 are covered, along with the requested manual background integration cases.

## 2. New findings

These are implementation-level corrections. None requires another architectural revision.

| # | Flaw | One-line fix |
|---|---|---|
| N1 | **Commands-file creation can fail partially.** If the heredoc write fails after a valid `full:` line, the resulting truncated file could still pass validation while omitting feature commands. | Require successful `mktemp` and heredoc completion before launching the runner, treating either failure as ERROR. |
| N2 | **The runtime ERROR summary does not define interrupted phase counts.** If A2 encounters an environment error out of five commands, the meaning of `PHASE A: FAIL (1/5 commands passed)` is unclear because three commands never executed. | Define count semantics for aborted phases or omit phase summaries entirely on ERROR. |
| N3 | **Runtime error reasons have no explicit byte cap.** Only pre-execution reasons are limited to 200 bytes, while runtime errors may include long command text or paths. | Apply the same single-line, 200-byte restriction to every error reason. |
| N4 | **The `TMPDIR` length check must apply after resolution.** A short relative path can resolve to an absolute path exceeding the intended limit. | Validate the resolved absolute temporary-directory path before creating the run directory. |
| N5 | **Signal handling has a small race.** Ignoring further signals after printing the verdict leaves a window between printing it and disabling the traps. | Enter the finalization state and disable cancellation traps immediately before emitting the final verdict. |
| N6 | **`INT` testing depends on how the harness launches the runner.** An asynchronously launched Bash process may inherit ignored `SIGINT`, making a naïve background test misleading. | Ensure the interrupt test launches the runner with a signal disposition that permits `SIGINT` handling. |
| N7 | **The unwritable-file test can give misleading results under elevated privileges.** A read-only file may remain writable to the executing user. | Use a deterministic failed append, such as replacing `results` with a directory, or explicitly run the permission test unprivileged. |
| N8 | **The watcher requires access to background-task lifecycle information.** A shell loop inside `Monitor` needs a concrete observable signal for abnormal task termination. | Verify the actual task-state observation mechanism during integration and retain main-agent cleanup as the fallback. |
| N9 | **The excerpt can contain control characters.** Prefixing lines prevents ordinary verdict spoofing, but carriage returns and terminal escape sequences can still distort displayed diagnostics. | Strip or escape nonprinting control characters from the excerpt before applying its byte budget. |

## 3. Acceptance tests worth adding

Four inexpensive additions would strengthen the implementation:

- **Partial commands-file creation** — a failed materialization never launches the runner.
- **Runtime error bounds** — a command exceeding several kilobytes that exits 127 still produces bounded stdout.
- **Mixed FAIL and ERROR** — A1 fails, A2 exits 127, A3 never runs, and the final outcome is ERROR with no fix dispatch.
- **No trailing newline** — a valid final `full:` line without a terminating newline is processed correctly.

These can be included directly in the implementation plan.

## 4. Remaining accepted risks

The following limitations are sufficiently explicit and consistent with the feature's scope:

- Child-side output write failures can remain undetected.
- Exit codes cannot establish whether a command genuinely exercised the intended tests.
- A bounded, unredacted excerpt may expose sensitive diagnostic information.
- Detached descendants may survive cancellation.
- Noisy hangs receive notifications without automatic termination.
- macOS compatibility remains unverified automatically.
- Temporary run directories accumulate.
- Background integration requires manual validation.

I would not reopen any of these decisions for this feature.

## 5. Final assessment

| Review dimension | Assessment |
|---|---|
| Goal and scope | Clear |
| Execution semantics | Sufficiently specified |
| Verdict correctness | Sufficiently specified |
| Output and token constraints | Internally consistent |
| Failure isolation | Sufficiently specified |
| Security assumptions | Explicit |
| Cancellation and monitoring | Ready for implementation validation |
| Skill integration | Complete scope |
| Automated test coverage | Strong |
| Remaining material blockers | **None** |

The spec has reached diminishing returns from further review. The remaining findings belong in implementation tasks and acceptance tests. The next meaningful validation is an executable runner and the manual background integration check.

VERDICT: APPROVED
### Claude's response
APPROVED. The nine implementation-level findings and four extra tests are recorded in the spec's "Implementation notes" section for `/sdd:plan`.
