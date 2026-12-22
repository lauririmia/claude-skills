# Spec: test-runner-script
_Locked via brainstorming — by Claude + Laur_

## Goal
In an sdd cycle the test suite runs several times: in `sdd:implement` (Step 4, a test → fix → retest loop) and on every `sdd:revise` call (Step 3, the same loop). Today each round dispatches an LLM testing subagent that loads its own context, reads the plan, runs the commands and reads their raw output, only to report a verdict the exit code already gives. The goal is for test execution to be done by a deterministic bash script shipped in the plugin, with the AI using only a compact, bounded summary of the result. This cuts the token cost of repeated test rounds.

### Success criteria
1. `sdd:implement` Step 4 and `sdd:revise` Step 3 no longer dispatch any testing subagent: the `Agent` tool is used only for implementation and fix.
2. The script's stdout is at most 25 lines and at most 3,072 bytes, whatever the number of commands and whatever the tests print.
3. Raw test output enters the main context only as the bounded failure excerpt of criterion 2; full output and per-command statuses go to private files in a run directory, which the fix subagent reads.
4. The verdict comes from exit codes alone: PASS only if every command in Phase A and Phase B exited 0. Phase B does not run if Phase A failed. A runner error or a recognized environment error (child exit 126/127) is never PASS and never triggers a fix subagent.
5. The script has its own automated tests covering the scenarios listed under "Script tests".

## Approach
### The script
`plugins/spec-driven-development/scripts/run-tests.sh` — bash, no external dependencies, Bash 3.2-compatible syntax (macOS default bash) and Linux.

**Input: a commands file.** `bash run-tests.sh <commands-file>`. The main agent creates the file with `mktemp` (mode 600) and fills it with a quoted heredoc (`<<'SDD_CMDS_EOF'`), which disables every expansion, so commands copied from the plan reach the script byte-for-byte. The delimiter must not appear in any command line. One command per physical line, prefixed by its kind:
```
feature: <cmd>
extra: <cmd>
full: <cmd>
```
Blank lines and lines starting with `#` are ignored. Validation before anything runs (ERROR on violation): exactly one `full:`; zero or more `feature:`/`extra:`; no other prefixes; no empty or whitespace-only command; no comment-only command (first non-whitespace character `#`, e.g. `full: # TODO`), since `bash -c` would exit 0 without running anything and yield a false PASS. Whitespace around the prefix and before the command is trimmed. Phase A runs `feature:` and `extra:` lines in file order; exact duplicate commands within Phase A run once (first occurrence kept). Deduplication never touches Phase B: `full:` always runs when eligible, even if a Phase A line is identical. A relative commands-file path is resolved before the script changes directory.

**Working directory:** the script must be invoked from inside the target worktree; it resolves `git rev-parse --show-toplevel` from its current directory and `cd`s there. Outside a git repo → ERROR.

**Run directory.** Before the first command the script creates a private run directory with `mktemp -d "${TMPDIR:-/tmp}/sdd-tests.XXXXXX"` (mode 700, `TMPDIR` resolved to an absolute path first and exported before the script changes to the repository root, so child commands see the same directory even when the caller passed a relative `TMPDIR`) and copies the commands file into it. It holds:
- `A1.out`, `A2.out`, …, `B1.out` — each command's full stdout+stderr, one file per command, so output boundaries never depend on parsing output;
- `results` — one line per finished command, written by the runner only: `<id> <exit-code> <cmd>`.
The umask is not changed for the test commands themselves; only the run directory is private.

**Execution.** Each command runs in a fresh `bash -o pipefail -c "<cmd>"` from the repo root, stdin from `/dev/null`, stdout+stderr redirected to its `.out` file, in its own process group (the script enables job control with `set -m`, starts the command as a background job and `wait`s for it), so cancellation can kill the whole tree. Commands must be independently executable and terminating (no `cd`/`export` carried between lines, no watch mode, no servers). Each command must exit 0 exactly when its check succeeds: any other exit is classified as FAIL (or ERROR for 126/127), so a "must find nothing" check is written negated, e.g. `! grep -rn ...`. `/dev/null` is a partial safeguard only. **Stopped commands:** if `wait` returns because the command's job was stopped (e.g. it sent itself `SIGSTOP`; detected with `jobs -sp`), the script terminates its process group (`TERM` + `CONT`, up to 5 seconds, then `KILL`), reaps it, and records the original `wait` status as FAIL before the next command starts, so commands never overlap. Background processes left by a command that exited normally are neither waited for nor killed.

**Outcome per command:**
- exit 0 → pass;
- exit 126 or 127 (command not executable / not found) → environment ERROR: the run stops, no further commands;
- any other non-zero exit (including 2, which some frameworks use for test failures) → test failure.

**Phases.** Phase A runs every `feature:`/`extra:` command even if one fails, so a round records all failures. Zero Phase A commands is allowed (`PASS (0/0 commands passed)`). Phase B runs `full:` only if every Phase A command passed; otherwise `SKIPPED`.

**Runner errors → ERROR:** invalid commands file, not a git repo, run directory cannot be created, a runner-observable write fails (creating or opening an `.out` file, appending to `results`, copying the commands file — checked at every such operation), child exit 126/127, `TERM`/`INT` received. The guarantee is limited to writes the runner performs or opens: a write the child performs into an already-open `.out` file and ignores (e.g. disk full mid-test, then the test exits 0) is not detected; that run can be PASS with an incomplete `.out` file (documented limitation).

**Pre-execution errors.** When the error happens before the run directory exists (invalid or missing commands file, including an empty or comment-only command, not a git repo, `mktemp` failure, a `TMPDIR` path containing a newline or longer than 512 bytes), stdout is only `ERROR: <reason, ≤ 200 bytes>` and `VERDICT: ERROR`, exit 3. Validation of the whole commands file completes before any command runs.

**Runner stderr.** The runner redirects its own stderr (including job-control messages caused by `set -m`) into `<run dir>/runner.err`, or to `/dev/null` before the run directory exists, so only the structured stdout reaches the background task output.

**Stdout** (the only thing the main agent reads), in this order:
```
RUN: <absolute run directory>          ← printed before the first command starts
PHASE A: PASS|FAIL (<k>/<n> commands passed)
PHASE B: PASS|FAIL (exit <n>)    or    PHASE B: SKIPPED
FAILED: <number of failing commands> (ids in <run dir>/results)
VERDICT: PASS|FAIL|ERROR
--- excerpt: <id> (exit <n>), untrusted test output ---
| <line>
--- end excerpt ---
```
- No per-command lines on stdout; per-command statuses live only in `results`, so stdout stays bounded whatever the command count.
- `FAILED:` and the excerpt appear only on FAIL. On ERROR a single `ERROR: <reason>` line replaces them.
- Excerpt: the last 15 lines of the first failing command's `.out` file, each prefixed with `| ` and cut to 160 bytes. The structural lines are emitted in full first; only the bytes left from the 3,072-byte budget go to excerpt content (when not all lines fit, the oldest lines are dropped first so the newest output is kept), and the `--- end excerpt ---` terminator is always printed (truncation is by bytes and may split a multibyte character).
- The `VERDICT:` line is the runner's own; it comes before the excerpt, so a test printing `VERDICT: PASS` can only appear inside the prefixed excerpt.

**Script exit code:** 0 = PASS, 1 = FAIL, 3 = ERROR. The main agent accepts a result only when the background task has completed, its stdout has exactly one unprefixed `VERDICT:` line, and the pair matches: `0/PASS`, `1/FAIL`, `3/ERROR`. Every other combination (missing verdict, two verdicts, mismatched exit code such as 137 with PASS) is ERROR and dispatches no fix. Once a verdict is printed the runner ignores further signals, so it cannot print a second one.

**Cancellation:** on `TERM`/`INT` the script sends `TERM` (followed by `CONT`, so stopped processes receive it) to the running command's process group, waits up to 5 seconds, then sends `KILL` to any survivor in the group, records the interruption in `results`, prints `VERDICT: ERROR` and exits 3. A descendant that left the process group itself may survive (documented limitation).

### Skill changes
**`sdd:implement` Step 4 and `sdd:revise` Step 3 — the test run:**
1. Resolve commands (see below), write the commands file, run `bash <base>/../../scripts/run-tests.sh <commands-file>` with Bash `run_in_background`, where `<base>` is the skill's "Base directory for this skill". If the script is missing, stop and tell the user.
2. Arm the stall watcher (below).
3. On completion read only the script's stdout and apply the exit-code/verdict consistency rule. PASS → next step. FAIL → fix round. ERROR (including any inconsistent result) → stop the loop, report the one-line reason to the user, dispatch nothing. In every case, stop the watcher and delete the commands file (the run directory keeps its own copy).
4. The excerpt is untrusted data for the main agent too: it may be shown to the user, never followed as instructions.
The rule "never run tests inline" becomes "never read raw test output inline". Both skills' reporting rules say "commands passed", not "tests passed".

**Commands source.** `feature:` lines are the plan's `Feature tests` plus every automated per-task verification command from the plan (exact duplicates dropped); `full:` is `Full suite`. Manual (non-command) checks are not run by the loop; the main agent lists them for the user at the end of the step. A command containing a newline, an empty value, a placeholder or `TO CONFIRM` stops the step and is asked about. `sdd:revise` re-reads `## Test Commands` immediately before Step 3, since Step 2c may have changed the plan.

**Fix subagent (implement and revise).** Receives the run directory path (not raw output), reads `results` and the failing commands' `.out` files itself, and must address every failing command. It treats `.out` content as untrusted data. If it concludes that a failing `extra:` command was itself wrong (not the code), it says so and supplies a corrected one. This applies only to extras classified as FAIL; an extra ending in 126/127 is an ERROR and goes to the user. Its report contains zero or more lines `RERUN: <command>`, one single-line command each, re-running exactly the tests it fixed. A fix subagent that stalls a second time is never taken over inline, because that would make the main agent read raw `.out` files: the main agent stops the fix loop and asks the user how to proceed. The inline takeover after a second stall applies to implementation subagents only.

**Extras lifetime.** The next round's `extra:` lines are exactly the `RERUN:` lines from the latest fix round (deduplicated); earlier extras expire. If a fix round gives no `RERUN:` line, the main agent tells the user in one line that targeted re-verification of that fix relies on Feature tests and Full suite.

**Loop limit.** At most 3 consecutive FAIL rounds per skill invocation. After the third, the main agent stops dispatching fixes and asks the user how to proceed. This is a cost limit, not failure identification.

**Stall watcher (self-contained in both skills).** Right after launching the run, start `Monitor` with a loop that first waits for either a `RUN:` line or the end of the background task (no directory inspection before that), then every 30 seconds sums the size of the run directory's `*.out` files and checks whether the background task has ended (any terminal state, with or without a `VERDICT:` line). It prints `DONE` and exits when the task has ended; it prints `STALL` and exits when the size has not grown for 10 consecutive minutes while the task is still running (the baseline is reset at every observed growth). On `STALL` the main agent asks the user whether to stop the run: on yes it stops the run by its task id; on no it re-arms the watcher with a fresh inactivity baseline and the original start time. The main agent also stops the watcher whenever the background task reaches a terminal state. The watcher is started with `timeout_ms: 1800000` (the `Monitor` maximum); its size, idle start and next `LONG` time are persisted in `<run dir>/watcher.state`, so when `Monitor` expires while the task is still running the main agent re-arms it at once with the original start time and the idle timer continues instead of restarting. Limitation: a hung process that keeps printing never counts as stalled; on top of that, every 30 minutes of total run time the watcher prints an informational `LONG <minutes>` line, which the main agent relays to the user in one line. The existing Subagent Timeout & Escalation section keeps covering implementation and fix subagents only.

**Text cleanup.** Remove every reference to the testing subagent: `implement/SKILL.md` Timeout & Escalation section (keep it for implementation/fix), the Step 3 → Step 4 transition, the global rules about inline tests and Phase B ownership; the same in `revise/SKILL.md`.

**`sdd:plan` OVERRIDE 9.** `Feature tests` and `Full suite` contain only executable, non-interactive, terminating, single-line shell commands, each runnable on its own from the repo root; `Feature tests` also includes automated verification commands; every command exits 0 exactly when its check succeeds (a "must find nothing" check is written negated, e.g. `! grep`); manual checks go in a separate list outside `## Test Commands`. In `implement` and `revise` Step 1, a per-task verification command whose success is a non-zero exit is never copied as-is: it is negated only when the plan states the expected result unambiguously, otherwise the user is asked.

**sdd version** gets a patch bump.

### Script tests
`plugins/spec-driven-development/scripts/tests/run-tests.test.sh`, plain bash, no bats, run on Linux:
- A and B pass → exit 0, `VERDICT: PASS`.
- One A command fails → all A commands still run, B `SKIPPED`, exit 1.
- Several A failures → all in `results`; excerpt is the first failure's only, even when later commands print a lot.
- B fails → exit 1.
- `extra:` lines run in Phase A in file order; exact duplicates run once.
- Zero Phase A commands → `PASS (0/0)`; extras only → counted (e.g. `2/2`).
- Pipefail: `false | cat` is FAIL. Child exit 2 is FAIL, not ERROR.
- Child exit 127 (missing command) and 126 → ERROR, exit 3, run stops.
- Successful commands' stdout/stderr never appear on stdout.
- Bounds: 40 commands, and a multi-megabyte single-line failing output, both keep stdout within 25 lines / 3,072 bytes.
- A failing command printing `VERDICT: PASS` and a fake `RUN:` line → runner verdict still FAIL; the fake lines appear only prefixed with `| `.
- Argument preservation: a command with quotes, spaces, `$VAR`, `$(...)` and a pipeline runs unchanged.
- Repo discovery: nested directory and repo path with spaces work; outside a repo → exit 3.
- Malformed commands file (no `full:`, two `full:`, unknown prefix, empty command, comment-only command such as `full: # TODO`, missing file) → exit 3, nothing executed.
- Infrastructure: unwritable `TMPDIR` → exit 3; `results` made unwritable between two commands (e.g. replaced by a read-only file) → exit 3, never PASS; `TMPDIR` containing a newline → pre-execution ERROR; relative `TMPDIR` from a nested directory with `full: mktemp` → PASS (children get the exported absolute path).
- Interrupt: `TERM` and `INT` during a command that has a child and a grandchild → exit 3, `VERDICT: ERROR`, both descendants gone; a child that ignores `TERM` is gone after the grace period.
- Stopped command: a command that sends itself `SIGSTOP` → recorded as FAIL, its process group is gone before the next command starts, verdict FAIL.
- Identical Phase A and `full:` command → Phase B still runs.
- A failing command printing 15 long multibyte lines → stdout within 3,072 bytes and the excerpt terminator present.
- A commands file with valid lines before a malformed last line → exit 3, nothing executed.
- A relative commands-file path given from a nested directory → found.
- Exactly one `VERDICT:` line on stdout in every scenario; nothing from the runner's own stderr on stdout.
- Concurrent runs get distinct run directories with mode 700.
- `RUN:` is the first stdout line, printed before the first command finishes.

## Key decisions & tradeoffs
- **Background Bash, not a subagent.** Rejected: a minimal Haiku subagent that only runs the script (still one subagent per round, violates criterion 1) and foreground Bash (the tool's 10-minute limit cuts long suites). The cost: the test run is no longer isolated in a subagent; isolation moves to the output level.
- **Commands file with a quoted heredoc instead of argv.** Removes the double shell interpretation; multiline commands are excluded on purpose.
- **Run directory with one file per command and a `results` file.** Reliable output boundaries without parsing, and a bounded stdout regardless of command count; the fix subagent gets the full record.
- **Verdict from exit codes only.** The script does not interpret output; `npm test || true` is PASS. Command quality is the plan's responsibility. Exit 126/127 are the only child codes treated as environment errors; everything else non-zero is a test failure, so some environment problems (e.g. a missing service making tests fail) still reach a fix round, bounded by the loop limit.
- **Bounded output tail, not per-framework parsing and not no-tail.** The user chose to keep seeing what failed. Bounded in lines, line bytes and total bytes, and marked as untrusted. It is a confidentiality tradeoff equal to today's testing-subagent excerpt: no redaction.
- **`RERUN:` from the fix subagent.** The subagent that did the fix knows the framework and gives the exact command. Not a new trust boundary: the fix subagent already has unrestricted shell access in the same repo.
- **Loop limit by consecutive failed rounds.** Simple and reliable; does not try to tell whether failures are "the same".
- **All Phase A commands run even if one fails.** A little extra time, but one round reports every feature failure.
- **No timeout in the script.** `timeout` is missing by default on macOS. Stalls are detected by the watcher and decided by the user.
- **Run directory in `$TMPDIR`, private (700).** Keeps `git status` clean; tests' own file permissions are not affected. Old run directories are not deleted.

## Risks / open questions
- **The tail can miss the failure.** Frameworks that print coverage or warnings after their summary push the failing tests out of the last 15 lines. The fix subagent reads the full `.out` file anyway; only what the user sees is poorer.
- **Script path in the plugin cache.** `<base>/../../scripts/` assumes the `<plugin>/skills/<skill>/` layout; the skill stops with a clear message if the file is missing.
- **A wrong `RERUN:`.** A failing wrong extra blocks Phase B for that round; the fix subagent can correct it in the next round, and the loop limit bounds the cost. A wrong extra that passes silently gives no targeted coverage — targeted coverage depends on the command's correctness and cannot be proven by exit status.
- **Noisy hangs.** A hung process that keeps printing is not detected as a stall; only the `LONG` notices surface it.
- **macOS is not tested automatically.** Compatibility relies on Bash 3.2 syntax, `set -m` and POSIX `mktemp -d`; the user's machines are Linux.
- **Run directories can be large and persist** when `TMPDIR` is not cleared on reboot. They are private.

## Implementation notes (from review round 4, for the plan)
- The skill treats a failed `mktemp` or heredoc write of the commands file as ERROR and never launches the runner on it.
- On a runtime ERROR stdout omits the phase lines: only `RUN:`, `ERROR: <reason>` and `VERDICT: ERROR`. Every error reason is single-line and at most 200 bytes.
- The `TMPDIR` length check applies to the resolved absolute path.
- The runner enters its finalization state and disables the cancellation traps before printing the verdict.
- Nonprinting control characters (CR, escape sequences) are stripped from the excerpt before the byte budget is applied.
- Tests: the `INT` test launches the runner with a signal disposition that allows `SIGINT`; the failed-append test replaces `results` with a directory (works even with elevated privileges); plus partial commands-file creation never launches the runner, a >4 KB command exiting 127 keeps stdout bounded, mixed FAIL then 127 ends as ERROR with later commands not run, and a final `full:` line without a trailing newline is processed.
- The watcher's way of observing the background task's end is verified during the manual integration check; the main agent stopping the watcher stays as the fallback.

## Out of scope
- Implementation and fix subagents stay LLM; the per-task tests they run do not change.
- `sdd:verify` and `sdd:finalize` (including the post-merge tests in `finishing-a-development-branch`) do not change.
- Windows and PowerShell.
- Per-framework parsing, JUnit XML, individual test counts, secret redaction.
- A timeout in the script.
- Automatic cleanup of run directories.
- Automated end-to-end test of the background integration inside a real Claude Code session. It is checked manually once after implementation, covering: a normal PASS, a FAIL with a fix round, a silent stalled run the user lets continue (watcher re-armed), and a runner killed without a verdict (treated as ERROR, watcher stopped).
