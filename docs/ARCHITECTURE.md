# Agent Harness — Architecture & Process Diagrams

> **Interactive version:** Open the [interactive visual guide](https://ivanban.github.io/agent-harness/) (or run `open docs/index.html` locally — zero dependencies, works offline) for clickable node inspection, scenario spotlights, and filterable role guardrails.

This page mirrors all four views in GitHub-native Mermaid diagrams and tables so you can inspect the full harness workflow directly inside GitHub.

---

## 1. End-to-End Lifecycle

`scripts/run-plan.sh` owns Git branches, dependency scheduling, retries, checks, and commits. Agents never commit and never edit `docs/spec/` without explicit human approval.

```mermaid
flowchart LR
    subgraph MainStart ["Branch: main"]
        Setup["0. Setup & Sync<br/>init.sh + sync.py"]
        Design["1. Design (Human)<br/>docs/spec/ + design-brief.md"]
    end

    subgraph AutoBranch ["Branch: auto/YYYYMMDD-HHMM"]
        Plan["2. Plan (Claude)<br/>run-plan.sh plan"]
        PlanGate{"Plan Approval<br/>(or AUTO_APPROVE=1)"}
        Exec["3. Execute (OpenCode)<br/>Executor / Tester"]
        Check["Scripted Gates<br/>check.sh + ui-test.sh + commit"]
        Spike["Spike Gate<br/>(Human validates QA)"]
        Review["4. Review (Claude)<br/>diff, previews, risks"]
        QA["5. Manual QA (Human)<br/>run-plan.sh qa"]
        QAFix["5b. QA Fix Planner<br/>round N+1 / qa --resume"]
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
    PlanGate -->|OK| Exec
    Exec --> Check
    Check -->|next ready task| Exec
    Check -->|spike task| Spike
    Spike -->|resume| Exec
    Check -->|0 pending| Review
    Review -->|VERDICT: fix| Exec
    Review -->|VERDICT: pass| QA
    QA -->|Fail or comment| QAFix
    QAFix -->|fix tasks| Exec
    QA -->|All Pass / Accepted / N/A| Merge

    AutoBranch -.->|blocking QUESTIONS.md| Arbiter
    Arbiter -.->|resolved: silent retry| Exec
    Arbiter -.->|needs-human| Applier
    Applier -.->|parked + wording| Answer
```

### The 6 Human Checkpoints

| # | Checkpoint | When it triggers | What you do |
|---|---|---|---|
| 1 | **Plan approval** | After `run-plan.sh plan` (unless `AUTO_APPROVE_PLAN=1`) | Review `planning/PLAN.md`, pending tasks, and QA file, then run `execute` |
| 2 | **Unresolved blocking question** | Spec Arbiter returns `VERDICT: needs-human` | Pick `[1..N]` (Spec Applier), `[c]` (Design Chat), `[d]` (inline Claude), `[s]` (park), or `[q]` (stop) |
| 3 | **Exhausted task retries** | Fails after `MAX_ATTEMPTS` + `ESCALATION_MODEL` (or runner crash) | Fix cause and press `Enter` (retry), `s` (park & skip), or `q` (stop) |
| 4 | **Spike gate** | A `Verification: spike` task commits | Validate the spike QA file in the real environment before dependent tasks run |
| 5 | **Manual QA** | Reviewer outputs `VERDICT: pass` | Run the plan's QA file, record results, run `scripts/run-plan.sh qa` |
| 6 | **Merge & clean** | All QA rows pass with no comments (or final review escalation) | Sweep wording notes (`answer`), merge `auto/*` to `main`, run `scripts/clean-run.sh` |

---

## 2. Inside `run_task()` — Single-Task State Machine

Each pending task runs in a **fresh OpenCode session** with strict context hygiene (no git history, no `PLAN.md`, no `done/` tasks).

```mermaid
flowchart TD
    Pick["1. Scheduler: next_task()<br/>First pending task with all Depends on: in done/"] --> Session["2. Fresh OpenCode Session<br/>Role: Tester -> TESTER_MODEL, else EXECUTOR_MODEL<br/>(Attempt > MAX_ATTEMPTS -> ESCALATION_MODEL)"]
    Session --> QCheck{"3. New blocking entry<br/>in QUESTIONS.md?"}
    QCheck -->|Yes| Arb["Run Spec Arbiter"]
    Arb -->|resolved / answered| Session
    Arb -->|skip / quit| Park["park(): commit QUESTIONS.md,<br/>stash WIP, mark blocked"]
    QCheck -->|"No (wording logged only)"| Paths{"4. Path Boundary Guard<br/>harness-config.py verify-paths"}
    Paths -->|Forbidden path| Retry["Feedback log -> retry"]
    Paths -->|OK| Handover{"5. '## Handover'<br/>present in task file?"}
    Handover -->|Missing| Retry
    Handover -->|OK| Checks{"6. check.sh (+ ui-test.sh)<br/>sync + 4k budget + build + tests"}
    Checks -->|Failed| Retry
    Retry -->|Attempts left| Session
    Retry -->|Exhausted| HumanFail["Notify Human:<br/>[Enter] retry | [s] park | [q] stop"]
    Checks -->|All pass| Commit["7. Auto-Commit & Advance<br/>git mv -> planning/tasks/done/ + git commit"]
    Commit -->|Verification: spike| SpikeStop["Stop execute for Spike QA"]
    Commit -->|Pending left| Pick
    Commit -->|0 pending| AutoReview["Auto-run review()"]
```

---

## 3. Spec Arbiter & Spec Applier — Question Triage

Whenever an agent logs an issue in `planning/QUESTIONS.md`, `bin/arbiter.py` and `run-plan.sh` separate wording notes from real blockers and filter false blockers silently before interrupting you.

```mermaid
flowchart TD
    Entry["New entry in planning/QUESTIONS.md<br/>(from Planner, Executor, Tester, or Reviewer)"] --> Sev{"Severity?"}
    Sev -->|wording| Wording["Does NOT interrupt run<br/>Sweep later via: run-plan.sh answer"]
    Sev -->|"blocking (or unlabeled)"| Arbiter["Spec Arbiter (Claude Code, Read/Grep/Glob only)<br/>Checks specs, boards, design-brief.md, DECISIONS.md<br/>Guarded by snapshot-tree / verify-tree"]
    Arbiter --> Verdict{"Arbiter Verdict?"}
    Verdict -->|VERDICT: resolved| Silent["False Blocker Resolved<br/>Quotes verbatim rule, removes question,<br/>retries agent with citation"]
    Verdict -->|VERDICT: needs-human| Prompt["Interactive Human Prompt<br/>Shows Context + Option 1..N + exact spec patches<br/>(No TTY: auto-parks for run-plan.sh answer)"]
    Prompt -->|"[1..N]"| Apply["Spec Applier (Claude, Bash denied)<br/>Applies exact patch, cleans QUESTIONS.md,<br/>commits snapshot diff, resumes keeping WIP"]
    Prompt -->|"[c]"| Chat["Copies synced Design Chat brief<br/>(includes spec commits since base)"]
    Prompt -->|"[d]"| Inline["Inline Claude session<br/>(spec-editor-settings, commits diff)"]
    Prompt -->|"[s] / [q]"| Park["Commits QUESTIONS.md, stashes WIP,<br/>continues independent tasks (or stops)"]
```

---

## 4. Roles, Guardrails & `Verification:` Modes

Every automated role is constrained twice: **at runtime** (generated tool settings) and **post-execution** (`harness-config.py verify-paths` / `arbiter.py verify-tree`).

| Role | Runner & Model | Allowed Tools / Writes | Hard-Denied / Never Does | Enforcement Layer |
|---|---|---|---|---|
| **Designer** | Human + strong chat model | `docs/spec/`, `docs/design/`, optional `planning/run/design-brief.md` | Never writes production code | Human workflow |
| **Planner** | Claude Code (`PLANNER_MODEL`) | Read, Grep, Glob, Write, Edit + stack docs MCP; writes `planning/**` only | No Bash/shell; never edits code, specs, or harness files | `.claude/automation-settings.json`, `verify-paths planner_reviewer` |
| **Executor** | OpenCode (`EXECUTOR_MODEL` → `ESCALATION_MODEL`, 80 steps) | Listed source files, task `## Handover`, `QUESTIONS.md`, `scripts/build.sh` | No `git commit/push/reset/log/show`; denied `docs/spec/**`, `.harness/**`, `scripts/**`, `done/**`, `PLAN.md`, raw build tools | `opencode.json`, `.opencode/agents/executor.md`, `verify-paths executor` |
| **Tester** | OpenCode (`TESTER_MODEL` → `ESCALATION_MODEL`, 60 steps) | ONLY `testPaths`, active task file, `QUESTIONS.md`, `scripts/test.sh` / `ui-test.sh` | Default-deny edit (`*`); never edits production code, never reads unit function bodies, never alters expected values for bugs | `opencode.json`, `.opencode/agents/tester.md`, `verify-paths tester` |
| **Reviewer** | Claude Code (`REVIEWER_MODEL`) | Read, Grep, Glob, Write, Edit, read-only `git diff/log/show` + stack preview/docs MCPs | Never edits code or specs; reads scripted check/UI-test logs rather than re-running them | `.claude/automation-settings.json`, `verify-paths planner_reviewer` |
| **Spec Arbiter** | Claude Code (`ARBITER_MODEL`) | Strictly read-only (`Read,Grep,Glob`) | No Write, Edit, or Bash; never invents product decisions | `--allowedTools Read,Grep,Glob`, `arbiter.py verify-tree` |
| **Spec Applier** | Claude Code (`ARBITER_MODEL`) | Runs ONLY after human approves `[1..N]`, `[a]`, or `[d]`; applies patch + cleans `QUESTIONS.md` | Shell denied (`Bash(*)`); never edits code, tests, or unapproved files | `.claude/spec-editor-settings.json`, `commit_approved_changes` |
| **Verifier** | Human developer | Approves plans/options, runs spike & manual QA in target environment, merges to `main` | — | Final authority |

### Task `Verification:` Routing

| Value | How `scripts/run-plan.sh` handles it |
|---|---|
| `unit` | Pure logic paired with a separate `Role: Tester` task; runs full `scripts/check.sh`. |
| `unit (tests: <id>)` | Executor intentionally changes tested APIs; runs `scripts/check.sh --build-only` on the executor task and full tests on paired Tester `<id>`. |
| `ui-test` / `ui-test (<Suite>)` | Runs `scripts/ui-test.sh --only <Suite>` (or full `ui-test.sh`) on the Tester task; Review always runs the full suite as a regression gate. |
| `preview` | Visual output checked by the Reviewer using the stack's preview tool. |
| `build-only` | Pure glue/wiring verified by `scripts/build.sh` and linters. |
| `device` / `manual` | Verified by the human in the plan's QA file after Review passes. |
| `spike (<qa-file>)` | Commits the spike and immediately halts `execute` so the human validates before dependent tasks run. |

---

## 5. Vendoring, Config Sync & State Map

Consuming projects vendor only the active subset of `agent-harness` into `.harness/` (zero Git submodules). One manifest (`harness.json`) merged with active stack manifests (`stack.json`) generates all tool-specific configs.

```mermaid
flowchart LR
    subgraph Sources ["1. Versioned Sources"]
        Vendored[".harness/<br/>bin/, core/, active stacks/<br/>.vendored.json (SHA-256 lock)"]
        Project["Project-Owned<br/>harness.json, scripts/build.sh & test.sh<br/>scripts/automation.env, docs/spec/, docs/*-rules.md"]
        Upstream["Upstream agent-harness Repo<br/>scripts/update-harness.sh (--ref, --local, --export)"]
    end

    subgraph Compiler ["2. Merge & Guard"]
        Sync["harness-config.py + sync.py<br/>Merges stack.json + harness.json<br/>Verified every check.sh (0 drift)"]
        Doctor["doctor.py & check.sh<br/>CLI/MCP/skills check + 4k token budget"]
    end

    subgraph Outputs ["3. Generated Configs & Runtime State"]
        ClaudeOut["Claude Code & Root Rules<br/>AGENTS.md, CLAUDE.md, .mcp.json<br/>.claude/{settings,automation,spec-editor}.json"]
        OpenCodeOut["OpenCode & Script Wrappers<br/>opencode.json, .opencode/agents/{executor,tester}.md<br/>scripts/{run-plan,check,follow-log,clean-run,update}.sh"]
        Planning["Planning Workspace<br/>Committed: PLAN.md, QUESTIONS.md, tasks/, qa/, reviews/<br/>Gitignored (planning/run/): logs/, arbiter/, status.tsv, run.log"]
    end

    Upstream -.-> Vendored
    Vendored --> Sync
    Project --> Sync
    Sync --> ClaudeOut
    Sync --> OpenCodeOut
    Sync --> Planning
```
