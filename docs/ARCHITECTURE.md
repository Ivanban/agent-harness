# Agent Harness — Architecture & Process Diagrams

> **Interactive version:** Open the [interactive visual guide](https://ivanban.github.io/agent-harness/) (or run `open docs/index.html` locally — zero dependencies, works offline) for clickable node inspection, scenario spotlights, and filterable role guardrails.

This page mirrors all four views in GitHub-native Mermaid diagrams and tables so you can inspect the full harness workflow directly inside GitHub.

---

## 1. End-to-End Lifecycle

`scripts/run-plan.sh` (`harness run-plan`) owns Git branches, parallel worktree slots (`--run <slug>`), dependency scheduling, retries, checks, spec sync, commits, and pre-merge planning cleanup. Every role's CLI runner (`claude`, `opencode`, `agy`, `gemini`, `codex`, or `custom`) and model are configured independently in `scripts/automation.env`. Agents never commit and never edit `docs/spec/` without explicit human approval; the harness never auto-commits on `main`.

```mermaid
flowchart LR
    subgraph MainStart ["Branch: main (Designer stays here)"]
        Setup["0. Setup & Sync<br/>harness init + harness sync"]
        Design["1. Design (Human + Designer chat)<br/>docs/spec/ + briefs/&lt;slug&gt;.md<br/>harness mcp + harness-designer skill"]
    end

    subgraph AutoBranch ["Worktree slot: auto/&lt;slug&gt; (or auto/YYYYMMDD-HHMM)"]
        Plan["2. Plan (Planner)<br/>run-plan.sh --run &lt;slug&gt; plan"]
        PlanGate{"Human Plan Approval<br/>(audited on main via<br/>MCP or active/&lt;slug&gt;/)"}
        Exec["3. Execute (Coding / Test)<br/>Executor / Tester"]
        Check["Scripted Gates<br/>check.sh + ui-test.sh + commit"]
        Spike["Spike Gate<br/>(Human validates)"]
        Review["4. Review (Reviewer)<br/>diff, UI tests, previews"]
        Signoff["5. Human Sign-off<br/>run-plan.sh signoff"]
        Feedback["5b. Feedback Planner<br/>fix + regression test tasks"]
    end

    subgraph Triage ["Question Triage & Spec Sync"]
        Arbiter["Spec Arbiter (Read-only)<br/>resolved vs needs-human"]
        Applier["Human + Spec Applier<br/>[1..N] / [c] on main / [d] / [s]"]
        Answer["Batch Sweep & Sync<br/>run-plan.sh answer / sync-specs"]
    end

    subgraph MainEnd ["Back on main"]
        Merge["6. Merge & Clean<br/>run-plan.sh merge &lt;slug&gt;<br/>(auto-cleans planning/ + keeps last 10 archives)"]
    end

    Design -->|committed spec + brief| Plan
    Plan --> PlanGate
    PlanGate -.->|read-only mirror + MCP| Design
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

    AutoBranch -.->|blocking questions| Arbiter
    Arbiter -.->|resolved: silent retry| Exec
    Arbiter -.->|needs-human| Applier
    Applier -.->|parked + wording + sync-specs| Answer
```

### The 6 Human Checkpoints

| # | Checkpoint | When it triggers | What you do |
|---|---|---|---|
| 1 | **Plan approval** *(mandatory)* | After `run-plan.sh plan` / `harness_plan` (and after feedback fix planning) | Review the plan & tasks (in worktree, via `harness_read_run`, or in `planning/run/active/<slug>/` on `main`), then approve `execute` |
| 2 | **Unresolved blocking question** | Spec Arbiter returns `VERDICT: needs-human` | Pick `[1..N]` (Spec Applier), `[c]` (Design Chat on `main` + auto-sync into `auto/<slug>`), `harness_resolve_question` via MCP, `[d]` (inline session), `[s]` (park), or `[q]` (stop) |
| 3 | **Exhausted task retries** | Fails after `MAX_ATTEMPTS` + `ESCALATION_MODEL` (or runner crash) | Fix cause and press `Enter` (retry), `s` (park & skip), or `q` (stop) |
| 4 | **Spike gate** | A `Verification: spike` task commits | Validate the spike verification file in the real environment before dependent tasks run |
| 5 | **Human sign-off & feedback** | Reviewer outputs `VERDICT: pass` + `## Sign-off Brief` | Smoke-test build, then run `scripts/run-plan.sh [--run <slug>] signoff`: `[a]` approve or `[f]` submit feedback |
| 6 | **Merge & clean** | Sign-off is approved (or final review escalation) | Sweep wording notes (offered in `signoff`), then run `scripts/run-plan.sh merge <slug>` (auto-cleans `<slug>`'s planning artifacts before merging into `main`, archives `run.log` keeping last 10, releases slot) or `git merge` + `scripts/clean-run.sh` + `scripts/run-plan.sh prune` for single-run mode |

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
    Prompt -->|"[c]"| Chat["Design Chat on main + Sync<br/>Updates & commits docs/spec/ on main,<br/>syncs into auto/&lt;slug&gt; & clears question<br/>(via Enter or harness_resolve_question MCP)"]
    Prompt -->|"[d]"| Inline["Inline interactive session<br/>(ARBITER_RUNNER, commits diff)"]
    Prompt -->|"[s] / [q]"| Park["Commits QUESTIONS.md, stashes WIP,<br/>continues independent tasks (or stops)"]
```

---

## 4. Roles, Guardrails & `Verification:` Modes

Every automated role is constrained twice: **at runtime** (runner permissions/modes where supported) and **post-execution** (`harness config verify-paths` / `harness arbiter verify-tree`, which enforce boundaries identically across every CLI runner).

| Role | Config (`automation.env`) | Recommended Tier | Allowed Tools / Writes | Hard-Denied / Never Does | Enforcement Layer |
|---|---|---|---|---|---|
| **Designer** | Human + chat model (`harness-designer` skill + `harness mcp`) | Strong reasoning | Works on `main` only: `docs/spec/`, `docs/design/`, `planning/run/briefs/<slug>.md`, plus Designer MCP tools (`harness_status`, `harness_read_run`, `harness_write_brief`, `harness_plan`, `harness_execute`, `harness_resolve_question`, `harness_sync_specs`) | Never writes production code, never opens worktrees, never auto-commits on `main`, never executes without human confirmation | Human workflow + `HARNESS_HEADLESS=1` guard (MCP disabled for automated agents) |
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
        AgentOut["Agent Rules, Skills & Tool Configs<br/>AGENTS.md, CLAUDE.md, .mcp.json (incl. harness mcp)<br/>.claude/*.json, opencode.json, .opencode/agents/*<br/>.agents/skills/harness-designer/SKILL.md"]
        Wrappers["Script Wrappers<br/>scripts/{run-plan,check,follow-log,clean-run,update}.sh"]
        Planning["Planning Workspace<br/>On auto/&lt;slug&gt; (auto-cleaned on merge): plans/, tasks/, questions/, feedback/, reviews/, qa/<br/>Gitignored on main (planning/run/): briefs/, active/&lt;slug&gt;/ mirror, archive/ (last 10), logs/, arbiter/"]
    end

    Upstream -.-> Vendored
    Vendored --> Sync
    Project --> Sync
    Sync --> AgentOut
    Sync --> Wrappers
    Sync --> Planning
```
