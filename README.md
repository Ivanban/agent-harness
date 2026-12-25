# Agent Harness

A reusable, spec-driven multi-agent development harness for building software with LLM coding agents across any technology stack (iOS, Web Frontend, Backend, Android, CLI).

**Core philosophy:** Humans own the product design and specs (`docs/spec/`). Pluggable coding agents plan, implement, test, and review code against those specs under strict permission boundaries and automated unit + UI/E2E checks. Humans approve plans upfront and give final sign-off (or lightweight feedback) before merging.

---

## How it works (at a glance)

> **Visual guides:**
> - **Interactive diagram (web):** [ivanban.github.io/agent-harness](https://ivanban.github.io/agent-harness/) (or run `open docs/index.html` locally — zero dependencies, works offline) for clickable node inspection, scenario spotlights, and filterable role guardrails.
> - **GitHub-native diagrams (Mermaid):** [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) renders all 4 architecture views (end-to-end flow, `run_task()` state machine, Spec Arbiter triage, roles & config sync) directly on GitHub.

```mermaid
flowchart LR
    Design["1. Design (Human) — docs/spec/"] -->|main| Plan["2. Plan (Planner) — run-plan.sh plan"]
    Plan --> Gate{"Human Plan Approval"}
    Gate -->|approved| Exec["3. Execute (Executor / Tester)"]
    Exec --> Check["check.sh + ui-test.sh + auto-commit"]
    Check -->|next task| Exec
    Check -->|spike| Spike["Spike Gate (Human validates)"]
    Spike -->|resume| Exec
    Check -->|0 pending| Review["4. Review (Reviewer) — diff, UI tests, previews"]
    Review -->|VERDICT: fix| Exec
    Review -->|VERDICT: pass| Signoff["5. Human Sign-off — run-plan.sh signoff"]
    Signoff -->|"[f] feedback"| Feedback["Feedback Planner (fixes + regression tests)"]
    Feedback --> Gate
    Signoff -->|"[a] approve"| Merge["6. Merge & Clean — git merge + clean-run.sh"]

    Questions["Blocking QUESTIONS.md (any stage)"] -.-> Arbiter["Spec Arbiter (Read-only)"]
    Arbiter -.->|resolved| Exec
    Arbiter -.->|needs-human| Applier["Human + Spec Applier"]
```

```text
1. Design (Human + strong model in chat)
     └─► Write/update specs in docs/spec/ (and optional UI boards in docs/design/)
2. Plan (scripts/run-plan.sh plan "<phase>")
     └─► Planner breaks specs into small tasks in planning/tasks/pending/ → stops for mandatory human approval
3. Execute & Review (scripts/run-plan.sh execute)
     ├─► Executor implements one task per fresh session → scripts/check.sh → auto-commit
     ├─► Tester writes spec-derived unit & UI/E2E tests in a separate session (never edits production code)
     └─► Reviewer audits every commit against specs, UI tests (--changed or --full) & previews → pass (+ Sign-off Brief) | fix | needs-developer
4. Human Sign-off & Feedback (scripts/run-plan.sh signoff)
     └─► Human reads Sign-off Brief & smoke-tests build → [a] approve & merge, or [f] submit feedback (fixes + regression tests)
5. Merge & clean (git merge + scripts/clean-run.sh)
```

### Roles

| Role | Configured via (`scripts/automation.env`) | Recommended model tier | Does | Never does |
|---|---|---|---|---|
| **Designer** | Developer + chat model | Strong reasoning | Makes design decisions, writes `docs/spec/`, `docs/design/`, and optional `planning/run/design-brief.md` | Writes production code |
| **Planner** | `PLANNER_RUNNER` / `PLANNER_MODEL` | Strong reasoning | Reads specs (and `planning/run/design-brief.md`), writes tasks (`planning/tasks/pending/`) and `planning/PLAN.md` | Edits code or specs, runs shell commands |
| **Executor** | `EXECUTOR_RUNNER` / `EXECUTOR_MODEL` (escalates to `ESCALATION_*`) | Fast or mid-tier coding | Implements one task in a fresh session, runs `scripts/build.sh`, writes `## Handover` | Commits, edits specs/harness, runs the app |
| **Tester** | `TESTER_RUNNER` / `TESTER_MODEL` (separate session) | Mid-tier / strong coding *(avoid flash/small, esp. for UI tests)* | Writes unit and UI/E2E tests strictly from spec rules (public signatures for unit tests; view structure/identifiers for UI tests) and checks that they compile | Runs tests (the script does), edits production code, alters expected values to match buggy code |
| **Reviewer** | `REVIEWER_RUNNER` / `REVIEWER_MODEL` | Strong reasoning / audit (`>=` Executor) | Audits every task against specs, UI test logs (scoped or full) & previews, disposes handover risks, writes `## Sign-off Brief` | Edits production code or specs, runs the app |
| **Spec Arbiter** | `ARBITER_RUNNER` / `ARBITER_MODEL` (read-only) | Strong reasoning | Triages blocking questions: auto-resolves false blockers from existing specs/brief, or drafts A/B/C options + exact spec patches | Edits any file, makes product decisions |
| **Spec Applier** | `ARBITER_RUNNER` / `ARBITER_MODEL` (locked to approved files) | Strong reasoning | Applies developer-approved options (`[1..N]`) or wording batches (`scripts/run-plan.sh answer`) to `docs/spec/` | Edits code, tests, tasks, or invents unapproved changes |
| **Verifier** | Developer | — | Approves plans & design options, smoke-tests build, signs off or submits feedback (`signoff`), merges | — |

The workflow is **runner- and model-agnostic**: each role picks its own CLI runner (`claude`, `opencode`, `agy`, `gemini`, `codex`, or `custom`) and model in `scripts/automation.env`.

### Prerequisites

- **Core tools:** `git`, `python3` (stdlib only, no pip packages), and `jq` (`brew install jq`, used by `scripts/follow-log.sh`)
- **For automated runs (`scripts/run-plan.sh`):** Any supported CLI runner configured in `scripts/automation.env` — e.g. Google Antigravity CLI (`agy`), [Claude Code](https://docs.anthropic.com/en/docs/claude-code) (`claude`), [OpenCode](https://opencode.ai/) (`opencode`, including Anthropic/OpenAI/Google/OpenRouter/local Ollama models), Gemini CLI (`gemini`), OpenAI Codex CLI (`codex`), or a custom command (`*_CMD`).
- **Stack tools (optional):** checked automatically by `python3 .harness/bin/doctor.py` (see `stacks/<name>/SETUP.md`).

---

## Repository structure

```text
agent-harness/
├── bin/
│   ├── init.sh                # Non-destructively bootstraps a new or in-progress project
│   ├── sync.py                # Renders agent configs, permissions, and script wrappers from harness.json + stack.json
│   ├── update.py              # Vendors/updates active stacks in .harness/, verifies integrity, and exports local edits
│   ├── doctor.py              # Checks CLI tools, installed skills, MCP servers, and stack setup
│   ├── harness-config.py      # Merges stack.json + harness.json and enforces role path boundaries
│   ├── arbiter.py             # Parses Spec Arbiter verdicts/options, QUESTIONS.md, and tree-boundary guards
│   └── qa-results.py          # Parses active-round Results tables from QA files
├── core/
│   ├── AGENTS.md              # Universal coding-agent instructions (synced to project root)
│   ├── CLAUDE.md              # @AGENTS.md (synced to project root)
│   ├── docs/
│   │   ├── AUTOMATION.md      # Universal Planner / Executor / Tester / Reviewer / Spec Arbiter rules
│   │   ├── DOC-FORMAT.md      # Spec and Markdown documentation conventions
│   │   ├── TASK-FORMAT.md     # Task file format and Verification types
│   │   └── QA-FORMAT.md       # Manual QA file format and fix-round rules
│   ├── scripts/
│   │   ├── run-plan.sh        # Orchestrator: plan | execute | review | signoff (approve) | answer | qa
│   │   ├── check.sh           # Sync drift check + 4,000-token context budget + build.sh + test.sh
│   │   ├── follow-log.sh      # Live-formats stream-json and plain-text agent logs (requires jq)
│   │   └── clean-run.sh       # Archives run.log and cleans transient logs/arbiter/design-brief after merge
│   └── templates/
│       ├── QUESTIONS.md       # Starter open-questions log
│       └── automation.env     # Starter per-role CLI runner, model-tier & limit config
├── docs/
│   ├── ARCHITECTURE.md        # GitHub-native Mermaid diagrams and tables for every stage & role
│   └── index.html             # Self-contained interactive visual map (served via GitHub Pages / open locally)
└── stacks/
    ├── README.md              # How to author stack packs (with Web, Backend, Android recipes)
    ├── ios-swift/             # Reusable iOS / Swift 6 / SwiftUI stack pack
    │   ├── stack.json         # Recommended MCPs (Sosumi), Xcode plugin, skills, CLI prereqs, role tools
    │   ├── SETUP.md           # Step-by-step developer onboarding for iOS
    │   ├── rules.md           # Reusable Swift 6 & SwiftUI rules (SW1–SW10)
    │   ├── automation.md      # iOS Planner / Tester / Reviewer addendum (RenderPreview, withKnownIssue)
    │   ├── swiftlint-base.yml # Reusable SwiftLint base configuration
    │   ├── scripts/           # Reusable swiftlint.sh and Xcode update-skills.sh
    │   └── templates/         # Starter harness.json, build.sh, test.sh
    ├── android-kotlin/        # Reusable Android / Kotlin / Jetpack Compose stack pack
    │   ├── stack.json         # Recommended MCPs (Context7), Gradle/manifest protections, CLI prereqs, role tools
    │   ├── SETUP.md           # Step-by-step developer onboarding for Android
    │   ├── rules.md           # Reusable Kotlin & Jetpack Compose rules (KC1–KC10)
    │   ├── automation.md      # Android Planner / Tester / Reviewer addendum (Robolectric UI tests, @Ignore)
    │   ├── detekt-base.yml    # Reusable Detekt base configuration
    │   ├── scripts/           # Reusable lint-guards.sh (bans lint suppressions & GlobalScope)
    │   └── templates/         # Starter harness.json, build.sh, test.sh, ui-test.sh
    └── web-ts/                # Reusable TypeScript web stack pack (Next.js App Router, React, Tailwind, Bun)
        ├── stack.json         # Recommended MCPs (Context7), config/lockfile protections, Bun/Node prereqs, role tools
        ├── SETUP.md           # Step-by-step developer onboarding for Web TypeScript
        ├── rules.md           # Reusable TypeScript, Next.js & React rules (WT1–WT10)
        ├── automation.md      # Web Planner / Tester / Reviewer addendum (Playwright E2E, test.failing)
        ├── scripts/           # Reusable lint-guards.sh (bans lint/TS suppressions, XSS, stray logs, server env leaks)
        └── templates/         # Starter harness.json, build.sh, test.sh, ui-test.sh
```

---

## How projects consume this repository

Each project vendors the active subset of `agent-harness` (`bin/`, `core/`, `LICENSE`, `README.md`, and the stacks declared in `harness.json`) as ordinary committed files under `.harness/`, with provenance and SHA-256 checksums recorded in `.harness/.vendored.json`.

Why vendored `.harness/` (instead of a Git submodule)?
- **Zero submodule fragility:** Branch switches, `git stash`, `git pull`, and automated `run-plan.sh` commits never leave `.harness/` detached or on a stale commit. Plain `git clone` works out of the box with no extra flags or global installs.
- **Version-pinned per project:** Each project's `harness.json` pins its `harness.repo` + `harness.ref` (branch, tag, or commit SHA), and `.harness/.vendored.json` locks the exact vendored commit and file hashes.
- **Readable inside agent sandboxes:** Because `.harness/` lives inside the project workspace, Claude Code, OpenCode, and IDE agents can read `.harness/core/docs/*` and `.harness/stacks/*` without escaping the workspace sandbox.
- **One manifest (`harness.json`) drives everything:** `python3 .harness/bin/sync.py` merges `stacks/<name>/stack.json` defaults with the project's `harness.json` and generates all tool-specific config files automatically:
  - `AGENTS.md` and `CLAUDE.md`
  - `.claude/settings.json`, `.claude/automation-settings.json`, and `.claude/spec-editor-settings.json`
  - `.mcp.json` (when MCP servers are configured)
  - `opencode.json`, `.opencode/agents/executor.md`, and `.opencode/agents/tester.md`
  - Thin executable wrappers in `scripts/{run-plan.sh,check.sh,follow-log.sh,clean-run.sh,update-harness.sh}`
  - `.claude/skills -> ../.agents/skills` symlink (and any `bundled` stack skills)

`scripts/check.sh` runs `python3 .harness/bin/sync.py --check` on every check so generated configs can never silently drift out of sync with `harness.json` or `.harness/`, and warns if `.harness/` has unexported local edits or was vendored from a local checkout.

---

## Adding `agent-harness` to a project

### Option A: Brand-new project

Keep one local clone of `agent-harness` (for example `~/dev/agent-harness`), then run `init.sh` from the root of your new Git repository:

```sh
# Vendors .harness/ (active stacks only) and scaffolds project files
~/dev/agent-harness/bin/init.sh --stack none
# Or for an iOS, Android, or Web TypeScript project:
~/dev/agent-harness/bin/init.sh --stack ios-swift
~/dev/agent-harness/bin/init.sh --stack android-kotlin
~/dev/agent-harness/bin/init.sh --stack web-ts
```

Then configure the four project-owned pieces:
1. **`harness.json`** — set `projectName`, `harness.repo`/`ref`, `sourcePaths`, `testPaths`, `protectedPaths`, `deniedShellCommands`, `mcpServers`, and `qa.target`.
2. **`scripts/build.sh` and `scripts/test.sh`** (plus optional `scripts/ui-test.sh`) — implement the project contract scripts:
   - `scripts/build.sh`: compiles/typechecks and runs all linters (exits non-zero on error).
   - `scripts/test.sh [--build-only]`: runs unit tests (with `--build-only`, compiles tests without running assertions for deferred-test tasks).
   - `scripts/ui-test.sh [--build-only] [--only <Suite[,SuiteB]> | --changed <base>]` *(optional)*: runs end-to-end UI tests (`--build-only` only compiles them, for the Tester; scoped per task with `--only`, scoped to affected suites on normal review rounds with `--changed <base>` when supported, and full on `review --full`).
3. **`scripts/automation.env`** — choose each role's CLI runner (`*_RUNNER`), model (`*_MODEL`), retry limits, and optional `NTFY_TOPIC`. This file is project-owned and never overwritten by `init.sh` or `scripts/update-harness.sh`.
4. **`docs/project-rules.md`** (or `docs/<stack>-rules.md`) — document your folder layout, architecture boundaries, and project-specific rules.

Finally, lock to upstream (if you initialized from a local clone) and verify your environment:

```sh
scripts/update-harness.sh
python3 .harness/bin/doctor.py
scripts/check.sh
```

### Option B: Project already in progress

`init.sh` and `sync.py` are **strictly non-destructive** — existing project instructions, skills, and agent configs are preserved automatically:

- **Project-owned files kept intact:** never overwrites existing `harness.json`, `scripts/build.sh`, `scripts/test.sh`, `scripts/automation.env`, `planning/QUESTIONS.md`, or `docs/*-rules.md`.
- **Automatic `AGENTS.md` / `CLAUDE.md` migration:** if your repo already has a custom `AGENTS.md` or non-trivial `CLAUDE.md`, `init.sh` migrates its content into `docs/project-rules.md` (or the stack's `defaultProjectRules`) and registers it in `harness.json` before `sync.py` writes the harness-managed root `AGENTS.md` and `CLAUDE.md`. If `docs/project-rules.md` already exists, the pre-existing `AGENTS.md`/`CLAUDE.md` is backed up to `*.pre-harness.bak` instead of being discarded.
- **Non-destructive `.claude/skills` migration:** when `.claude/skills` is a real directory, `sync.py` removes redundant symlinks pointing into `.agents/skills/`, migrates any real skills from `.claude/skills/<name>` into `.agents/skills/<name>` (or moves `.claude/skills` to `.agents/skills` if `.agents/skills` does not exist yet), and aborts safely without deleting either copy if a differing real skill exists in both directories. Only after all children are safely accounted for is `.claude/skills` replaced with the symlink `../.agents/skills`. `init.sh` also auto-registers discovered skills in `harness.json` so `doctor.py` recognizes them immediately.
- **Pre-existing agent config backups:** on first-time adoption (when `.harness/` does not exist yet), any pre-existing `.claude/settings.json`, `.mcp.json`, or `opencode.json` is backed up to `<file>.pre-harness.bak` before `sync.py` writes the harness-managed versions.

1. From your project root, run `~/dev/agent-harness/bin/init.sh --stack <stack|none>`.
2. Review the migrated instructions in `docs/project-rules.md` (and merge any `.pre-harness.bak` config or instruction backups into `harness.json` / `docs/project-rules.md`, then re-run `python3 .harness/bin/sync.py` and delete the `.pre-harness.bak` files).
3. Merge your existing build/lint/test commands into `scripts/build.sh` and `scripts/test.sh`.
4. Run `scripts/update-harness.sh`, `python3 .harness/bin/doctor.py`, and `scripts/check.sh`.
5. You do **not** need to write specs for legacy code upfront — add specs under `docs/spec/` incrementally for new features or refactors.

### Cloning a project that uses `.harness`

A plain `git clone <project-repo-url>` is all that's needed — `.harness/` is committed directly in the repo.

---

## Day-to-day workflow inside a project

### 1. Design
Write or update the feature spec in `docs/spec/` following `.harness/core/docs/DOC-FORMAT.md` (metadata block, numbered rule IDs that never change, worked examples, out of scope). Commit spec changes on `main`. Optionally have your design chat write a 10–20 line phase summary (key tradeoffs, rejected alternatives, deliberate deferrals) to `planning/run/design-brief.md` (gitignored, auto-cleaned after merge) so the Planner and Spec Arbiter inherit the "why" without bloating `docs/spec/DECISIONS.md`.

### 2. Plan
```sh
scripts/run-plan.sh plan "<phase>: <specs, rule IDs, out of scope>"
# Follow live in another terminal:
scripts/follow-log.sh planning/run/logs/plan.log
```
Planning always stops for your approval: review `planning/PLAN.md` and `planning/tasks/pending/` before running `execute`. If the Planner raises blocking questions, the Spec Arbiter triages them automatically (resolving false blockers from existing specs or offering `[1..N]` / `[c]` Design Chat / `[d]` inline session).

### 3. Execute & Review
```sh
scripts/run-plan.sh execute
```
- Runs every pending task in dependency order (Executor or Tester per task, using the runner and model configured in `scripts/automation.env`).
- Runs `scripts/check.sh` (plus scoped `scripts/ui-test.sh` for UI test tasks) and verifies role path boundaries after each attempt.
- Commits each passing task and moves it to `planning/tasks/done/`.
- Automatically runs the Spec Arbiter on any blocking question: false blockers resolve from existing specs and retry silently; real product decisions prompt `[1..N]` (apply option & resume), `[c]` (copy synced brief for your Design Chat), `[d]` (inline session), `[s]` (park & continue independent tasks), or `[q]` (stop).
- Automatically runs the final code review (running `scripts/ui-test.sh --changed <base>` when supported, or full `scripts/ui-test.sh` on `review --full`) when no pending tasks remain (re-run manually with `scripts/run-plan.sh review [--redo|--full]`). When it passes, the Reviewer writes a concise `## Sign-off Brief` listing what changed, automated checks passed, and only the few items (if any) that need manual spot-checking.
- Resolve any parked blocking questions or accumulated `wording`-only spec notes in one sweep with:
  ```sh
  scripts/run-plan.sh answer
  ```

### 4. Human Sign-off & Feedback
1. Smoke-test the build naturally using the Reviewer's `## Sign-off Brief` (no per-use-case QA spreadsheet needed when unit + UI/E2E tests cover the flows).
2. Run:
   ```sh
   scripts/run-plan.sh signoff   # alias: approve
   ```
   - **`[a]` Approve & finish:** optionally sweeps accumulated `wording` notes, then confirms **Ready to merge**.
   - **`[f]` Request changes:** enter plain-language feedback bullets directly (or edit `planning/FEEDBACK.md` first). The Planner creates fix tasks **and paired automated regression tests** for automatable bugs (showing a clear **Feedback Coverage** summary in `planning/PLAN.md`), then stops for your approval before you run `scripts/run-plan.sh execute`.
   - *(Legacy/spike mode: if a plan explicitly sets `QA: planning/qa/...` in `planning/PLAN.md`, `scripts/run-plan.sh qa [--resume]` remains available.)*

### 5. Merge & clean
Merge `auto/...` into `main`, then archive timings and delete transient logs:

```sh
scripts/clean-run.sh
```

---

## Upgrading and developing the harness

### Pulling upstream updates into a project

```sh
scripts/update-harness.sh              # fetch harness.ref from harness.repo, re-vendor active stacks, sync + doctor
scripts/update-harness.sh --status     # inspect vendored commit, local edits, and upstream status
scripts/update-harness.sh --ref v1.2.0 --pin   # pin a specific tag/branch/SHA in harness.json
scripts/check.sh
```

Review `git diff` and commit the updated `.harness/` snapshot plus any regenerated configs. Because `scripts/automation.env` is project-owned (never overwritten on updates so your runner/model choices stay intact), diff it against `.harness/core/templates/automation.env` when adopting newly added options (such as `*_RUNNER` settings).

### Iterating on `agent-harness` locally

1. Edit in your standalone `agent-harness` clone and run `python3 tests/check-harness.py`.
2. Test live inside a consuming project before pushing:
   ```sh
   scripts/update-harness.sh --from /path/to/agent-harness
   # Or set HARNESS_LOCAL_REPO=/path/to/agent-harness in your shell and run:
   scripts/update-harness.sh --local
   ```
   (`scripts/check.sh` prints a reminder while vendored from a local checkout, without failing.)
3. If you made a quick fix directly inside a project's `.harness/`, copy it back into your harness clone before committing upstream:
   ```sh
   scripts/update-harness.sh --export /path/to/agent-harness
   ```
4. Commit and push in `agent-harness`, then run `scripts/update-harness.sh` in the consuming project to lock `.harness/.vendored.json` to the pushed commit.

---

## Understanding `harness.json`

Every consuming project has a single `harness.json` at repo root. All fields are optional except `projectName`; values from `stacks/<name>/stack.json` are inherited automatically and merged with project overrides:

```json
{
  "schemaVersion": 1,
  "projectName": "MyApp",
  "harness": {
    "repo": "https://github.com/Ivanban/agent-harness.git",
    "ref": "main"
  },
  "stacks": ["ios-swift"],
  "projectRules": ["docs/ios-rules.md"],
  "sourcePaths": ["MyApp/**", "Packages/**"],
  "testPaths": ["Packages/MyAppCore/Tests/**"],
  "protectedPaths": ["Packages/MyAppCore/Package.swift"],
  "askPaths": ["Packages/MyAppCore/Package.swift"],
  "deniedShellCommands": [],
  "mcpServers": {},
  "disabledMcpServers": [],
  "skills": ["swiftui-specialist", "swiftui-whats-new-27"],
  "tokenBudget": 4000,
  "qa": {
    "target": "the iPhone",
    "language": "Spanish"
  }
}
```

- **`harness`**: Upstream `repo` URL and `ref` (branch, tag, or commit SHA) used by `scripts/update-harness.sh`.
- **`stacks`**: Stack packs to vendor and inherit from `.harness/stacks/<name>/`.
- **`projectRules`**: Project-specific rule files (counted alongside `AGENTS.md`, `CLAUDE.md`, and stack `rules.md` against the 4,000-token context budget).
- **`sourcePaths`**: Directories denied to Planner and Reviewer (`automation-settings.json`).
- **`testPaths`**: Only paths the Tester agent is allowed to edit (besides the active task file and `planning/QUESTIONS.md`).
- **`protectedPaths` / `askPaths`**: Extra files protected from Executor edits (merged with universal harness files and stack defaults).
- **`deniedShellCommands`**: Underlying build/test commands blocked so agents always use `scripts/build.sh` and `scripts/test.sh`.
- **`mcpServers` / `disabledMcpServers`**: Add project MCP servers or disable a stack's default MCP server.
- **`skills`**: Skills enabled for this project (verified by `doctor.py`; synced automatically for `bundled` stacks).
- **`reviewPreflight`**: Optional shell command checked before `scripts/run-plan.sh review` runs (inherits from stack; set `""` to disable).

---

## Adding a new technology stack

See [`stacks/README.md`](stacks/README.md) for the full `stack.json` schema, skill strategies (`bundled`, `script`, `external`), the included `ios-swift`, `android-kotlin`, and `web-ts` packs, and recipes for Backend (Go/Python/Node) and other stacks.

---

## Periodic harness review

Review the harness after every major feature (or every ~10 tasks):
1. Run `scripts/check.sh` and check the context size line (keep total base + stack + project rules under 4,000 tokens).
2. Read the `## Handover` sections of recently completed tasks. Turn recurring mistakes or **Risks** into automated checks/linters first; add a prose rule only when a check cannot express it.
3. Delete rules that a linter now enforces or that no task needed.
4. Prune superseded entries in `docs/spec/DECISIONS.md` (or split per-spec under `docs/spec/decisions/` if it grows large).
5. Keep stack skills up to date (run your stack's `syncScript`, if configured in `stack.json`).

---

## Contributing & License

Contributions (especially new stack packs under `stacks/`) are welcome — see [`CONTRIBUTING.md`](CONTRIBUTING.md).

Released into the public domain under [The Unlicense](LICENSE): copy, modify, fork, and use freely for any purpose, with no restrictions.
