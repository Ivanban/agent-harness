# Agent Instructions

Universal workflow and rules for coding agents. Read the project's stack rules (`.harness/stacks/<stack>/rules.md`) and project rules (`docs/*-rules.md`) alongside this file on every task. Role-specific rules for Planner, Tester, and Reviewer live in `.harness/core/docs/AUTOMATION.md` (and `.harness/stacks/<stack>/automation.md`, if present).

## Commands

Run from repo root; never invoke the underlying build or test tool directly.

- `scripts/build.sh`: builds the project and runs all static checks and linters.
- `scripts/test.sh [--build-only]`: runs unit tests (`--build-only` only compiles them). In automated runs the script runs the tests, not the agents.
- `scripts/ui-test.sh [--only <Suite[,SuiteB]> | --changed <base>]` (when present): runs end-to-end UI tests (scoped per task via `Verification: ui-test (<Suite>[, <SuiteB>])`, `--changed <base>` on normal review rounds when supported, and full on `review --full`).
- `scripts/check.sh`: harness sync check, context size, build, and tests in one run.

## Executor workflow

- Implement one task per session. Read only this file, the stack and project rules, the task file, and quoted rules (`Read:` sections by rule ID only; quoted rules take priority). Load only skills/references listed in `Skills:` (usually none).
- Never read other task files, `planning/tasks/done/`, `planning/PLAN.md`, `planning/reviews/`, or git history (`git log`, `git show`). Read `planning/QUESTIONS.md` only to append a question.
- Stay strictly in scope (`Files` and `Requirements`); no drive-by refactors. Existing layout/lint violations outside touched files are fixed only by dedicated refactor tasks.
- Add tests only when `Files` lists them; for signature changes, update existing test call sites only — never expected values.
- Design boards in `docs/design/` (when present) are static mockups: read sizes, spacing, layout, and copy — never port raw markup or literal colors. Report any mismatch between specs, boards, and design tokens in `planning/QUESTIONS.md`.

## Rules (not enforced by tooling)

- **Specs are truth.** Never make design decisions or edit `docs/spec/`. When a spec is ambiguous, contradictory, or missing, log the problem, reason, and exact proposed wording in `planning/QUESTIONS.md` (`blocking` or `wording`) and note it in the handover. Stop the affected part on `blocking` gaps (continue unaffected parts); implement clear intent and continue on `wording`-only issues.
- **Verify recent APIs.** Confirm recent platform/SDK/library APIs against official docs available in context. Never invent signatures; stop and ask if unsure.
- **Build loop.** Run `scripts/build.sh` before handing over; never run or manually test the app. Fix all errors and new warnings in touched files and rebuild. After 3 failed attempts, or failures outside scope, stop and report remaining errors under **Risks**.
- **Config and dependencies.** If a task needs a new project/build setting, manifest permission or capability, module/target, or third-party dependency, stop and report it under **Risks**.
- **Localization handover.** When the project is localized and you change user-facing text, report added/changed/deleted keys and unlisted glossary terms in the handover.
- **Comments and spec citations.** Prefer clear names and types over comments. Never add obvious doc comments or "what" narration, and never duplicate spec prose—cite spec rules as `<spec>/<ID>` (spec filename without `.md`, e.g. `engine/R19`, `alarms/R11b`; repeat `<spec>/` on each rule like `engine/R1, engine/R4` so references stay greppable) in comments, tests, known-issue markers, and handovers. Comment only non-obvious "why", invariants, gotchas, or public core/library API contracts not clear from the signature.
- **English everywhere.** Code, comments, and docs are in English.
- **Security and denials.** Never commit, add secrets/tokens, or add unrequested network calls. Never work around a tool or permission denial (e.g., via shell scripts): stop and report what you needed in the handover.

## Handover

Hand over only code that builds cleanly with no new warnings. End your reply with (and append under `## Handover` in the task file; replace on re-handover with a note on what changed):

- **Build**: last build result (succeeded, or remaining errors).
- **Changed files**: created, modified, deleted.
- **To verify**: visual/preview checks named in the stack rules (if any), with concrete expected results referencing spec rules/examples; manual spot-checks surface in the Reviewer's Sign-off Brief.
- **Risks**: doubts about compilation, behavior, or recent APIs.
