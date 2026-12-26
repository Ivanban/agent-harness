# Task file format

Used by the planner to write task files in `planning/tasks/pending/`. Executors and testers do not need to read this file. In single-run mode, task IDs are 3-digit numbers (`001`, `002`, ...); in parallel runs (`--run <slug>`), task IDs are run-scoped (`<slug>-01`, `<slug>-02`, ...) so concurrent branches never collide.

`Skills:` is optional: omit it unless the task does something unusual (see the skill index in the project's stack/project rules). `Read:` lists section or rule IDs only, as a fallback for the quoted rules. Every task has a **Rules** section that quotes each spec rule it depends on, verbatim, with its ID, and the conflict line shown below. Keep required reading per task (`AGENTS.md`, stack rules, project rules, the task file) concise — aim for ≤ 6k words (10k hard cap) and about 2–4 files and 4–6 requirements per task so smaller/open-source models execute reliably.

`Verification:` says how the task is checked:
- `unit`: pure logic, tested by a separate tester task written from the spec.
- `unit (tests: <tester-id>)`: when an executor task intentionally changes existing tested behavior or public APIs (breaking old test assertions until its paired tester task updates them). `scripts/run-plan.sh` runs `scripts/check.sh --build-only` on the executor task and runs the full test suite on the paired tester task next.
- `ui-test`, `ui-test (<Suite>)`, or `ui-test (<SuiteA>, <SuiteB>)`: end-to-end UI flow tested by a separate Tester task (`scripts/ui-test.sh`). Pass a single suite or a comma-separated list when a Tester task splits tests across multiple balanced suites so task execution runs `scripts/ui-test.sh --only "<SuiteA,SuiteB>"` (bare `ui-test` runs the full suite). Normal review rounds run `scripts/ui-test.sh --changed <base>` when supported (skipping UI tests for non-UI/core-only changes), while `review --full` always runs the full `scripts/ui-test.sh` as the regression gate.
- `preview`: UI/visual output checked by the stack's preview/visual tool (if configured in `.harness/stacks/<stack>/automation.md`).
- `device` or `manual`: behavior only visible in the running app/service/browser that automated UI tests cannot cover (visual polish, animations, real hardware/OS integrations); surfaced in the Reviewer's `## Sign-off Brief` under *Spot-check manually* for Step 5 (`scripts/run-plan.sh signoff`).
- `spike (<qa-file>)`: exploratory spike validating platform or integration assumptions before dependent tasks run; `scripts/run-plan.sh execute` commits the spike and stops immediately until the developer validates it using `<qa-file>` and re-runs `execute`.
- `build-only`: glue code with no logic of its own.

```md
# 00N — Title                    <- or `<slug>-01 — Title` in parallel `--run <slug>` mode

Role: Tester                     <- only for test tasks; omitted means Executor
Read: a/R4, a/R7, b/R5           <- `<spec>/<ID>` citations only; fallback for the Rules section
Skills: <skill-name> (<ref.md>)  <- optional; omit unless unusual work
Depends on: 00M
Verification: unit               <- unit | unit (tests: 00M) | ui-test | ui-test (<Suite>[, <SuiteB>]) | preview | device | manual | spike (<qa-file>) | build-only

## Goal
One or two sentences.

## Files
- Create: path
- Modify: path

## Rules
Quoted verbatim from the spec, each with its `<spec>/<ID>` citation (e.g. **`engine/R4`**). Rules the quoted text leans on but that are not quoted are named as `see engine/R14 (not quoted)`. Design values are quoted from `design-tokens.md` by token ID (e.g. `design-tokens/T-10`) when applicable.
If a quoted rule conflicts with the spec, the spec wins. Flag it, don't resolve it.

## Requirements
Numbered, concrete, referencing the quoted rules (e.g. `engine/R4`).

## Acceptance criteria
Checked according to `Verification:` (unit tests, preview/visual render, or QA file).
- Builds with no new warnings.
- Specific, checkable items (e.g. worked example E4 produces the expected values).

## Out of scope
What not to touch.

## Handover
Appended by the executor or tester at the end of the task (`AGENTS.md`, *Handover*). The planner leaves it out.
```
