# Documentation format

Writing conventions and canonical structure for all Markdown documentation in a project using this harness: specs (`docs/spec/`), developer and workflow guides (`README.md`, `AGENTS.md`, `docs/*-rules.md`, `planning/*.md`), and agent definitions (`.opencode/agents/`).

## Specs (`docs/spec/*.md`)

Every spec file except `docs/spec/README.md` follows this template. Omit sections that do not apply.

```markdown
# <Title in sentence case>

> **Status:** Implemented | Reviewed | Draft | Not written
> **Kind:** Detailed spec | Feature overview | Reference
> **Scope:** `<path>` (or All modules / Product-wide)
> **Boards:** `docs/design/<area>/` (`Board1`, `Board2`)
> **Related:** `spec-a.md`, `spec-b.md`

One to three sentences stating what this spec covers and any key architectural invariant.

## Concept

## Rules

- **<ID>. <Short title>.** Rule body written in present tense.

## API

## Worked examples

## Previews

## Verification

## Out of scope
```

### Metadata block

Placed immediately below the `#` title inside a single blockquote:

- **`Status`**: matches `docs/spec/README.md` (`Implemented`, `Reviewed`, `Draft`, `Not written`, plus an optional parenthetical such as `Implemented (v2)` or `Partial (...)`).
- **`Kind`**:
  - `Detailed spec`: authoritative rules that tasks quote directly.
  - `Feature overview`: cross-cutting summary of a feature whose detailed rules live in other specs. Include this precedence line in the intro paragraph: *"This file is a feature overview. Detailed rules live in the linked specs; on any conflict, the detailed spec wins."*
  - `Reference`: product overview or design token table.
- **`Scope`**: source directories, modules, packages, services, or targets covered by the spec (`Product-wide`, `All modules`, `Cross-cutting`, or exact paths).
- **`Boards`**: omit if no design boards apply. List folder paths and board basenames.
- **`Related`**: omit if none. Comma-separated basenames of related specs.

### Headings and section order

- Use **sentence case** for `#`, `##`, and `###` headings (`# Domain model`, `## Worked examples`, `## Out of scope`). Proper nouns and domain concepts keep their capitalization.
- Use **unnumbered** `##` headings everywhere (never `## 1. Concept`).
- Follow this canonical order (omitting unused sections):
  1. Context (`Concept`, `Product`, `States`, `Terms`)
  2. Rules (single `## Rules`, or topic-grouped sections such as `## Screens`, `## Endpoints`, `## Formatting`)
  3. Data model / API / Format (`## Definition`, `## Schema`, `## API`, `## File format`)
  4. `## Worked examples`
  5. `## Previews` (UI specs) or `## Verification` (non-UI specs)
  6. `## Out of scope`

Permanent architectural and product decisions live in `docs/spec/DECISIONS.md` (grouped by spec filename), not inside live spec files, so agents reading specs do not load superseded history. Transient per-phase rationale from the design chat (rejected alternatives, deliberate deferrals, and key tradeoffs for the current run, ~10–20 lines) belongs in `planning/run/briefs/<slug>.md` (parallel runs) or `planning/run/design-brief.md` (single-run mode) instead: it is gitignored, read by the Planner and Spec Arbiter (never Executors or Testers), and cleaned automatically on merge / `scripts/clean-run.sh` so `DECISIONS.md` stays compact.

### Rules and rule IDs

- Write every numbered rule as a bullet with a bold ID and bold short title ending in a period:
  `- **R4. Starting an item.** An item starts in one of three ways...`
- **Default to `R1, R2, ...` in every new spec** (no custom per-file prefixes—the `<spec>/` filename qualifier disambiguates across files). Use `E1..` for worked examples, `V1..` for verification items, and `T-...` for design tokens when a spec includes them.
- **Never rename or renumber published rule IDs.** Code comments, tests, linter rules, and scripts cite them directly; legacy specs with custom prefixes keep them and qualify them as `<spec>/<ID>` (e.g. `alarms/AL11b`).
- When a rule is retired, leave a stub instead of reusing its ID:
  `- **R9. Removed.** Short explanation or pointer.`
- Within a section, keep rules in ascending numeric order unless user-flow grouping requires a specific order.
- If a project has specs with legacy non-`R` prefixes, list them in `docs/spec/README.md` so readers can map older references back to their files.

## Writing conventions

Apply these across specs, developer guides, workflow docs, and agent definitions:

- **American English**: `color`, `behavior`, `centered`, `capitalize`, `canceled`, `canceling`, `signaled`, `visualization`, `localization`, `authorized`.
- **Present tense for current truth**: specs describe what the product does now. Update or remove pre-implementation phrasing ("once X is implemented", "before migration starts") when the work lands. Put historical rationale in `docs/spec/DECISIONS.md`.
- **Cross-references**: cite spec rules as `<spec>/<ID>` (`<spec>` is the filename in `docs/spec/` without `.md`), matching code comments, tests, tasks, QA files, and reviews. Repeat `<spec>/` on each rule so citations stay greppable:
  - `` `engine/R4` ``
  - `` (`ui-app/R5`, `ui-app/R6`) `` or `` (`ui-timeline/R1–R4`) ``
  - Inside the same spec file, bare rule IDs (`R4`) are allowed when unambiguous; always qualify cross-spec references (`engine/R4`).
  - For non-spec docs or non-rule sections, cite the file plus the rule ID or italicized section title: `` (`docs/project-rules.md` R1) ``, `` `workflow.md`, *Example — checkout* ``. Never use `§N` section numbers.
- **Units and numbers**: space before units (`16 dp`, `16 pt`, `44 × 44 px`, `1 s`); no space before `%` (`40%`, `35%`). Use the multiplication sign `×` for dimensions.
- **Domain vocabulary**: define project-specific domain terms consistently in `docs/spec/README.md` or `docs/*-rules.md` and use them unchanged across every spec.

## Developer guides, workflow docs, and agent definitions

- **Developer and workflow docs** (`README.md`, `AGENTS.md`, `docs/*-rules.md`, `docs/spec/README.md`, `docs/design/README.md`, `planning/QUESTIONS.md`): use sentence-case unnumbered headings, American English, and the same `<spec>/<ID>` cross-reference style.
- **Context budget**: `scripts/check.sh` checks `AGENTS.md` + `CLAUDE.md` + stack rules + project rules against a 4,000-token budget. Keep those files concise and move extended reference material into `docs/` or on-demand skills.
- **Script-referenced headings**: `harness run-plan` (`cli/Sources/HarnessCore/`) and `.opencode/agents/*.md` cite specific section headings (`Planner`, `QA failures`, `Resume`, `Executor and Tester`, `Reviewer`, `Fix rounds`, `Spec Arbiter`, `Spec Applier` in `.harness/core/docs/AUTOMATION.md`). Keep those headings verbatim unless updating the CLI orchestrator together.
- **Agent definitions** (`.opencode/agents/*.md`): generated by `.harness/bin/harness sync` from `harness.json`. Do not edit generated files directly.
- **Skills (`.agents/skills/`)**: managed by the project's stack skill strategy (bundled in stack, synced via script, or installed externally). Do not manually edit upstream/synced copies.
- **Historical records**: completed tasks (`planning/tasks/done/`), plans (`planning/plans/`), code reviews (`planning/reviews/`), feedback (`planning/feedback/`), and QA logs (`planning/qa/`) are ephemeral per-run scaffolding preserved in Git history and removed automatically on `scripts/run-plan.sh merge <slug>` (or swept on `main` via `scripts/run-plan.sh prune`). `planning/run/archive/` keeps the 10 most recent archived `run.log` directories.
