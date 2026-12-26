---
name: plan
description: Transforms a SPEC.md, PRD.md, or ISSUE-N.md into a concrete TDD implementation plan saved as docs/<feature-id>-<idea-slug>-<file-id>-PLAN.md (or PLAN-N.md for issues). Enters plan-mode, invokes writing-plans, stops before execution. When invoked with a PRD.md or ISSUE-N.md (complex workflow after /prd), first confirms slug and sets up a branch or worktree before planning. Use when user says "plan me", "plan this", "make a plan from", or wants to turn a spec, PRD, or issue into a step-by-step implementation plan.
---

# Plan — Spec, PRD, or Issue to Implementation Plan

Reads a SPEC.md, PRD.md, or ISSUE-N.md file and produces a TDD implementation plan saved locally. Stops before execution.

## Model & Thinking

Use **Claude Sonnet** (`claude-sonnet`) with **high thinking effort** (`ultrathink`) for all reasoning in this skill.

## Language

Conduct all dialogue with the user — questions, checkpoints, granularity choices, status updates — exclusively in Romanian, regardless of the language the input file was written in.

All deliverables this skill writes (`docs/<feature-id>-<idea-slug>-<file-id>-PLAN.md` or `PLAN-N.md`, commit messages) must always be written in English, independent of the Romanian dialogue above. This applies to the `writing-plans` invocation too: hold the interview in Romanian, but write the plan document itself in English.

## Invocation

Pass the input file path explicitly:

> `/plan docs/<feature-id>-<idea-slug>-<file-id>-SPEC.md`
> `/plan docs/<feature-id>-<idea-slug>-<file-id>-PRD.md`
> `/plan docs/<feature-id>-<idea-slug>-<file-id>-ISSUE-N.md`

If no path is provided, stop and ask: *"Please specify the input file path, e.g. `docs/01-auth-forms-3-SPEC.md`, `docs/01-auth-forms-2-PRD.md`, or `docs/01-auth-forms-5-ISSUE-1.md`."*

## Feature ID Prefix

Every file this skill writes under `docs/` (`PLAN.md` or `PLAN-N.md`) is named `<feature-id>-<idea-slug>-<file-id>-TYPE.md`, reusing the SAME `<feature-id>` carried by the input file's own filename — this plan belongs to the same feature as the SPEC/PRD/ISSUE it was generated from, not a new one — but computing its OWN `<file-id>` (see Algorithm A in Step 1). See Step 1 below.

## Output and Context Rules

These rules govern everything this skill prints to the main conversation — the `writing-plans` invocation and the generated plan document itself are unaffected.

- **Never paste full file contents into the chat.** Do not quote the SPEC/PRD/ISSUE input, the predecessor log, or the generated plan verbatim in the conversation — refer to them by path. OVERRIDE 5 already keeps the plan itself out of the console; extend the same discipline to every file this skill reads.
- **Checkpoints and choices stay short.** Present the fixed option lists (branch strategy, granularity) exactly as specified, with no extra restating of file contents or prior context around them.
- **Status updates are one line each** ("Step 1: input read, slug=`auth-forms`", "Step 5: plan committed") — no recap of steps already completed.
- **If the predecessor log or `git diff` reveals a discrepancy, summarize it in 1-3 lines** in the generated plan (as already specified in Step 1), not as a full quoted diff in the chat.
- **Default to the minimal useful output.** If unsure how much detail to show in dialogue, show less and offer to expand on request.

## Process

### Step 1 — Read the input file

Read the file at the provided path. If it does not exist, stop and tell the user.

Determine the **input type** and extract `<feature-id>`, `<idea-slug>`, and `<file-id>` from the input filename, then compute the output path — the output reuses the SAME `<feature-id>` as the input, since the plan belongs to the same feature, but gets its OWN newly-computed `<file-id>`:

Given a name like `01-auth-forms-3-SPEC.md` or `01-auth-forms-5-ISSUE-1.md`: `<feature-id>` is the numeric segment at the start (`01`). Strip the `.md` extension and the `<feature-id>-` prefix. Then strip the known type suffix from the right (`-SPEC`, `-PRD`, or `-ISSUE-<N>` — keep `<N>` as the issue number when present). What remains ends in `-<file-id>` — that is the file-id. The rest, with that trailing numeric suffix removed, is `<idea-slug>`.

Examples:
- `docs/01-auth-forms-3-SPEC.md` → type = SPEC, feature-id = `01`, slug = `auth-forms`, file-id = `3`
- `docs/01-auth-forms-2-PRD.md` → type = PRD, feature-id = `01`, slug = `auth-forms`, file-id = `2`
- `docs/01-auth-forms-5-ISSUE-1.md` → type = ISSUE, feature-id = `01`, slug = `auth-forms`, file-id = `5`, issue = `1`

The output path always gets a freshly-computed `<file-id>` (see Algorithm A just below) — it never reuses the input's own file-id:
- SPEC or PRD input → output = `docs/<feature-id>-<idea-slug>-<new-file-id>-PLAN.md` (e.g. `docs/01-auth-forms-4-PLAN.md`)
- ISSUE-N input → output = `docs/<feature-id>-<idea-slug>-<new-file-id>-PLAN-N.md` (e.g. `docs/01-auth-forms-6-PLAN-1.md`)

**Algorithm A — computing `<file-id>` for a new file.** Before writing the output plan file (in OVERRIDE 5 / Step 4), calculate `<file-id>`:
1. List the files in `docs/` that start with `<feature-id>-<idea-slug>-` (e.g. `ls docs/ | grep '^<feature-id>-<idea-slug>-'`).
2. From each name found, extract the numeric segment immediately after `<idea-slug>-` and before the next hyphen — that is the existing file-id of that file.
3. The new `<file-id>` = (the largest number extracted) + 1, or `1` if no file starts with `<feature-id>-<idea-slug>-`.

#### Predecessor log check (ISSUE inputs only)

If the input type is ISSUE and `N > 1`:
1. Check whether a predecessor log exists using **Algorithm B**: search with the glob `docs/<feature-id>-<idea-slug>-*-ISSUE-(N-1)-LOG.md` — same `<feature-id>` as this run's input, since every file for this feature shares it. If more than one result appears, use the one with the highest file-id.
2. If it does not exist (the prior issue not yet implemented or not yet logged), no-op — current behavior unchanged.
3. If it exists, read only that one file (not a glob of all prior issues) and hold it as **supplemental** context for Step 4 — it never overrides the current issue's spec, the PRD, or what the actual code shows.
   - If the log's `## Verification` reads "Not yet verified," treat its claims as lower-confidence and say so in the generated plan.
   - If the log's content contradicts the codebase, follow the codebase and add a short "Prior log discrepancy" note in the generated plan describing what differed.

### Step 2 — Branch setup (PRD and ISSUE inputs only)

**Skip this step entirely if the input is a SPEC.md** — the branch or worktree was already established by `/spec`.

When invoked with a PRD.md or ISSUE-N.md, the session is on the main branch because `/prd` merges back before handing off. Before planning, establish the workspace.

#### ⛔ CHECKPOINT 1 — Slug confirmation (MANDATORY, do not skip)

The slug was extracted from the filename. Propose it to the user and **wait for explicit confirmation before continuing**. The user may correct it if the filename doesn't reflect the right slug. Do NOT proceed until the user approves or corrects it.

#### ⛔ CHECKPOINT 2 — Branch strategy (MANDATORY, do not skip)

Present exactly these three options and ask the user to choose one — do not reduce to two:
- **1. main** — plan directly on the current branch
- **2. branch** — create and switch to `feature/<idea-slug>` (or `feature/<idea-slug>-<N>` for an ISSUE input)
- **3. worktree** — create a git worktree at `../<idea-slug>` on branch `feature/<idea-slug>` (isolated workspace, recommended for larger plans)

After the user picks, invoke `superpowers:using-git-worktrees` if option 3 was chosen. Set up the chosen environment before proceeding.

### Step 3 — Enter plan-mode

Call `EnterPlanMode` immediately. All work happens in plan-mode to prevent accidental execution.

### Step 4 — Run writing-plans

#### Granularity choice (before invoking writing-plans)

Default to **"Balanced — one step per logical unit of work"** and proceed silently — do not ask the user, since Balanced is already the documented default and re-asking on every run adds friction without adding signal in the common case.

First form your own recommendation from the input content, in qualitative terms (no numeric thresholds). Ask the user **only if your recommendation differs from Balanced**, i.e. the input clearly signals unusually large/complex scope (recommend fewer, larger steps or more, smaller steps) or unusually trivial scope. If your recommendation is Balanced, continue without asking, even when the scope spans several independent subsystems: the user would only be confirming the default, which adds friction without changing the outcome. Example signals that may move the recommendation away from Balanced:
- The description itself calls out unusual risk, migration, or rollback complexity.
- The change is a single-line/trivial fix with no meaningful design decisions.
- The scope is so large or so fragmented that Balanced would produce an unmanageable number of steps.

These examples guide judgment — they don't replace it with a threshold. Broad scope alone is not a reason to ask. When your recommendation differs from Balanced, present exactly these three options in chat, say which one you recommend, and wait for the user's choice:
- **1. Fewer, larger steps** — faster execution, less intermediate validation
- **2. Balanced** (default) — one step per logical unit of work
- **3. More, smaller steps** — maximum checkpoints, more context-switch overhead

Wording must differ by input type: when the input is `ISSUE-N.md` (already a single vertical slice from `prd`), the three options size **implementation tasks within that slice**, not features — replace "steps" wording with "implementation tasks" in the ISSUE-N.md case to avoid re-litigating PRD-level decomposition.

Hold the resulting choice — whether auto-selected Balanced or the user's literal answer to the three-option question (e.g. `"Balanced — one step per logical unit of work"`) — it is interpolated into OVERRIDE 7 below when invoking `writing-plans`.

Use the `Skill` tool to invoke `superpowers:writing-plans` with these overrides:

> **OVERRIDE 1 — input:** The feature description comes from the file read in Step 1, not from conversation context. If a predecessor log was found per the Predecessor log check above, include it as supplemental context (with any lower-confidence or discrepancy notes) alongside the primary input.
>
> **OVERRIDE 2 — output:** Save the final plan to `docs/<feature-id>-<idea-slug>-<file-id>-PLAN.md` (or `docs/<feature-id>-<idea-slug>-<file-id>-PLAN-N.md` for an issue input), using the `<file-id>` computed with Algorithm A in Step 1. Do NOT use the default plan file location.
>
> **OVERRIDE 3 — tests:** For each implementation step, include the specific tests or verification commands that confirm that step is complete. Write tests before implementation code (TDD order).
>
> **OVERRIDE 4 — terminal state:** Stop after the plan is written and approved. Do NOT proceed to `executing-plans` or any implementation step.
>
> **OVERRIDE 6 — agentic worker instruction:** In the generated plan document, replace any "For agentic workers" line with exactly:
> `**For agentic workers:** Use superpowers:subagent-driven-development to implement this plan task-by-task. Each task must follow superpowers:test-driven-development.`
> Do NOT mention superpowers:executing-plans anywhere in the plan.
>
> **OVERRIDE 5 — plan writing & review:** When the plan is ready to be written:
> 1. Before writing, calculate `<file-id>` using Algorithm A (Step 1) if not already computed. Apply OVERRIDE 8's Task N/TOTAL numbering to every task heading, then write the plan directly to `docs/<feature-id>-<idea-slug>-<file-id>-PLAN.md` (or `PLAN-N.md`) without displaying its full content in the console. Just confirm the path.
> 2. Check the `## Test Commands` section with the script `sdd:refine` relies on: `bash "<base>/../../scripts/check-test-commands.sh" "<plan-path>"` (`<base>` is this skill's "Base directory for this skill"). If it reports a format error, fix the plan and run it again until it prints `test commands: OK`; never change what a command does to get there. An error that says `TO CONFIRM` stays: tell the user `sdd:refine` cannot run until that command is filled in. Run it again after every later change to the section.
> 3. Tell the user: *"Plan written to `docs/<feature-id>-<idea-slug>-<file-id>-PLAN.md`. Please review it and let me know if you have any changes or if you approve."*
> 4. If the user provides feedback, update the file accordingly — including reapplying OVERRIDE 8 and OVERRIDE 9 if the tasks changed — and ask again.
> 5. When the user explicitly approves (e.g. "looks good", "approve", "done", "ok"), return control — do NOT commit here.

> **OVERRIDE 7 — granularity:** A granularity was determined above this invocation (auto-selected Balanced, or the user's explicit choice). Include that choice **verbatim** here (e.g. "OVERRIDE 7 — granularity: the user chose 'Balanced — one step per logical unit of work'; size all plan steps accordingly"), since writing-plans is an invoked skill, not a typed API — the constraint only takes effect if it is literally present in this prompt.

> **OVERRIDE 8 — task numbering:** Write every task heading as `### Task N/TOTAL: [Component Name]` instead of the default `### Task N: [Component Name]`, where `TOTAL` is the total number of tasks in the plan's current draft. This lets anything that echoes a task's title later — most importantly the per-task subagent labels `superpowers:subagent-driven-development` produces during `/implement` (e.g. "Implement Task 4: ...") — carry the total task count too, so progress is visible without opening the plan file. Count the `### Task` headings once the full task list is drafted to get `TOTAL`, then stamp it into every heading; recompute and restamp `TOTAL` on every write of the plan document, not just the first — OVERRIDE 5 steps 1 and 3 both call back to this, since a feedback round can add, remove, or merge tasks and leave a stale count otherwise. This numbering lives only in this plan's headings; it doesn't require any change to `writing-plans` itself.

> **OVERRIDE 9 — test commands section:** Right after the plan's title/header block and before the first task, include a `## Test Commands` section with exactly these two entries:
> - **Feature tests:** one command (or a short list of commands) that runs every test this plan adds, plus any existing tests it modifies, plus the plan's automated verification commands. It is the union of the per-task test and verification commands, gathered in one place, so it can be run quickly and repeatedly. The per-task commands stay in each task as well.
> - **Full suite:** the project's complete test command, the one that also runs all pre-existing tests. Find it in `CLAUDE.md`, `README`, `package.json` / `pyproject.toml` / `Makefile` scripts, or CI config. If it cannot be determined, do not invent one: write `TO CONFIRM` and ask the user during the plan review (OVERRIDE 5, step 2).
>
> The section holds exactly one `- **Feature tests:**` entry and exactly one `- **Full suite:**` entry, never repeated. Each entry is a single line with no continuation lines (no wrapped or indented follow-on lines, no trailing `\`, no nested bullets). Every command is wrapped in its own backtick-delimited segment. The Feature tests entry may hold one or more such segments on its line. Separate the Feature tests segments with `, ` only, with no words or other punctuation between them (no `and`, `then`, `;`), because `sdd:refine` rejects the line otherwise. The Full suite entry is exactly one command in exactly one backtick segment (chain steps inside that one command if needed, e.g. with `&&`). A command cannot itself contain a backtick character, since a backtick ends its segment.
>
> Both entries hold only executable, non-interactive, terminating, single-line shell commands, each runnable on its own from the repo root (no `cd`/`export` carried between segments, no watch mode, no servers left running): `sdd:implement`, `sdd:revise` and the verify-revise loop feed them verbatim to a test-runner script. Put manual checks (anything a person must look at or do) under a separate `## Manual verification` heading outside `## Test Commands`, never in either entry. Every command must exit 0 exactly when its check succeeds, because the runner counts any other exit as a failure: write a "must find nothing" check negated, e.g. `! grep -rn 'TODO' src/`, never as a bare `grep`.
>
> Keep the two apart because they serve different purposes: the implementation and fix loops run only Feature tests (seconds to minutes) so each iteration is fast, while Full suite (which can take many minutes on a mature project) runs once as a final regression gate. Recompute and rewrite the Feature tests entry on every write of the plan, as OVERRIDE 8 does for task numbering, since feedback rounds can add or remove tasks.

Follow every other writing-plans step as written.

### Step 5 — Commit

After `writing-plans` returns (user has approved the plan):

1. `git add docs/<feature-id>-<idea-slug>-<file-id>-PLAN.md` (or `PLAN-N.md`)
2. `git commit -m "docs: add implementation plan for <idea-slug>"`

Do NOT push. Do NOT skip this step. Do NOT wait for additional user input — approval in Step 4 is sufficient.

### Step 6 — Confirm stop

After committing, say:

> *"Plan saved to `docs/<feature-id>-<idea-slug>-<file-id>-PLAN.md`. To implement, run `/implement` with the plan file path."*

⛔ **HARD STOP — do not continue past this point.** ExitPlanMode approval is approval of the plan document only — it is NOT authorization to implement. The plan file is the only deliverable of this skill. Return control to the user immediately after Step 6.

## Output

- `docs/<feature-id>-<idea-slug>-<file-id>-PLAN.md` — TDD implementation plan derived from a SPEC.md or PRD.md
- `docs/<feature-id>-<idea-slug>-<file-id>-PLAN-N.md` — TDD implementation plan for a single vertical slice, derived from an ISSUE-N.md

## Common Rationalizations

| Rationalization | Reality |
|---|---|
| "I'll figure it out as I go" | That's how you get a tangled mess and rework. 10 minutes of planning saves hours. |
| "The tasks are obvious, no need to write them" | Writing tasks surfaces hidden dependencies and forgotten edge cases. |
| "Planning is overhead" | Planning is the task. Implementation without a plan is just typing. |
| "I can hold it all in my head" | Context windows are finite. Written plans survive session boundaries and compaction. |

## Hard Rules

- Do NOT invoke `executing-plans` or any implementation skill.
- Do NOT write code.
- Do NOT start executing — that is the user's decision in a new session.
- Always read the input file before invoking writing-plans.
- Always run Step 2 (branch setup) for PRD and ISSUE inputs — do NOT skip it even if you think the branch already exists.
- Always commit after user approves — do NOT skip Step 5. Do NOT push.
