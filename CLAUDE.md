# CLAUDE.md

Guidance for Claude working in this repository. For what the repo is, the plugin list, and install/update steps, see [README.md](README.md).

## Structure

```
.claude-plugin/marketplace.json  — the `claude-skills` marketplace: lists every plugin
plugins/<plugin>/                — one plugin per directory
  .claude-plugin/plugin.json     — name, version (bump on every change, see below)
  skills/<skill>/SKILL.md        — one skill per directory
  scripts/                       — shell helpers used by the skills (some plugins only)
  scripts/tests/                 — plain-bash tests for those scripts
docs/                            — design docs, specs, plans, review logs, session notes
```

Standalone single-purpose skills go in a top-level `skills/` directory (none at the moment). A group of related skills becomes a plugin under `plugins/` with its own namespace and `plugin.json`.

## Conventions

- **Version bump:** any change to a plugin must bump `version` in its `.claude-plugin/plugin.json` in the same commit. Installed plugins run from a version-keyed cache, so an unbumped change is never picked up (details in README.md, "Updating an installed plugin").
- **Feature docs:** the `sdd` workflow writes `docs/<feature-id>-<slug>-<file-id>-<TYPE>.md` (`SPEC`, `PLAN`, `PLAN-N`, `ISSUE-N-LOG`, ...). All files of one feature share the same `<feature-id>`.
- **Language:** files in the repo (skills, docs, code, commit messages) are written in English.
- **Shell scripts:** must stay Bash 3.2-compatible and work on both Linux and macOS (no `mapfile`, associative arrays or `${v,,}`; try GNU `stat -c` before BSD `stat -f`).

## Tests

There is no root test command. Every plugin's bash tests live in `plugins/*/scripts/tests/` and share a `test_helpers.sh` (not a test itself). Run them all from the repo root:

```bash
for t in plugins/*/scripts/tests/test_*.sh plugins/*/scripts/tests/*.test.sh; do case "$t" in */test_helpers.sh) continue;; esac; [ -f "$t" ] || continue; bash "$t" || exit 1; done
```

- `plugins/spec-driven-development/scripts/tests/run-tests.test.sh` tests `scripts/run-tests.sh`, the runner that `sdd:implement` and `sdd:revise` use to run a plan's tests.
- `plugins/spec-driven-development/scripts/tests/verify-revise-loop.test.sh` tests `scripts/verify-revise-loop.sh`, the unattended verify/revise loop behind `sdd:refine` (uses stub `claude`/`codex`, no real model calls).
- `plugins/spec-driven-development/scripts/tests/check-test-commands.test.sh` tests `scripts/check-test-commands.sh`, which `sdd:plan`, `sdd:implement` and `sdd:revise` run so that a plan's test commands pass the same rules as the loop's.
- `plugins/spec-driven-development/scripts/tests/skill-text.test.sh` greps the `implement`, `revise`, `plan`, `verify` and `refine` skill texts for required wording. When you change those skills, keep it passing.
