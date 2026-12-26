# Spec: verify-revise-loop
_Locked via brainstorming — by Claude + Laur Irimia_

## Goal

The manual cycle `/clear` → `/sdd:verify <plan>` → `/sdd:revise` repeats many times per feature and needs the developer present at every iteration. This feature adds to the sdd plugin (`plugins/spec-driven-development/`) a bash script that runs the verify → revise loop on its own until a clear outcome, including unattended overnight, plus a thin skill `/sdd:refine <plan> [--max N]` that starts the script in the background from the current session and reports a summary when it ends. Every verify runs in a fresh `claude -p` process (clean context, equivalent to `/clear`); every revise continues that verify's session (`--resume`), so it sees the REVISE findings exactly as in today's manual flow. The loop stops on its own and leaves a report.

User: the developer who runs the sdd pipeline on any project, in a repository they trust.

## Approach

### Components

1. **`plugins/spec-driven-development/scripts/verify-revise-loop.sh`** — the loop script. Invocation: `bash verify-revise-loop.sh <plan-path> [--max N] [--timeout MIN] [--test-timeout MIN]`. Its usage header and `--help` state prominently that every Claude call runs with `bypassPermissions`, so it is for trusted repositories only. Can be run directly from a terminal; that is the supported way to run independently of any Claude Code session (e.g. overnight under `tmux`/`nohup`).
2. **Loop mode in `verify` and `revise`** — enabled only by an exact invocation grammar (see the loop-mode sections). Any other invocation keeps manual behavior identical to today.
3. **New skill `plugins/spec-driven-development/skills/refine/SKILL.md`** — invoked as `/sdd:refine <plan> [--max N]`.
4. **`plan` skill contract tightened** (OVERRIDE 9): `## Test Commands` holds exactly one `- **Feature tests:**` entry and exactly one `- **Full suite:**` entry, each on a single line with every command as its own backtick-delimited segment, no continuation lines; and manual checks go under a `## Manual verification` heading. Existing compliant plans (e.g. `docs/01-test-runner-script-3-PLAN.md`) already satisfy this.
5. **Tests:** plain-bash `plugins/spec-driven-development/scripts/tests/verify-revise-loop.test.sh`, with fake `claude` and `codex` (stubs) first on `PATH` — no real model calls. `skill-text.test.sh` is extended with the required wording for loop mode in `verify`/`revise`, for `refine`, and for the tightened `plan` contract.
6. **Version:** sdd `1.9.20` → `1.10.0` in `plugins/spec-driven-development/.claude-plugin/plugin.json`.

### Feasibility gate (first task of the implementation plan)

Before building the loop, a real (non-stub) smoke run uses a throwaway instrumented plugin named `sdd` (two tiny skills `verify`/`revise` that print recognizable markers and dispatch one trivial `Agent` subagent) and executes the exact production command lines from this spec — `--session-id`, `--resume`, `--plugin-dir` on both calls, `--permission-mode bypassPermissions`, `--output-format text`, stdout protocol — with the real sdd also installed from the marketplace, both from a terminal and launched in the background from inside a Claude Code session. It must confirm: (a) the `--plugin-dir` copy wins over the installed plugin on both calls; (b) `--resume` continues the same conversation and invokes the skill; (c) the `Agent` dispatch works in print mode; (d) the nested background start works after `unset CLAUDECODE`. Results are recorded in the plan. If any of (a)–(d) fails, implementation stops and the spec is reopened (no fallback is built speculatively).

### Arguments and preconditions (checked before the first iteration; failure → exit 2, reason on stderr, no report section)

- `--max`, `--timeout`, `--test-timeout`: positive decimal integers of at most 4 digits (checked as strings before any arithmetic), then normalized as base 10 (`10#$n`); `--max` 1–100, timeouts 1–1440 minutes. Missing value, zero, non-numeric, duplicate or unknown flag → exit 2. Defaults: `--max 10`, `--timeout 30`, `--test-timeout 60`.
- The plan path is resolved against the original cwd before any `cd`, canonicalized, must lie inside the current worktree, must be a readable regular file and consist only of `[A-Za-z0-9._/-]` (anything else, e.g. whitespace or shell metacharacters, is refused), and its name must match `<feature-id>-<slug>-<file-id>-PLAN.md` or `...-PLAN-<N>.md`.
- cwd is inside a git worktree with a valid HEAD on a named branch (detached HEAD and unborn branches refused); the branch is not `main`/`master` and not the resolved review base; the review base resolves, using exactly verify's Step 1b algorithm (`git symbolic-ref --short refs/remotes/origin/HEAD` with the `origin/` prefix stripped, else `main`, else `master` — a local branch name); that name and its commit are pinned for the run. No unresolved merge conflict exists in the index. The script then `cd`s to `git rev-parse --show-toplevel`.
- No initialized submodule is dirty: `git status --porcelain=v1 --ignore-submodules=none` shows no submodule entry, and `git submodule foreach --recursive --quiet` finds no submodule whose own `git status --porcelain` is non-empty; otherwise exit 2 with the submodule path (submodule contents are not fingerprinted). Uninitialized submodules are allowed (nothing is checked out to change).
- `claude`, `codex` and `git` are on `PATH`; `run-tests.sh` exists next to the script.
- The plan's test commands are valid (see "Test commands").
- Lock (acquired before any filesystem mutation, including the `info/exclude` setup, which therefore runs after it): atomic `mkdir "$(git rev-parse --git-common-dir)/sdd-verify-revise-loop.lock"` (repository-wide, so linked worktrees exclude each other); after acquisition the script writes its PID, start time and plan path into it. If the directory already exists — live, stale, or without metadata — the script refuses with exit 2 and prints the lock's contents plus the manual recovery command (`rm -r <lock-dir>` once the user has confirmed no loop is running). There is no automatic stale-lock reclamation. The cleanup trap is installed only after acquisition and removes the lock only if it still holds this run's PID.
- The report destination is safe and actually ignored (see "The report"); this runs after the lock.
- A dirty working tree does NOT block the start (user decision); the list of initially dirty paths is recorded in the report.
- Once all preconditions pass, the script prints exactly one line to stdout, `SDD-LOOP-RUN: <run-id> <report-path>` (`run-id` = start timestamp + PID). From then on, every catchable termination (normal stop, error, report-write failure, `TERM`/`INT`) prints exactly one final `SDD-LOOP-EXIT: <run-id> <code>`. Nothing else goes to stdout.

### The report

- Path: `<repo root>/<plan file name without .md>-VERIFY.md` (e.g. `01-test-runner-script-3-PLAN-VERIFY.md`). Uncommitted.
- Safety, checked at preflight and again before every write: refused (exit 2) if the path is tracked by git, is a symlink, exists and is not a regular file, or has a link count > 1.
- Exclusion: the script ensures the file named by `git rev-parse --git-path info/exclude` (works in linked worktrees; created if missing; a separating newline added if the file does not end with one) contains the root-anchored exact rule `/<report file name>`, with gitignore metacharacters (`\ * ? [ ! #` and leading/trailing space) escaped. It then confirms with `git check-ignore -q -- <report file name>`; if the report is still not ignored (e.g. an overriding negation rule), exit 2.
- Append-only: one section per run, `## Run <run-id>` with date/time, the canonical repo-relative plan path, `--max`/`--timeout`/`--test-timeout`, branch, starting HEAD, initially dirty paths (a path list only: line-level attribution of later edits to those files is not claimed). Per iteration, `### Iteration <k>`: the verify session id (for `claude --resume <id>`), the raw `SDD-LOOP-VERDICT` and the script's effective decision, the blocking issues (type, key, title), the non-blocking P3 issues, the revise result (fixed / not real / total), the paths the revise changed (from the change manifest), the test result (runner `VERDICT:` line and run-dir path).
- Stop record: `### Stop: <reason>`, `phase` (one of `preflight`, `lock`, `verify`, `revise`, `fingerprint`, `commands`, `tests`, `issue-log`, `report`), exit code, the failed child's exit status if any, and a diagnostics excerpt of that child's stderr — at most 20 lines and 2 KB, control characters stripped, inside an indented code block so it cannot form Markdown headings. On a successful stop it also lists the plan's manual checks (see "Test commands").
- When the stop comes after a revise started (completed or not) that no later verify judged — tests failing after revise, a timeout, error or interruption during or after that revise — the stop record says: "remaining issues = last verified findings (iteration k); changes since revise k started are unverified", and lists the paths changed since the pre-revise manifest when it can still compute them.
- Repository-derived values rendered in the report or issue log (paths, issue titles, reasons, commands) are escaped for Markdown: control characters stripped, and anything that could start a heading or break a line rendered as inline code.
- Written incrementally after every step; every write is checked, and a failed write stops the loop with exit 2 (reason on stderr).

### Child calls and postconditions

Every external child — each `claude` call and each runner call — goes through one wrapper that, in this order: starts it in its own process group (`set -m`) with a watcher; waits for it; on timeout or cancel sends `TERM` to the child, waits up to 10 s, then `KILL`s its process group; after the child ends by any path, sends `TERM` then `KILL` to whatever is left of its process group (so descendants do not outlive it), and only then kills and reaps the watcher. A timeout recorded by the watcher takes precedence over any output. Then, **before any outcome decision is taken**, the postconditions run (the ones that depend on a marker, such as the `SDD-LOOP-BASE` comparison, run as part of response validation, still before any decision):

1. The repo root and the symbolic branch are the same as at start, and HEAD is valid (new commits on that branch are allowed; switching branch or detaching is not). The review base, re-resolved with the same algorithm, still has the pinned name and commit (an `origin/HEAD` change or a base-branch update mid-run → exit 2, since it would change verify's review scope); after a verify, its `SDD-LOOP-BASE:` line must name the same branch and commit. No submodule has become dirty and no unresolved conflict exists. The plan is still a readable regular file.
2. The plan's test commands are still valid and the Full suite command is byte-identical to the one read at start. The Feature command set: after a **revise**, it must be a superset of the last accepted set (additions allowed, removal or replacement → exit 2) and becomes the accepted set; after a **verify** or a **runner** call it must be exactly equal to the accepted set.
3. After a **verify**: the change manifest (below) must equal the one recorded just before that verify, except for the intent-to-add registrations verify Step 1b makes. The only permitted transition is: a path whose status was `??` before verify has status ` A` (index column blank, worktree column `A` — the form git shows only for intent-to-add; ordinary staging shows `A `) after verify, with an identical worktree content record, and its new index entry is the only index change for that path. A genuinely staged file — empty or not — never matches; any other difference — content, mode, index, HEAD — → exit 2 ("verify modified the implementation"), so the code that tests and later steps see is exactly the code verify judged.
4. The report destination is still safe (as above), is still the same file it was when created (inode recorded at creation; recreation → exit 2 — ordinary replacement detection within the trusted-repo model, not a guarantee against inode reuse), and is still ignored (`git check-ignore`).

Any failed postcondition → stop, exit 2, no further child is launched.

Known limitation: if the runner itself is stopped or unresponsive and is `KILL`ed before its own trap runs, a test command in the runner's separate process group can survive; this is documented, covered by a test that shows the behavior, and not fixed (no change to `run-tests.sh`).

### One iteration k (1 ≤ k ≤ MAX)

1. **Verify.** Generate a UUID (`uuidgen`, fallback `/proc/sys/kernel/random/uuid`, fallback from exactly 16 bytes `od -An -N16 -tx1 /dev/urandom` with version-4 and variant bits set; failure → exit 2) and run through the wrapper, under `--timeout`:
   `claude -p --session-id <uuid> --plugin-dir <plugin-dir> --permission-mode bypassPermissions --output-format text "/sdd:verify <repo-relative plan path> --loop"`
   stdin `/dev/null`, stdout and stderr to separate files in the private temp dir. `<plugin-dir>` = `<script-dir>/..`. A non-zero `claude` exit → stop, exit 2.
2. **Validate the verify response (stdout only).** Every line starting with `SDD-LOOP-` must be well-formed; allowed here are only `SDD-LOOP-ISSUE:`, `SDD-LOOP-BASE: <branch> <commit>` (exactly once before the issue lines, the base verify actually reviewed against; required unless the verdict is an `ERROR` raised before the base was resolved, in which case its absence is accepted and the original error is reported) and `SDD-LOOP-VERDICT:`. Numeric fields in any marker (ordinals, counts) are at most 4 digits, checked as strings before arithmetic.
   - `SDD-LOOP-ISSUE: <n> <TYPE> <KEY> <title>` — `n` the issue's iteration-local ordinal, `1, 2, …` in order without gaps or duplicates; `TYPE` ∈ `PLAN`, `DOD`, `P0`, `P1`, `P2`, `P3`; `KEY` one token in which every byte outside `[A-Za-z0-9._/-]` is percent-encoded (`%XX`, so `%` itself is `%25`); `title` non-empty, in English.
   - The last non-empty line is `SDD-LOOP-VERDICT: PASS|REVISE|ERROR [reason]`, appearing exactly once.
   - Anything else → protocol error: stop, exit 2. `ERROR` → stop, exit 2, with the reason.
3. **Decide (the script is the only authority).** Blocking issues = every `PLAN`, `DOD`, `P0`, `P1`, `P2` line (identified by ordinal). A `PASS` with blocking lines, or a `REVISE` with no issue lines, is a protocol error (exit 2). No blocking issues (PASS, or REVISE with P3 only) → final test gate (step 8).
4. **Repetition.** The blocking key set (`TYPE KEY`, sorted, deduplicated) equals any earlier iteration's set in this run → stop, exit 1: "suspected repetition (same blocking keys as iteration j)"; j = k−1 is a repeat, j < k−1 an oscillation.
5. **Max.** If k = MAX → stop "max iterations", exit 1 (no revise that would never be judged).
6. **Revise.** Record the pre-revise change manifest (below) and run through the wrapper, under `--timeout`:
   `claude -p --resume <uuid> --plugin-dir <plugin-dir> --permission-mode bypassPermissions --output-format text "/sdd:revise --loop"`
   From the moment revise starts, the working tree counts as potentially changed-but-unverified until a later verify judges it.
   Validation (stdout only): the allowed reserved lines are `SDD-LOOP-DISPOSITION: <n> FIXED|NOT_REAL <reason>` — exactly one per blocking ordinal of this iteration, no ordinal of a P3 or unknown issue, no duplicates; `reason` non-empty, in English — and `SDD-LOOP-REVISED:`, exactly once, as the last non-empty line, either `SDD-LOOP-REVISED: <fixed> <not_real> <total>` (non-negative integers that must match the counted dispositions and the number of blocking issues) or `SDD-LOOP-REVISED: ERROR <reason>` (then no completeness check). Anything else, `ERROR`, or a non-zero exit → stop, exit 2.
7. **Outcomes of revise.** `fixed = 0` → the dismissed issues are listed with revise's reasons, labeled "dismissed by investigation, pending developer decision"; then a **second opinion** (below), or, if it was already used in this run or a dismissed issue is the failing test gate, stop "no confirmed defects", exit 1. Manifest unchanged → stop "no progress", exit 1. Otherwise run the tests (runner call through the wrapper, under `--test-timeout`, see "Tests"): `PASS` → iteration k+1; `FAIL` → stop "tests failing after revise", exit 1; `ERROR`, inconsistent output or timeout → stop, exit 2.
8. **Final test gate** (step 3 found no blocking issues, including on iteration 1). Record the manifest, run the tests: `PASS` with the manifest unchanged by the test run → stop with success, exit 0 ("PASS with dismissed issues" if any issue was dismissed during the run); `PASS` but the test run changed the repo → stop "tests modified the repository", exit 2; `FAIL` → stop "verify found no blocking issues but tests fail", exit 1; `ERROR`/timeout → exit 2.

### Second opinion

A revise that rejects every blocking issue must not approve its own rejections, and must not end a run that has no confirmed defect without a verdict. Once per run, when `fixed = 0` and no dismissed issue is the failing test gate, the loop goes on to the next iteration, and from then on every verify is called as `"/sdd:verify <plan> --loop --dismissed '<file>'"` (the cumulative `TYPE KEY title: reason` list, in the private temp dir). That verify reviews independently, leaves out a finding whose listed reason holds, and reports it again if the reason does not hold. Outcomes:

- no blocking issues → final test gate (step 8);
- the same findings reported again → stop "suspected repetition" (step 4), exit 1: the developer decides, no cycle;
- other blocking issues → revise as usual; a further `fixed = 0` stops "no confirmed defects", exit 1.

A success with a non-empty dismissed list exits `0`, with the stop reason starting "PASS with dismissed issues", and the list (with reasons) is in the report and in the issue log.

### Change manifest and progress

The manifest is a deterministic snapshot of repository state, stored in the private temp dir. Records are read from NUL-delimited git output, each path is hex-encoded (`od -An -v -tx1`, whitespace removed; `-v` so repeated blocks are never collapsed to `*`) so the record is one newline-free line, and the records are sorted with `LC_ALL=C sort` (no reliance on GNU `sort -z`) — one record per path, so arbitrary filenames (spaces, tabs, newlines) are safe:

- a metadata record of its own type (not a path record, so it cannot collide with a filename) holding `git rev-parse HEAD`;
- the whole index: `git ls-files -s -z` (mode, blob id, stage, path — covers staging, intent-to-add and mode changes);
- the status of every path: `git status --porcelain=v1 -z --untracked-files=all` (XY codes; for rename/copy records both the source and the destination path get a record);
- for every path that is modified, added, renamed or untracked in that status: its worktree type and content — regular files as `git hash-object --no-filters -- <path>` plus the executable bit, symlinks over the exact link target bytes, piped from `readlink` straight into `git hash-object --stdin` without command substitution (which would strip trailing newlines; never followed), deleted paths as `-`.

Any other file type, any hashing failure, or a submodule entry that is dirty → stop, exit 2 (phase `fingerprint`). `git hash-object` avoids `sha*sum`/`shasum` differences between Linux and macOS. "Unchanged" = byte-identical manifests. This is equality of git-visible state plus the explicitly fingerprinted worktree content, not of the whole filesystem (e.g. a clean tracked file hidden by filters or ignored mode changes is not re-hashed). Concurrent edits to the repo by other tools during a run are unsupported; a snapshot that is internally inconsistent (a path vanishing between the listing and the hashing) → exit 2. Changed paths (reported per revise) = the paths whose records differ between the two manifests, plus the files in commits made since the pre-revise HEAD (`git diff --name-only -z <old-HEAD> HEAD`). The report is excluded by the ignore rule. A change confined to the plan or issue log still counts as progress (it may resolve a PLAN issue); the next verify judges it.

### Test commands

`## Test Commands` must appear exactly once (up to the next `## ` heading). It must contain exactly one line starting `- **Feature tests:**` and exactly one starting `- **Full suite:**`, with no indented continuation lines under either; the Feature line's backtick-delimited segments are its commands (at least one), the Full line must have exactly one segment. Each command is validated as `revise` Step 1 does today: non-empty, single line, not a placeholder (`<...>`), not `TO CONFIRM`. Any violation → invalid (exit 2: phase `preflight` at start, `commands` in a postcondition). By the `plan` contract Feature tests is already the union of the per-task test and automated verification commands, so the script does not re-collect per-task commands.

**Tests.** For each runner call the script writes a commands file (`feature:` per accepted Feature command, `full:` for the Full suite) in the private temp dir and runs `bash <script-dir>/run-tests.sh <file>`. It accepts only the runner's contract (exit 0/PASS, 1/FAIL, 3/ERROR with exactly one unprefixed `VERDICT:` line).

**Manual checks.** The lines under the plan's `## Manual verification` heading (any heading text starting with "Manual verification"), up to the next `## `; if there is none, the report says "no manual verification section in the plan".

Fixtures from real plans in this repo (e.g. `docs/01-test-runner-script-3-PLAN.md`) and malformed variants (duplicate entries, continuation lines, two Full segments, placeholders) are part of the tests.

### Issue log

Only for issue-derived plans (`...-PLAN-<N>.md`) whose `ISSUE-N-LOG.md` exists (located like verify's Algorithm B; never created). Division of responsibility: `revise` in loop mode still updates `## What was built` (and `## What's new in the app`) as today when a fix warrants it; loop-mode `verify` and `revise` never touch `## Verification`; the script owns `## Verification` alone and replaces its content once, at the stop, from the authoritative outcome:

- exit 0 → `Verified` (nothing was fixed) or `Verified after fixes` (at least one issue FIXED), with a bullet per issue revise marked FIXED during the run (from the dispositions), a bullet per dismissed issue with its reason and, labeled non-blocking, a bullet per P3 finding of the **final** verify only (earlier P3s stay in the run report).
- exit 1 → `Discrepancies remain`, with: the stop reason as the first bullet; the last verified blocking issues; dismissed issues labeled "dismissed by investigation, pending developer decision"; on a test failure, the failed test gate itself as the outstanding blocker, with the failed commands read from `<run-dir>/results` (lines `<id> <exit> <cmd>`; a line with a non-zero exit is a failure; if the file is missing or a line is malformed, the bullet says "failed commands unavailable, see <run-dir>") and the run-dir path; and the unverified-changes note where applicable.
- exit 2 / interrupted → left unchanged.

Rules: everything outside the `## Verification` section's content is preserved byte for byte (tested); the file must contain exactly one `## Verification` heading, otherwise the log is left unmodified and the run ends with exit 2 (phase `issue-log`). The new log is written to a temp file in the same directory, checked, given the original's permissions and moved over the original with `mv` (atomic rename), so an interruption never truncates it. Finalization order: (1) the script determines the provisional outcome; (2) it updates the issue log — the atomic rename is the commit point; a validation or rename failure changes the outcome to exit 2 (phase `issue-log`) with the log untouched; (3) only then does it write the stop record with the definitive reason and exit code, plus `issue log: updated|unchanged|failed`; (4) it prints `SDD-LOOP-EXIT`. If step 3 fails, the script exits 2 and the `SDD-LOOP-EXIT` line is authoritative; the log may then already be updated (the one documented case). An interruption after the commit point leaves the log updated and is recorded as interrupted. All bullets are in English: the loop-mode skill texts require English titles and reasons; the script does not attempt language detection.

### Interruption and temp files

- `TERM` (and `INT` when running in the foreground) on the script: cancels the current child through the wrapper, writes `### Stop: interrupted`, prints `SDD-LOOP-EXIT`, releases its lock, exits 143/130. `TERM` is the supported cancel for background runs (a background shell may ignore `INT`).
- Before starting `claude`, the script runs `unset CLAUDECODE` (nested calls from `/sdd:refine`).
- Temp files live in a private `mktemp -d` directory (mode 700), removed on every exit path; runner run dirs are kept and their paths reported.

### Exit codes

`0` — success (no blocking issues and the final test gate passed). `1` — stopped without success (max iterations, no progress, no confirmed defects, suspected repetition, tests failing). `2` — precondition, protocol, postcondition or environment error. `130`/`143` — interrupted.

### Loop mode in `verify`

- Grammar: loop mode only when the arguments are exactly `<plan-path> --loop` (two whitespace-separated tokens, `--loop` last), or `<plan-path> --loop --dismissed '<file>'` (second opinion).
- Steps 1–5 run as today. Every point where the skill would ask the user becomes `SDD-LOOP-VERDICT: ERROR <reason>`: base branch not determinable (Step 1b), Codex unavailable / non-zero exit / timeout (Step 3), a failed or unavailable subagent dispatch or incomplete review (Step 2).
- Step 6 (issue log) and Step 7 (finalize offer) are skipped — the script owns the `## Verification` section.
- After the usual report, it emits `SDD-LOOP-BASE: <branch> <commit>` (the base it resolved in Step 1b and reviewed against), then one `SDD-LOOP-ISSUE:` line per issue from Steps 2–4, numbered `1, 2, …` in order, then `SDD-LOOP-VERDICT:` as the final line. Titles are in English. Verify must not modify tracked or untracked files other than its Step 1b `git add -N` registrations (the script enforces this). Key: Codex → the file path from `— path:lines` (lines dropped; `unknown` if absent); DoD → the item label, spaces replaced by `-`; PLAN → the affected file path, or `plan`. PASS/REVISE is decided as today; the script makes the blocking decision.

### Output channel for markers

`claude -p --output-format text` prints only the last assistant message. All `SDD-LOOP-*` markers of a call (`BASE`/`ISSUE`/`VERDICT` for verify, `DISPOSITION`/`REVISED` for revise) must therefore be in that last message, not in earlier intermediate messages. The `verify` and `revise` loop-mode texts require this, and the script validates stdout as one whole response. This was confirmed by the feasibility gate (Task 1).

### Loop mode in `revise`

- Grammar: loop mode only when the arguments are exactly `--loop`. A pasted problem description that contains `--loop` among other text is manual mode.
- Step 1 reads the issues from the verify in the same (resumed) session and keeps only the blocking ones (`PLAN`, `DOD`, `P0`–`P2`); P3 issues are not addressed.
- Steps 2a–2c run as today, except that in 2c the issue log's `## Verification` section is not touched (the script owns it); the `## What was built` update stays. Every blocking issue must end classified as FIXED (REAL and fixed) or NOT_REAL, reported by its ordinal as `SDD-LOOP-DISPOSITION: <n> FIXED|NOT_REAL <English reason>`; an investigation or fix that fails or cannot finish makes the whole response `SDD-LOOP-REVISED: ERROR <reason>`.
- Steps 3 and 4 are replaced by the disposition lines followed by the final line `SDD-LOOP-REVISED: <fixed> <not_real> <total>`. The script runs the tests.
- It asks no questions: every point where it would ask becomes `SDD-LOOP-REVISED: ERROR <reason>`.

### The `refine` skill

- Requires the plan path (asks for it otherwise, as verify does); accepts `--max N`. Before building any shell command it validates the raw arguments: the path must match `[A-Za-z0-9._/-]+` and `N` must be 1–4 digits; anything else (including a single quote) is refused with an explanation, never escaped.
- States once, before starting, that the loop runs every Claude call with `bypassPermissions`, so it is for trusted repositories only, and that the run lives as long as this Claude Code session; for an overnight run independent of the session it gives the direct terminal command.
- Starts `bash "<base>/../../scripts/verify-revise-loop.sh" '<plan>' [--max N]` (the already-validated arguments single-quoted, both here and in the terminal command it shows) with Bash `run_in_background: true` and waits at most 120 s for the `SDD-LOOP-RUN:` line in the task output (polling the output file). Found → one line ("started, report in `<path>`"), and the user is free. The task ended without it → relays the stderr reason and stops. Neither after 120 s → tells the user the start is unconfirmed and gives the task id and output path.
- On the completion notification: reads only the `## Run <run-id>` section matching its own run id and gives a 3–5 line summary (stop reason, iterations, remaining issues — marked unverified where the report says so — manual checks, exit code from `SDD-LOOP-EXIT`). If that section is missing or has no stop record, it summarizes only the `SDD-LOOP-EXIT` code and the task's stderr, without inferring an outcome. If the task ended with no `SDD-LOOP-EXIT` line, it reports an abnormal termination (e.g. `SIGKILL`) with the task's observed status, and mentions that a lock may be left for manual removal. It does not restart the loop and does no finalize/merge/push.
- Dialogue in Romanian, like the other sdd skills.

### Implementation constraints

- The feasibility gate stays the first task; no manifest or protocol work before it passes.
- Deterministic pieces — argument parsing, test-command extraction, response validation, manifest generation, issue-log transformation — are separate functions, each tested on its own (the script can be sourced by the tests without running the loop).
- One state machine: all children go through the one wrapper, and all stops go through the one finalization routine, so no failure path skips cleanup or produces conflicting outcomes.
- No further flags, features or recovery mechanisms beyond this spec.

## Key decisions & tradeoffs

- **The script runs the tests, not revise.** `revise` Step 3 depends on background tasks + `Monitor`, i.e. between-turn notifications, not guaranteed in `claude -p`. Running them from the script is deterministic, has no 10-minute Bash-tool limit and gets its own `--test-timeout` (the runner itself waits indefinitely). Cost: the script parses `## Test Commands`, and revise's fix loops on FAIL are lost — a FAIL stops the loop.
- **The script is the only authority on outcomes**, including the issue-log status. Skills report findings and actions; every child passes the same postconditions before its output is used; the script validates whole responses, decides blocking status, enforces limits and runs the final test gate.
- **Coarse repetition key** (`TYPE + file path / DoD label / plan`), compared against every earlier iteration (catching oscillation too). Two different bugs in the same file look like a repetition → a false stop, accepted (user decision): it hands control back sooner, labeled "suspected", and the report has the titles. Giving verify the previous list would spoil its clean context.
- **No automatic stale-lock recovery.** A crash leaves a lock the user removes by hand; simpler and race-free compared with cross-platform reclamation.
- **`--plugin-dir` with the script's own plugin**, so loop mode always matches the script, subject to the feasibility gate; no speculative fallback.
- **`--session-id` chosen by the script** rather than parsing `session_id` from JSON. Line markers over `--output-format json`/schemas: easy to stub; strict whole-response validation addresses their fragility.
- **Loop mode via an exact argument grammar**, not an environment variable: the skill is text; the model sees arguments, not the environment.
- **Max iterations counts verifies**; no revise after the last one.
- **`bypassPermissions` on every call** (user constraint). Mitigations: trusted-repo warning in `refine`, postconditions after every child, the Full suite frozen and Feature commands append-only. Sandboxing/credential isolation is not provided.
- **Dirty working tree allowed** (user decision). Revise agents may touch pre-existing uncommitted changes; the initial dirty-path list and per-revise changed paths make that visible, but nothing prevents it.
- **Report in the repo root, excluded by its exact name** (verified with `git check-ignore`) rather than stored under `.git`: the user wants it next to the code.

## Risks / open questions

- **Feasibility gate outcomes** (plugin precedence, skills via `--resume`, subagents in print mode, nested background start) are unknown until the first plan task runs; any failure reopens the spec.
- **Cost and duration.** 10 iterations × (verify with a subagent + Codex, revise with subagents) can take hours and cost a lot; only `--max`, `--timeout` and `--test-timeout` bound it.
- **Codex output format** may change; the key depends on `— path:lines`. A missing path yields `unknown`, which only coarsens repetition detection.
- **Model-added Feature commands.** Revise may add arbitrary Feature commands, which the script runs; acceptable within the trusted-repo assumption (removal is blocked, addition is not).
- **Orphaned test commands** when the runner is killed before its trap runs (documented limitation, see "Child calls and postconditions").
- **Process-group signaling across Linux/macOS** must be covered by tests on both (Bash 3.2 on macOS).

## Out of scope

- Automatic merge, push or `sdd:finalize` (finalize stays manual).
- Telegram notifications.
- Full per-call logs (the session id in the report stands in for them).
- A stdout summary from the script (stdout carries only the `SDD-LOOP-RUN`/`SDD-LOOP-EXIT` lines).
- Any change to manual (non-loop-grammar) `verify`/`revise` behavior.
- A cost budget / token limit; sandboxing or credential isolation.
- Fix loops for failing tests inside the loop (FAIL after revise stops it).
- Automatic stale-lock recovery.
- Changes to `run-tests.sh`.
