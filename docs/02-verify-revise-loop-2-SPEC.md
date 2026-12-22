# Spec: verify-revise-loop
_Locked via brainstorming — by Claude + Laur Irimia_

## Goal

The manual cycle `/clear` → `/sdd:verify <plan>` → `/sdd:revise` repeats many times per feature and needs the developer present at every iteration. This feature adds to the sdd plugin (`plugins/spec-driven-development/`) a bash script that runs the verify → revise loop on its own until a clear outcome, including unattended overnight, plus a thin skill `/sdd:refine <plan> [--max N]` that starts the script in the background from the current session and reports a summary when it ends. Every verify runs in a fresh `claude -p` process (clean context, equivalent to `/clear`); every revise continues that verify's session (`--resume`), so it sees the REVISE findings exactly as in today's manual flow. The loop stops on its own and leaves a report.

User: the developer who runs the sdd pipeline on any project.

## Approach

### Components

1. **`plugins/spec-driven-development/scripts/verify-revise-loop.sh`** — the loop script. Invocation: `bash verify-revise-loop.sh <plan-path> [--max N] [--timeout MIN]`. Runs from the root of the verified repo (cwd; the script does `cd "$(git rev-parse --show-toplevel)"`). Can be run directly from a terminal.
2. **Loop mode in `verify` and `revise`** — enabled only by the explicit `--loop` argument in the prompt. Without `--loop`, manual behavior stays identical to today.
3. **New skill `plugins/spec-driven-development/skills/refine/SKILL.md`** — invoked as `/sdd:refine <plan> [--max N]`.
4. **Tests** in plain bash, `plugins/spec-driven-development/scripts/tests/verify-revise-loop.test.sh`, with fake `claude` and `codex` (stubs) put first on `PATH` — no real model calls. `skill-text.test.sh` is extended with the required wording for loop mode in `verify`/`revise` and for `refine`.
5. **Version:** sdd `1.9.20` → `1.10.0` in `plugins/spec-driven-development/.claude-plugin/plugin.json`.

### Preconditions (checked before the first iteration; failure → exit 2, no iteration report)

- cwd is inside a git repo; the current branch is not `main`/`master`.
- The plan file exists and its name matches `<feature-id>-<slug>-<file-id>-PLAN.md` or `...-PLAN-<N>.md`.
- `claude` and `codex` are on `PATH`; `run-tests.sh` exists next to the script.
- The plan has a `## Test Commands` section from which Feature and Full suite commands can be extracted (see below); otherwise exit 2.
- No other loop is already running in the same repo: atomic lock `mkdir "$(git rev-parse --git-dir)/sdd-verify-revise-loop.lock"`; if it exists → exit 2. The lock is removed on any exit (trap).
- A dirty working tree does NOT block the start.

### The report

- Path: `<repo root>/<plan file name without .md>-VERIFY.md` (e.g. `01-test-runner-script-3-PLAN-VERIFY.md`, `...-PLAN-2-VERIFY.md`). Uncommitted.
- The script adds the line `*-VERIFY.md` to `.git/info/exclude` if missing (creating the file if it does not exist), so verify Step 1b's `git add -N` and `git ls-files --others --exclude-standard` never see it.
- Append-only: one section per run, `## Run <YYYY-MM-DD HH:MM:SS>` with the parameters (`--max`, `--timeout`, branch, starting HEAD). Per iteration, `### Iteration <k>`: the verify session id (for `claude --resume <id>`), the verdict, the blocking issues (type, key, title), the non-blocking P3 issues, the revise result (`SDD-LOOP-REVISED`), the test result (the runner's `VERDICT:` line and run-dir path). The section ends with `### Stop: <reason>` and the exit code.
- The report is written incrementally (after every step), so it exists even if the process is killed.

### One iteration k (1 ≤ k ≤ MAX, default MAX = 10)

1. **Verify.** The script generates a UUID (`uuidgen`, fallback `/proc/sys/kernel/random/uuid`, fallback `od` from `/dev/urandom`) and runs:
   `claude -p --session-id <uuid> --plugin-dir <plugin-dir> --permission-mode bypassPermissions --output-format text "/sdd:verify <plan-path> --loop"`
   with stdin `/dev/null`, stdout+stderr to a temp file, under the timeout. `<plugin-dir>` = the plugin directory the script belongs to (`<script-dir>/..`), so loop mode matches the script's version regardless of which sdd version is installed in the cache.
2. **Parse the verdict.** Only unprefixed lines of this form are taken from the output:
   - `SDD-LOOP-ISSUE: <TYPE> <KEY> <title>` — `TYPE` ∈ `PLAN`, `DOD`, `P0`, `P1`, `P2`, `P3`; `KEY` without spaces (see the repetition key).
   - `SDD-LOOP-VERDICT: PASS|REVISE|ERROR [reason]` — exactly one; if missing or more than one → stop, exit 2, reason "missing/ambiguous verdict (loop mode unavailable?)".
   - `ERROR` → stop, exit 2, with the reason.
   - `REVISE` with no `SDD-LOOP-ISSUE` line → treated as a malformed verdict, exit 2.
3. **Success.** `PASS`, or `REVISE` where every issue has `TYPE = P3` → stop with success, exit 0. Fixed rule, not configurable: any `PLAN`, `DOD` or `P0`–`P2` blocks.
4. **Repetition.** The set of blocking keys (`TYPE KEY`, sorted, deduplicated) is identical to iteration k−1's → stop "same blocking issues", exit 1.
5. **Max.** If k = MAX → stop "max iterations", exit 1 (no revise is run that would never be verified).
6. **Revise.** The script records a fingerprint of the repo state (`git rev-parse HEAD` + `git status --porcelain` + a hash of `git diff HEAD`; the report is excluded via `info/exclude`) and runs:
   `claude -p --resume <uuid> --plugin-dir <plugin-dir> --permission-mode bypassPermissions --output-format text "/sdd:revise --loop"`
   under the timeout. The output must contain exactly one line `SDD-LOOP-REVISED: <fixed> <total>` or `SDD-LOOP-REVISED: ERROR <reason>`; missing/ERROR → stop, exit 2.
7. **Progress.** Fingerprint after revise identical to before → stop "no progress", exit 1.
8. **Tests.** The script re-reads `## Test Commands` from the plan (revise may have added regression tests there), writes a commands file (`feature:` for each Feature command, `full:` for the Full suite) and runs `bash <script-dir>/run-tests.sh <file>` in the foreground (no 10-minute Bash-tool limit). It applies the runner's acceptance rule (exit 0/PASS, 1/FAIL, 3/ERROR with exactly one unprefixed `VERDICT:` line). `PASS` → iteration k+1. `FAIL` → stop "tests failing after revise", exit 1. `ERROR` or an inconsistent result → stop, exit 2.

### Extracting test commands from the plan

In the `## Test Commands` section (up to the next `## `): the line starting with `- **Feature tests:**` → each backtick-delimited segment is one command; the line `- **Full suite:**` → the first backtick-delimited segment is the full command. No Feature segment or no Full segment → failed precondition (exit 2) at start, or stop with exit 2 if a revise broke the section.

### Timeout and interruption

- Every `claude -p` call runs in its own process group (`set -m`), with a bash watcher (no GNU `timeout`, which macOS lacks by default). When `--timeout MIN` (default 30) is exceeded: `TERM` to the group, `KILL` after 10 s, stop "timeout", exit 2. The test run has no timeout of its own (the runner has its own mechanisms).
- `INT`/`TERM` on the script: stops the current call's group (claude or runner), writes `### Stop: interrupted` to the report, releases the lock, exit 130/143.
- For nested calls (launched from `/sdd:refine` inside a Claude Code session), the script runs `unset CLAUDECODE` before starting `claude`.

### Exit codes

`0` — success (PASS or P3 only). `1` — stopped without success (max iterations, no progress, same issues, tests failing). `2` — precondition or environment error (main/master, missing plan, `claude`/`codex` missing, lock held, `claude` exit ≠ 0, timeout, missing verdict/revise line, runner ERROR). `130`/`143` — interrupted.

### Loop mode in `verify` (only with `--loop`)

- Steps 1–6 run as today. Any point where the skill would ask the user becomes `SDD-LOOP-VERDICT: ERROR <reason>` and a stop: base branch not determinable (Step 1b), Codex unavailable/exit ≠ 0/timeout (Step 3).
- Step 7 (the finalize offer) is skipped.
- At the end, after the usual report, it emits one `SDD-LOOP-ISSUE:` line per issue from Steps 2–4, then as the last line `SDD-LOOP-VERDICT: ...`. Key: Codex → `<file path>` from `— path:lines` (without lines); DoD → the item label with spaces replaced by `-`; PLAN → the path of the affected file, or `plan`.
- The `PASS`/`REVISE` verdict is decided exactly as today; P3 stays listed (type `P3`), and the "P3 only = success" decision is made by the script.

### Loop mode in `revise` (only with `--loop`)

- Step 1 reads the issues from the verify in the same session (the session is resumed). Steps 2a–2c run as today.
- Step 3 (running tests with `run-tests.sh` + `Monitor`) is skipped — the script runs the tests.
- It asks no questions: any point where it would ask the user becomes `SDD-LOOP-REVISED: ERROR <reason>`.
- Last line: `SDD-LOOP-REVISED: <fixed> <total>` (REAL issues fixed / total issues received).

### The `refine` skill

- Requires the plan path; without it, asks for it (as verify does). Accepts `--max N`.
- Starts `bash "<base>/../../scripts/verify-revise-loop.sh" <plan> [--max N]` with Bash `run_in_background: true`, says a single line ("started, the report will be in `<path>`") and frees the user.
- On the completion notification: reads only the last `## Run` section of the report and gives a 3–5 line summary (stop reason, number of iterations, remaining issues, exit code). Does not restart the loop automatically, does no finalize/merge/push.
- Dialogue in Romanian, like the other sdd skills.

## Key decisions & tradeoffs

- **The script runs the tests after revise, not revise.** `revise` Step 3 depends on background tasks + `Monitor`, i.e. on between-turn notifications, which are not guaranteed in `claude -p`. Direct execution by the script is deterministic and has no 10-minute Bash-tool limit. Cost: the script parses `## Test Commands`, and revise's fix loops on FAIL (max 3) are lost — a FAIL stops the loop.
- **Coarse repetition key.** Comparison on `TYPE + KEY` (file path / DoD label / `plan`), not on the issue text, which varies between runs. Two different bugs in the same file look like a repetition → false stop, accepted: it hands control back sooner, and the report has the details. The alternative (verify receives the previous list) would spoil its clean context.
- **`--plugin-dir` with the script's own plugin.** Guarantees that loop mode exists and matches the script, even if the cache holds an old sdd. Cost: if sdd is also installed in the cache, there are two plugins with the same name (see risks).
- **`--session-id` chosen by the script** instead of parsing `session_id` from JSON — simpler and testable with stubs.
- **Loop mode via the `--loop` argument**, not an environment variable: the skill is text, the model sees arguments, not the environment.
- **Max iterations counts verifies**; after the last verify no revise is run.
- **Explicit `bypassPermissions`** on every call: unattended run, no prompts.
- **Dirty working tree allowed** at start; progress is measured relative to the state before each revise.

## Risks / open questions

- **`--plugin-dir` + installed plugin of the same name.** Not verified whether `/sdd:verify` resolves to the `--plugin-dir` plugin or to the cached one. The plan must include a manual check; if it resolves to the cache, the fallback is for the script to refuse when the installed version is < 1.10.0.
- **Slash skills in `claude -p` and in `--resume`.** Assumed that `"/sdd:verify ..."` as a prompt in print mode invokes the skill; needs manual verification in a real run.
- **`CLAUDECODE` and nested calls.** Assumed that `unset CLAUDECODE` is enough to start `claude -p` from inside a Claude Code session.
- **Cost and duration.** 10 iterations × (verify with a subagent + Codex, revise with subagents) can take hours and cost a lot; there is no cost budget, only `--max` and `--timeout`.
- **Codex output format** may change; the key depends on `— path:lines`. If the path is missing, verify uses `plan`/`unknown` — the loop stays correct, only repetition detection gets coarser.

## Out of scope

- Automatic merge, push or `sdd:finalize` (finalize stays manual).
- Telegram notifications.
- Full per-call logs (the session id in the report stands in for them).
- A dedicated stdout summary from the script.
- Any change to the manual behavior (without `--loop`) of `verify`/`revise`.
- A cost budget / token limit.
- Fix loops for failing tests inside the loop (FAIL after revise stops it).
