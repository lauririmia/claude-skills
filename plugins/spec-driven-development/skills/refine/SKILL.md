---
name: refine
description: Starts the unattended verify-revise loop (verify-revise-loop.sh) for a plan in the background and reports a short summary when it ends. Use when the user says "refine", "refine this plan", "run the verify/revise loop", or wants the manual /sdd:verify then /sdd:revise cycle repeated automatically. Invoked as /sdd:refine <plan> [--max N].
---

# Refine — Run the Verify/Revise Loop Unattended

Thin wrapper over `scripts/verify-revise-loop.sh`: it starts the loop in the background from this session and reports a summary when the loop ends. The script is the only authority on outcomes; this skill never decides, fixes or re-runs anything itself.

## Language

Conduct all dialogue with the user exclusively in Romanian (Romanian dialogue, like the other sdd skills). Anything written to files or passed to commands stays in English.

## Step 1 — Arguments

The invocation is `/sdd:refine <plan> [--max N]`. If the plan path is missing, ask the user for it (as `sdd:verify` does).

Validate the raw arguments BEFORE building any shell command:

- the plan path must match `[A-Za-z0-9._/-]+` (nothing else: no spaces, quotes or other characters);
- `N` after `--max` must be 1–4 digits;
- no other arguments are accepted.

Anything else, including a single quote, is refused with an explanation of what is allowed. Never escape or sanitize an argument to make it fit.

## Step 2 — Warning (once, before starting)

Tell the user, once, before starting:

- the loop runs every Claude call with `bypassPermissions` (no permission prompts), so it is for trusted repositories and plans only;
- the loop runs only the plan's Feature tests (Phase A), never the full suite (it can take very long); a Feature test that fails after a revise does not stop the loop, it becomes a blocking issue of the next iteration, and the full suite is left to `sdd:finalize`;
- the report is a normal file next to the plan (`docs/<feature-id>-<slug>-<N>-PLAN-VERIFY.md`, `<N>` = the next free file-id of the feature), not ignored by git: it shows up in `git status` and can be committed;
- the run lives as long as this Claude Code session. For an overnight run independent of the session, give the direct terminal command (validated arguments single-quoted):

  ```
  bash "<base>/../../scripts/verify-revise-loop.sh" '<plan>' [--max N]
  ```

## Step 3 — Start in the background

Run the same command with the Bash tool and `run_in_background: true`:

```
bash "<base>/../../scripts/verify-revise-loop.sh" '<plan>' [--max N]
```

`<base>` is this skill's "Base directory for this skill"; `<plan>` and `N` are the already-validated arguments, single-quoted. If the script does not exist at that path, stop and tell the user. Never fall back to running verify/revise another way. Note the task id and output file.

Then wait at most 120 s, polling the task output file, for the `SDD-LOOP-RUN: <run-id> <report-path>` line:

- Found: remember the run id and report path, say in one line that the loop started and where the report will be (`<report-path>`), and the user is free to continue.
- The task ended without it: relay the stderr reason and stop.
- Neither after 120 s: tell the user the start is unconfirmed and give the task id and output file path.

## Step 4 — On the completion notification

Read only the `## Run <run-id>` section of the report whose run id matches the one from `SDD-LOOP-RUN:`; ignore other runs' sections. Give a 3–5 line summary: stop reason, iterations, remaining issues (marked unverified where the report says so), issues dismissed by investigation with their reasons (a `PASS with dismissed issues` result must be reported as such, not as a clean pass), manual checks, and the exit code from the `SDD-LOOP-EXIT: <run-id> <code>` line.

- If that section is missing or has no stop record, summarize only the `SDD-LOOP-EXIT:` code and the task's stderr. Do not infer an outcome.
- If the task ended with no `SDD-LOOP-EXIT:` line, report an abnormal termination (for example `SIGKILL`) with the task's observed status, and mention that a lock may be left behind that must be removed manually.

## Boundaries

This skill does not restart the loop, and does not finalize, merge or push. Next steps (re-run, `sdd:finalize`) are the user's decision.
