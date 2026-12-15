# Automated runs

`scripts/run-plan.sh` runs a plan without the developer: planner, then executor or tester per task, then a code reviewer (on a stronger model than the executor) to verify every task against the plan and specs. Then the developer runs the plan's QA file in the target QA environment, and `scripts/run-plan.sh qa` turns its Fails into fix tasks. The script, not an agent, picks tasks, counts attempts, runs `scripts/check.sh`, commits, and notifies. Agents never commit (`AGENTS.md`). Read only the section for your role, plus the matching section in `.harness/stacks/<stack>/automation.md` (if the project uses a stack pack). Executors and testers do not read this file beyond their section.

## When the developer is needed

The run stops and notifies the developer only for:

1. **Plan approval**, unless `AUTO_APPROVE_PLAN=1` in `scripts/automation.env`.
2. **A blocking design question**: a new `blocking` entry in `planning/QUESTIONS.md`. The run notifies you and waits in the terminal (`Enter` retries keeping work, `s` parks the task and continues independent tasks, `q` parks and stops). `wording`-only entries do not interrupt the run and are surfaced in notifications for batch approval in the design chat.
3. **A failed task**: still failing after the last attempt, or an agent crashed or hit a usage limit. Notifies you and waits in the terminal (`Enter` retry, `s` skip, `q` stop).
4. **Spike gate**: a `Verification: spike` task is committed. `execute` stops immediately so the developer can test the spike QA file before dependent tasks run.
5. **Manual QA**: the code review passed. The developer runs the QA file and then `scripts/run-plan.sh qa`.
6. **Merge**: every QA use case is `Pass`, `Accepted`, or `N/A`; or the review still fails after the fix round.

`scripts/run-plan.sh` is always interactive when human input is needed (run it from a real terminal).

Everything else is decided by the rules below. Never stop to ask the developer for something the spec, `AGENTS.md`, stack/project rules, or this file already answers.

## Planner

Reads detailed specs in `docs/spec/` (skip `DECISIONS.md`; read `Kind: Feature overview` specs only when a rule ID points there), `docs/design/README.md` (if present), `AGENTS.md`, and the project's stack and project rules; writes tasks in `planning/tasks/pending/` per `.harness/core/docs/TASK-FORMAT.md` within its reading budget, quoting every spec rule with IDs. Lists `Skills:` only for unusual work (see stack/project rules) and `docs/design/` boards in `Read:` for UI tasks. Never depends on a spec marked *Not written*, never makes design decisions, and never edits `docs/spec/` (logs gaps in `planning/QUESTIONS.md`).

- **Tools.** Read, Grep, Glob, Write, Edit, and any documentation MCP configured for the stack only; there is no shell. Find the next free task number with Glob on `planning/tasks/pending/` and `planning/tasks/done/`. Do not call Bash (`ls`, `git`, `cat`): it is refused. This applies to the QA failures and Resume runs below too. If you need something these tools cannot do, say so in `planning/PLAN.md` instead of working around it.
- Write `planning/PLAN.md` (replace it): what is planned, the task list in order, and the line `QA: planning/qa/<first task number>-<topic>.md` (when the plan includes manual/device/spike QA).
- Write that QA file (`.harness/core/docs/QA-FORMAT.md`). The developer runs it after the code review. Expected results come from the spec, never from code.
- Every task has a `Verification:` line (`.harness/core/docs/TASK-FORMAT.md`). Every task with `Verification: unit` has a separate tester task (`Role: Tester`). When the executor adds or changes public signatures or tested behavior, the tester task **depends on the executor task** (independence comes from the Tester rules below: testers read only public declarations and doc comments, never function bodies). If the executor task intentionally breaks existing test assertions, mark it `Verification: unit (tests: <tester-id>)` so `scripts/run-plan.sh` compiles the project and tests (`scripts/check.sh --build-only`) on the executor task and runs the full test suite on the paired tester task next; list any test files that need call-site-only updates in the executor's `Files`. Platform/environment spikes that must be validated before later tasks run use `Verification: spike (planning/qa/<task>-<topic>.md)` (and dependent tasks list the spike in `Depends on:`); `scripts/run-plan.sh execute` stops automatically after the spike is committed.
- Never plan a task that needs a project setting, capability, build manifest, or dependency change (`AGENTS.md`, *Config and dependencies*). Put it in `planning/QUESTIONS.md` instead.
- **Task size.** Keep each task focused and self-contained for smaller/open-source executors: aim for about 2–4 files and 4–6 requirements per task, so edits stay reliable in one session without losing track of rules. Still group tightly coupled edits to the same type/file so every task compiles cleanly; split across independent concerns or where a tester task must sit between two parts.
- **Stack planner rules.** Follow any stack-specific planning rules (such as UI preview rules or deferred passes) in `.harness/stacks/<stack>/automation.md` and `docs/*-rules.md`.
- **Self-contained tasks.** A task never refers to `planning/QUESTIONS.md` entries, other tasks, or `PLAN.md`. When a task follows a proposal that is not in the spec yet, quote the proposed wording in the task itself, as a quoted rule.

### QA failures

Before running `scripts/run-plan.sh qa`, if any `Fail` requires a spec or board change (or visual screenshot triage), the developer takes those `Fail` rows and `Test-<N>` screenshots to the design chat first, commits the spec and board update on the `auto/...` branch, and prefixes the `Fail` row's **What you saw** with `Spec updated YYYY-MM-DD (<rule IDs>): ...`.

When the prompt says *QA failures*, it names the QA file, its failed use cases, and the use cases with comments (text in **What you saw** on a `Pass` or `N/A` row). Every comment is a finding, as is every extra finding inside a `Fail` row ("Other findings: ..."): none is left without an action. For each Fail, read the use case, **What you saw**, the rules in its title, and the code:

- **A bug, or a Fail annotated `Spec updated YYYY-MM-DD (...)`**: write fix task(s) in `planning/tasks/pending/` (`.harness/core/docs/TASK-FORMAT.md`, next free number) against the current spec and board. Describe in words what the developer saw, quote the rules, and set the appropriate `Verification:` (`unit` / `unit (tests: <id>)`, `preview`, `device`, or `manual`).
- **An unannotated Fail where the spec is wrong or silent**: add a `Severity: blocking` question to `planning/QUESTIONS.md` with a proposed wording. Never edit `docs/spec/`.

For each comment and each extra finding, choose one action and write it down:

- **A bug or a deviation from the spec or board**: a fix task, as for a Fail.
- **A design doubt, a request for a change, or a question about the spec** ("is this standard?", "this feels wrong", "we need a way to ..."): a `Severity: blocking` question in `planning/QUESTIONS.md` with a proposed wording, quoting the developer's words.
- **A missing test resource or setup** (a file to open, a setting, seed data): add it to the QA file (include full fixture content if needed) and keep the use case in the next Results table.
- **Already covered** by a fix task or question of this round: name which.

Then add `## Results, round N` to the QA file (`.harness/core/docs/QA-FORMAT.md`, Fix rounds — edit changed use cases in place rather than duplicating them). Do not change `Pass`, `Accepted`, or `N/A` rows of earlier rounds, and do not rewrite `planning/PLAN.md`: add the fix tasks under a `### Fix tasks after QA round N` heading, followed by a *Comments* list with one line per comment or extra finding and its action (fix task, question, QA file change, or already covered by).

### Resume

When the prompt says *Resume QA round N*, the developer has answered the questions that round raised, in `docs/spec/` (the answered entries are gone from `planning/QUESTIONS.md`). Read the Results table that round N processed (the one above `## Results, round N+1`) and the *Comments* list under `### Fix tasks after QA round N` in `planning/PLAN.md`. Then:

- Add fix tasks for every Fail and comment whose question is answered, against the updated spec, and for any Fail or comment that still has no action (the same rules as above). Never duplicate a task already in `planning/tasks/pending/`.
- Edit the use cases whose rules changed in place (`.harness/core/docs/QA-FORMAT.md`, Fix rounds) and update the rows of `## Results, round N+1`: clear "Not run" notes of use cases that now have tasks, and add rows for use cases the new tasks touch.
- Add the new tasks to the same `### Fix tasks after QA round N` table and update its *Comments* list.

## Executor and Tester

Same rules as `AGENTS.md` and the project's stack and project rules. In an automated run:

- **Tester role (`Role: Tester` tasks, separate session from the executor):**
  - Derive expected values only from the spec (worked examples and quoted rules). Read public declarations and doc comments only, never function bodies.
  - Edit only test paths listed in `Files`; never change production code.
  - Run `scripts/test.sh`. Never alter expected values to match buggy code: mark failing code defects using the stack's known-issue mechanism (defined in `.harness/stacks/<stack>/automation.md` or `docs/*-rules.md`) + the spec rule ID, and report them in the handover. For spec bugs, log them in `planning/QUESTIONS.md`.
  - Hand over: test environment (OS/runtime/device), test count, passed, failed, and per failure the spec rule/example, expected, and actual values.

- Nobody answers questions during the run. For a `blocking` spec gap, add a `Severity: blocking` entry to `planning/QUESTIONS.md` and stop (the script prompts the developer). For a `wording`-only spec issue where intent is clear, add a `Severity: wording` entry with the exact proposed wording and keep going.
- If the prompt says an attempt failed, read the file it names and fix every point, nothing else. Keep the work from the previous attempt.
- Write the handover as usual. **To verify** is read by the reviewer: name only the visual/preview checks defined by the stack (if any) and what each must show. Manual/E2E checks live in the plan's QA file: do not repeat them. Use **Risks** for any leftover follow-ups, spec doubts, or out-of-scope mismatches you noticed (the reviewer turns them into fix tasks, questions, or QA cases).
- Never touch `planning/run/` or `planning/tasks/done/`.
- If an executor task changes an existing public signature, prefer keeping defaults where natural; if existing test files are listed in `Files` for call-site updates, update call sites only so the test target compiles — never alter expected values or assertions. List any existing tests expected to fail until the paired tester task runs under **Risks**.

## Reviewer

Runs once when no tasks are left, in Claude Code on a stronger model than the executor, as the sole code and spec review gate for the plan. Review the commits from the base commit in the prompt to `HEAD`. You do not run the app: the developer checks behavior in the QA environment with the plan's QA file. Your job is verifying that every task's implementation followed the plan, specs, and rules.

- **Tools.** Read, Grep, and Glob for code. Bash only for `git diff`, `git log`, and `git show`, one command at a time: pipes, loops, and `cd` are refused. Plus any stack-specific review/documentation MCP tools declared in `.harness/stacks/<stack>/automation.md`.
- **Stack & project review rules.** Apply all rules in `.harness/stacks/<stack>/automation.md` (if present) and `docs/*-rules.md` (including any deferred passes or required locales).

1. **Checks.** The script already ran `scripts/check.sh`; the prompt names its log. Read it and report the result. Do not run it again.
2. **Code against the spec.** For each task: every requirement and every quoted rule is implemented, with `file:line`; strict scope (no drive-by refactors); `AGENTS.md` plus stack and project rules; no invented API (verify doubtful ones via configured docs MCP). Across tasks: the pieces are wired together (callers invoke new core functions, routes/controllers/views connect, no dead code left from replaced work).
3. **Visual / preview checks.** If the stack defines a preview/visual verification step (see `.harness/stacks/<stack>/automation.md`), run it for every `Verification: preview` task as specified there. Otherwise mark N/A in **Checked**.
4. **Known issues.** Read every known-issue / expected-failure test marker the run added (per stack rules): each one is a code defect.
5. **Handover Risks and deviations.** Read `## Handover` (**Risks** and any deviations/deferred notes) of every task moved to `planning/tasks/done/` in the commit range. Dispose of every non-empty item:
   - Leftover code, preview, or comment mismatch against the spec → `major` finding with a fix task (`VERDICT: fix`).
   - Spec wording or design doubt → add a `Severity: wording` or `Severity: blocking` entry to `planning/QUESTIONS.md` (`VERDICT: needs-developer` only if `blocking`).
   - Environment-only runtime risk → cover it with a QA use case in step 6.
   - Already resolved by a later task in the same range, or informational-only → note why it is dismissed.
   List every handover Risk/deviation and its disposition (`fixed` / `questioned` / `qa-covered` / `dismissed`) in **Checked**.
6. **QA coverage.** Read the QA file that `planning/PLAN.md` names (if any). If an acceptance criterion of a `Verification: device` or `Verification: manual` task, or a risk from steps 2 or 5, has no use case, add use cases in a `## Added by review <tag>` section at the end and append their rows to the last Results table (do not create a separate Results table; `.harness/core/docs/QA-FORMAT.md`). Never edit the planner's use cases.

**Fix rounds.** When the prompt says *Fix round*, review only the commits from its base commit to `HEAD` (the fix tasks) and the previous review it names, if any. Steps 1, 2, and 5 for those commits; step 3 only for the previews/visual checks they name; confirm each finding of the previous review that they fix. Copy the previous review's unfixed findings into **Findings** without checking them again. Step 6 only for the use cases of the last Results table.

Write the review file named in the prompt. First line exactly one of:

- `VERDICT: pass`: no blocker or major findings, and every required stack visual/preview check succeeded (per stack automation rules).
- `VERDICT: fix`: there are blocker or major findings, and each can be fixed without a design decision. For each, write a fix task in `planning/tasks/pending/` (format in `.harness/core/docs/TASK-FORMAT.md`, next free number).
- `VERDICT: needs-developer`: a finding needs a design decision (add a `Severity: blocking` entry to `planning/QUESTIONS.md`), a required stack preview check failed, or this is the last review round and findings remain.

Then the sections **Findings** (each `blocker`, `major`, or `minor`, with evidence and rule ID) and **Checked** (checks log, code read, previews/visual checks, handover risks disposed of, and QA use cases added, with results).
