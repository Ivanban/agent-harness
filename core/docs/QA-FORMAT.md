# QA / Spike verification file format

Used by the planner to write targeted spike verification files (`planning/qa/<task>-<topic>.md`, referenced by `Verification: spike (<path>)`), or an optional manual QA file when a plan explicitly requests one (`QA: planning/qa/<first task number>-<topic>.md` in `planning/PLAN.md`). Regular feature plans covered by automated unit and UI tests do **not** need a per-use-case QA file — they use the Reviewer's `## Sign-off Brief` and `scripts/run-plan.sh signoff` instead. Executors and testers do not read this file.

## Rules

- **From the spec, never from the code.** Every expected result comes from a spec rule. Put the spec rule citations (`<spec>/<ID>`, e.g. `engine/R4, engine/R7`) in every non-setup use case title (setup use cases like "Create the test data" omit rule citations). Quote UI labels in the QA language specified in `harness.json` / `docs/*-rules.md` (if any), from `docs/spec/` and its glossary.
- **Covers every `Verification: device` / `manual` task.** Each acceptance criterion that needs the running app/service is checked by at least one use case.
- **Concrete.** One action per step and one visible result per step: what appears, what it reads, what status/response occurs. No "works correctly". Give exact values, times, or strings.
- **Self-contained.** A setup use case builds the data the others need. Say when a use case needs a fresh install/database, logged-out state, specific feature flag, or environment setting.
- **Few and short.** About 8–15 use cases and at most 8 steps each (setup use cases are exempt from the 8-step cap). Say what is not tested.
- **Known limits.** List under `**Known limit:**` only behavior explicitly accepted by the spec (cite `<spec>/<ID>`) or a confirmed platform constraint — never to excuse a bug.
- **Screenshots.** Keep screenshot files out of the repository (never commit images). When something looks wrong, take a screenshot, reference it in **What you saw** as `See image Test-<N>` (matching the use case number), and attach it in the design or planner chat.
- **Results values:**
  - `Pass`: matches the expected result. Any text in **What you saw** on a `Pass` or `N/A` row is a comment, and `scripts/run-plan.sh qa` hands it to the planner, who acts on it (fix task, question, or QA file change; `.harness/core/docs/AUTOMATION.md`, *QA failures*). Leave the cell empty when there is nothing to act on.
  - `Fail`: breaks the spec or looks wrong; write what you saw (and `See image Test-<N>` if applicable).
  - `Accepted`: fails the expected result, and the developer intentionally ships it as it is (explain why in **What you saw**; note if the spec should follow — no fix task is created).
  - `N/A`: cannot be run in this build or environment (explain why in **What you saw**).
  - Empty cell: not run yet.
- **Superseded QA files.** When an entire QA file stops applying (for example a spike QA file whose debug code was removed by a later task), add `Status: superseded by <path> (<reason>)` directly under the `# QA:` title instead of filling every row with `N/A`.
- **Fix rounds.** After a QA round with `Fail`s, the planner adds `## Results, round N` below the previous Results table with only the failed use cases and any use case whose rule IDs the fix tasks touch. Earlier Results tables stay intact. When a spec change alters a use case's steps or expected results, edit that use case section in place and add `Updated for round N (<spec>/<ID>, ...).` under its **Goal:** — do not duplicate use case bodies under `## Results, round N`.
- **The reviewer** adds new use cases in a `## Added by review <tag>` section at the end (using the review tag, e.g. `1` or `qa1-1`) and appends their rows to the last `## Results` table — never create a separate Results table under `## Added by review`, and never edit the planner's use cases.

## Template

```md
# QA: <topic>
<!-- Optional, only when obsolete: Status: superseded by planning/qa/<file>.md (<reason>) -->

## About this build
- What is new, in one line per item, in the user's words.
- Target QA environment and language (from `harness.json` / project rules).
- **Known limit:** behavior accepted by the spec (`<spec>/<ID>`) or confirmed platform constraint that might look like a bug.
- **Not tested here:** what this file does not cover.

## Before you start
- Settings, permissions, fixtures, and state needed.
- Take a screenshot when something looks wrong (reference as `See image Test-<N>` in What you saw; attach in chat, never commit).

## Results

| # | Use case | Pass / Fail | What you saw |
|---|---|---|---|
| 1 | Create the test data | | |
| 2 | <title> (<spec>/<ID>, ...) | | |

---

## 1. Create the test data
**Goal:** build the test data the other use cases need.

| Step | Action | Expected result |
|---|---|---|
| 1 | ... | ... |

## 2. <title> (<spec>/<ID>, ...)
**Goal:** one sentence.

| Step | Action | Expected result |
|---|---|---|
| 1 | Click / Tap **Start** | The flow starts |
```
