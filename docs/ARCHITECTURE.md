# Agent Harness — Architecture & Process Diagrams

> **Interactive version:** Open the [interactive visual guide](https://ivanban.github.io/agent-harness/) (or run `open docs/index.html` locally — zero dependencies, works offline) for clickable node inspection, scenario spotlights, and filterable role guardrails.

This page mirrors all four views in GitHub-native Mermaid diagrams and tables so you can inspect the full harness workflow directly inside GitHub.

---

## 1. End-to-End Lifecycle

`scripts/run-plan.sh` owns Git branches, dependency scheduling, retries, checks, and commits. Every role's CLI runner (`claude`, `opencode`, `agy`, `gemini`, `codex`, or `custom`) and model are configured independently in `scripts/automation.env`. Agents never commit and never edit `docs/spec/` without explicit human approval.

```mermaid
flowchart LR
    subgraph MainStart ["Branch: main"]
        Setup["0. Setup & Sync<br/>harness init + harness sync"]
        Design["1. Design (Human)<br/>docs/spec/ + design-brief.md"]
    end

    subgraph AutoBranch ["Branch: auto/YYYYMMDD-HHMM"]
        Plan["2. Plan (Planner)<br/>run-plan.sh plan"]
        PlanGate{"Human Plan Approval<br/>(mandatory)"}
        Exec["3. Execute (Coding / Test)<br/>Executor / Tester"]
        Check["Scripted Gates<br/>check.sh + ui-test.sh + commit"]
        Spike["Spike Gate<br/>(Human validates)"]
        Review["4. Review (Reviewer)<br/>diff, UI tests, previews"]
        Signoff["5. Human Sign-off<br/>run-plan.sh signoff"]
        Feedback["5b. Feedback Planner<br/>fix + regression test tasks"]
    end

    subgraph Triage ["Question Triage Subsystem"]
        Arbiter["Spec Arbiter (Read-only)<br/>resolved vs needs-human"]
        Applier["Human + Spec Applier<br/>[1..N] / [c] / [d] / [s]"]
        Answer["Batch Sweep<br/>run-plan.sh answer"]
    end

    subgraph MainEnd ["Back on main"]
        Merge["6. Merge & Clean<br/>git merge + clean-run.sh"]
    end

    Design -->|spec on main| Plan
    Plan --> PlanGate
    PlanGate -->|approved| Exec
    Exec --> Check
    Check -->|next ready task| Exec
    Check -->|spike task| Spike
    Spike -->|resume| Exec
    Check -->|0 pending| Review
    Review -->|VERDICT: fix| Exec
    Review -->|VERDICT: pass + Sign-off Brief| Signoff
    Signoff -->|"[f] feedback"| Feedback
    Feedback -->|human approves| PlanGate
    Signoff -->|"[a] approve"| Merge

    AutoBranch -.->|blocking QUESTIONS.md| Arbiter
    Arbiter -.->|resolved: silent retry| Exec
    Arbiter -.->|needs-human| Applier
    Applier -.->|parked + wording| Answer
```

### The 6 Human Checkpoints

| # | Checkpoint | When it triggers | What you do |
|---|---|---|---|
| 1 | **Plan approval** *(mandatory)* | After `run-plan.sh plan` (and after feedback fix planning) | Review `planning/PLAN.md` and `planning/tasks/pending/`, then run `execute` |
| 2 | **Unresolved blocking question** | Spec Arbiter returns `VERDICT: needs-human` | Pick `[1..N]` (Spec Applier), `[c]` (Design Chat), `[d]` (inline session), `[s]` (park), or `[q]` (stop) |
| 3 | **Exhausted task retries** | Fails after `MAX_ATTEMPTS` + `ESCALATION_MODEL` (or runner crash) | Fix cause and press `Enter` (retry), `s` (park & skip), or `q` (stop) |
| 4 | **Spike gate** | A `Verification: spike` task commits | Validate the spike verification file in the real environment before dependent tasks run |
| 5 | **Human sign-off & feedback** | Reviewer outputs `VERDICT: pass` + `## Sign-off Brief` | Smoke-test build, then run `scripts/run-plan.sh signoff`: `[a]` approve or `[f]` submit feedback |
| 6 | **Merge & clean** | Sign-off is approved (or final review escalation) | Sweep wording notes (offered in `signoff`), merge `auto/*` to `main`, run `scripts/clean-run.sh` |

---

## 2. Inside `run_task()` — Single-Task State Machine

Each pending task runs in a **fresh runner session** (`EXECUTOR_RUNNER` or `TESTER_RUNNER`, escalating to `ESCALATION_RUNNER` / `ESCALATION_MODEL`) with strict context hygiene (no git history, no `PLAN.md`, no `done/` tasks).

```mermaid
flowchart TD
    Pick["1. Scheduler: next_task()<br/>First pending task with all Depends on: in done/"] --> Session["2. Fresh Runner Session<br/>Role: Tester -> TESTER_RUNNER/MODEL<br/>Else -> EXECUTOR_RUNNER/MODEL<br/>(Attempt > MAX_ATTEMPTS -> ESCALATION_RUNNER/MODEL)"]
    Session --> QCheck{"3. New blocking entry<br/>in QUESTIONS.md?"}
    QCheck -->|Yes| Arb["Run Spec Arbiter"]
    Arb -->|resolved / answered| Session
    Arb -->|skip / quit| Park["park(): commit QUESTIONS.md,<br/>stash WIP, mark blocked"]
    QCheck -->|"No (wording logged only)"| Paths{"4. Path Boundary Guard<br/>harness config verify-paths"}
    Paths -->|Forbidden path| Retry["Feedback log -> retry"]
    Paths -->|OK| Handover{"5. '## Handover'<br/>present in task file?"}
    Handover -->|Missing| Retry
    Handover -->|OK| Checks{"6. check.sh (+ ui-test.sh)<br/>sync + 4k budget + build + tests"}
    Checks -->|Failed| Retry
    Retry -->|Attempts left| Session
    Retry -->|Exhausted| HumanFail["Notify Human:<br/>[Enter] retry | [s] park | [q] stop"]
    Checks -->|All pass| Commit["7. Auto-Commit & Advance<br/>git mv -> planning/tasks/done/ + git commit"]
    Commit -->|Verification: spike| SpikeStop["Stop execute for Spike validation"]
    Commit -->|Pending left| Pick
    Commit -->|0 pending| AutoReview["Auto-run review()"]
```

---

## 3. Spec Arbiter & Spec Applier — Question Triage

Whenever an agent logs an issue in `planning/QUESTIONS.md`, `harness arbiter` and `harness run-plan` separate wording notes from real blockers and filter false blockers silently before interrupting you.

```mermaid
flowchart TD
    Entry["New entry in planning/QUESTIONS.md<br/>(from Planner, Executor, Tester, or Reviewer)"] --> Sev{"Severity?"}
    Sev -->|wording| Wording["Does NOT interrupt run<br/>Sweep via run-plan.sh answer or signoff [a]"]
    Sev -->|"blocking (or unlabeled)"| Arbiter["Spec Arbiter (ARBITER_RUNNER, Read-only)<br/>Checks specs, boards, design-brief.md, DECISIONS.md<br/>Guarded by snapshot-tree / verify-tree"]
    Arbiter --> Verdict{"Arbiter Verdict?"}
    Verdict -->|VERDICT: resolved| Silent["False Blocker Resolved<br/>Quotes verbatim rule, removes question,<br/>retries agent with citation"]
    Verdict -->|VERDICT: needs-human| Prompt["Interactive Human Prompt<br/>Shows Context + Option 1..N + exact spec patches<br/>(No TTY: auto-parks for run-plan.sh answer)"]
    Prompt -->|"[1..N]"| Apply["Spec Applier (no shell)<br/>Applies exact patch, cleans QUESTIONS.md,<br/>commits snapshot diff, resumes keeping WIP"]
    Prompt -->|"[c]"| Chat["Copies synced Design Chat brief<br/>(includes spec commits since base)"]
    Prompt -->|"[d]"| Inline["Inline interactive session<br/>(ARBITER_RUNNER, commits diff)"]
    Prompt -->|"[s] / [q]"| Park["Commits QUESTIONS.md, stashes WIP,<br/>continues independent tasks (or stops)"]
```

---

## 4. Roles, Guardrails & `Verification:` Modes

Every automated role is constrained twice: **at runtime** (runner permissions/modes where supported) and **post-execution** (`harness config verify-paths` / `harness arbiter verify-tree`, which enforce boundaries identically across every CLI runner).

| Role | Config (`automation.env`) | Recommended Tier | Allowed Tools / Writes | Hard-Denied / Never Does | Enforcement Layer |
|---|---|---|---|---|---|
| **Designer** | Human + chat model | Strong reasoning | `docs/spec/`, `docs/design/`, optional `planning/run/design-brief.md` | Never writes production code | Human workflow |
| **Planner** | `PLANNER_RUNNER` / `PLANNER_MODEL` | Strong reasoning | Read, Grep, Glob, Write, Edit + stack docs MCP; writes `planning/**` only | No shell; never edits code, specs, or harness files | Runner settings/mode + `verify-paths planner_reviewer` |
| **Executor** | `EXECUTOR_RUNNER` / `EXECUTOR_MODEL` → `ESCALATION_*` | Fast or mid-tier coding | Listed source files, task `## Handover`, `QUESTIONS.md`, `scripts/build.sh` | No `git commit/push/reset/log/show`; denied `docs/spec/**`, `.harness/**`, `scripts/**`, `done/**`, `PLAN.md`, raw build tools | Runner config + `verify-paths executor` |
| **Tester** | `TESTER_RUNNER` / `TESTER_MODEL` → `ESCALATION_*` | Mid-tier / strong coding *(avoid flash/small, esp. for UI tests)* | ONLY `testPaths`, active task file, `QUESTIONS.md`, `scripts/test.sh --build-only` / `ui-test.sh --build-only` | Default-deny edit (`*`); never runs tests (the script does), never edits production code, never reads unit function bodies, never alters expected values for bugs | Runner config + `verify-paths tester` |
| **Reviewer** | `REVIEWER_RUNNER` / `REVIEWER_MODEL` | Strong reasoning / audit (`>=` Executor) | Read, Grep, Glob, Write, Edit, read-only `git diff/log/show` + stack preview/docs MCPs; writes review + `## Sign-off Brief` | Never edits code or specs; reads scripted check/UI-test logs rather than re-running them | Runner settings/mode + `verify-paths planner_reviewer` |
| **Spec Arbiter** | `ARBITER_RUNNER` / `ARBITER_MODEL` | Strong reasoning | Strictly read-only | No file writes or shell; never invents product decisions | Read-only mode + `harness arbiter verify-tree` |
| **Spec Applier** | `ARBITER_RUNNER` / `ARBITER_MODEL` | Strong reasoning | Runs ONLY after human approves `[1..N]`, `[a]`, or `[d]`; applies patch + cleans `QUESTIONS.md` | Shell denied; never edits code, tests, or unapproved files | Spec-editor settings + `commit_approved_changes` |
| **Verifier** | Human developer | — | Approves plans/options, smoke-tests build, signs off or submits feedback (`signoff`), merges to `main` | — | Final authority |

### Task `Verification:` Routing

| Value | How `scripts/run-plan.sh` handles it |
|---|---|
| `unit` | Pure logic paired with a separate `Role: Tester` task; runs full `scripts/check.sh`. |
| `unit (tests: <id>)` | Executor intentionally changes tested APIs; runs `scripts/check.sh --build-only` on the executor task and full tests on paired Tester `<id>`. |
| `ui-test` / `ui-test (<Suite>[, <SuiteB>])` | Runs `scripts/ui-test.sh --only <Suite[,SuiteB]>` (or full `ui-test.sh`) on the Tester task; normal review rounds run `--changed <base>` when supported, while `review --full` always runs the full suite as the regression gate. |
| `preview` | Visual output checked by the Reviewer using the stack's preview tool. |
| `build-only` | Pure glue/wiring verified by `scripts/build.sh` and linters. |
| `device` / `manual` | Real-environment behavior automation cannot cover; surfaced in the Reviewer's `## Sign-off Brief` under *Spot-check manually* for Step 5 (`signoff`). |
| `spike (<qa-file>)` | Commits the spike and immediately halts `execute` so the human validates using `<qa-file>` before dependent tasks run. |

---

## 5. Vendoring, Config Sync & State Map

Consuming projects vendor only the active subset of `agent-harness` into `.harness/` (zero Git submodules). One manifest (`harness.json`) merged with active stack manifests (`stack.json`) generates all tool-specific configs, while `scripts/automation.env` selects each role's CLI runner and model.

```mermaid
flowchart LR
    subgraph Sources ["1. Versioned Sources"]
        Vendored[".harness/<br/>bin/, core/, active stacks/<br/>.vendored.json (SHA-256 lock)"]
        Project["Project-Owned<br/>harness.json, scripts/build.sh & test.sh<br/>scripts/automation.env (runners + models)<br/>docs/spec/ & docs/*-rules.md"]
        Upstream["Upstream agent-harness Repo<br/>scripts/update-harness.sh (--ref, --local, --export)"]
    end

    subgraph Compiler ["2. Merge & Guard"]
        Sync["harness config + harness sync<br/>Merges stack.json + harness.json<br/>Verified every check (0 drift)"]
        Doctor["harness doctor & harness check<br/>Configured CLI runners, MCPs, skills<br/>+ 4k token budget"]
    end

    subgraph Outputs ["3. Generated Configs & Runtime State"]
        AgentOut["Agent Rules & Tool Configs<br/>AGENTS.md, CLAUDE.md, .mcp.json<br/>.claude/*.json, opencode.json, .opencode/agents/*"]
        Wrappers["Script Wrappers<br/>scripts/{run-plan,check,follow-log,clean-run,update}.sh"]
        Planning["Planning Workspace<br/>Committed: PLAN.md, QUESTIONS.md, FEEDBACK.md, tasks/, reviews/<br/>Gitignored (planning/run/): logs/, arbiter/, status.tsv, run.log"]
    end

    Upstream -.-> Vendored
    Vendored --> Sync
    Project --> Sync
    Sync --> AgentOut
    Sync --> Wrappers
    Sync --> Planning
```
