# Agent Harness

A reusable, spec-driven multi-agent development harness for building software with LLM coding agents across any technology stack (iOS, Web Frontend, Backend, Android, CLI).

**Core philosophy:** Humans own the product design and specs (`docs/spec/`). Agents plan, implement, test, and review code against those specs under strict permission boundaries and automated checks. Humans verify the finished build using a concrete QA checklist.

---

## How it works (at a glance)

> **Visual guides:**
> - **Interactive diagram (web):** [ivanban.github.io/agent-harness](https://ivanban.github.io/agent-harness/) (or run `open docs/index.html` locally — zero dependencies, works offline) for clickable node inspection, scenario spotlights, and filterable role guardrails.
> - **GitHub-native diagrams (Mermaid):** [`docs/ARCHITECTURE.md`](docs/ARCHITECTURE.md) renders all 4 architecture views (end-to-end flow, `run_task()` state machine, Spec Arbiter triage, roles & config sync) directly on GitHub.

```mermaid
flowchart LR
    Design["1. Design (Human) — docs/spec/"] -->|main| Plan["2. Plan (Claude) — run-plan.sh plan"]
    Plan --> Gate{"Plan OK? (or AUTO_APPROVE)"}
    Gate --> Exec["3. Execute (OpenCode) — Executor / Tester"]
    Exec --> Check["check.sh + ui-test.sh + auto-commit"]
    Check -->|next task| Exec
    Check -->|spike| Spike["Spike Gate (Human validates)"]
    Spike -->|resume| Exec
    Check -->|0 pending| Review["4. Review (Claude) — diff, previews, risks"]
    Review -->|VERDICT: fix| Exec
    Review -->|VERDICT: pass| QA["5. Manual QA (Human) — run-plan.sh qa"]
    QA -->|Fail / comment| QAFix["QA Fix Planner (round N+1 / --resume)"]
    QAFix --> Exec
    QA -->|All Pass| Merge["6. Merge & Clean — git merge + clean-run.sh"]

    Questions["Blocking QUESTIONS.md (any stage)"] -.-> Arbiter["Spec Arbiter (Read-only)"]
    Arbiter -.->|resolved| Exec
    Arbiter -.->|needs-human| Applier["Human + Spec Applier"]
```

```text
1. Design (Human + strong model in chat)
     └─► Write/update specs in docs/spec/ (and optional UI boards in docs/design/)
2. Plan (scripts/run-plan.sh plan "<phase>")
     └─► Planner agent breaks specs into small tasks in planning/tasks/pending/ + a QA file
3. Execute (scripts/run-plan.sh execute)
     ├─► Executor agent implements one task per fresh session → scripts/check.sh → auto-commit
     ├─► Tester agent writes spec-derived tests in a separate session (unit: public declarations only; UI: view structure/identifiers only)
     └─► Reviewer agent audits every commit against specs, runs visual/preview checks → pass | fix | needs-developer
4. Manual QA (Human + scripts/run-plan.sh qa)
     └─► Human runs the QA file, fills Pass/Fail/Comments → script turns Fails & comments into fix tasks
5. Merge & clean (git merge + scripts/clean-run.sh)
```

### Roles

| Role | Default runner | Does | Never does |
|---|---|---|---|
| **Designer** | Developer + strong model in chat | Makes design decisions, writes `docs/spec/`, `docs/design/`, and optional `planning/run/design-brief.md` | Writes production code |
| **Planner** | Claude Code (`PLANNER_MODEL`) | Reads specs (and `planning/run/design-brief.md`), writes tasks (`planning/tasks/pending/`), `planning/PLAN.md`, and QA file | Edits code or specs, runs shell commands |
| **Executor** | OpenCode (`EXECUTOR_MODEL`) | Implements one task in a fresh session, runs `scripts/build.sh`, writes `## Handover` | Commits, edits specs/harness, runs the app |
| **Tester** | OpenCode (`TESTER_MODEL`, separate session) | Writes & runs unit and UI tests strictly from spec rules and worked examples (public signatures for unit tests; view structure/identifiers for UI tests) | Edits production code, alters expected values to match buggy code |
| **Reviewer** | Claude Code (`REVIEWER_MODEL`, stronger than Executor) | Audits every task against specs, runs stack preview checks, disposes handover risks, checks QA coverage | Edits production code or specs, runs the app |
| **Spec Arbiter** | Claude Code (`REVIEWER_MODEL`, read-only) | Triages blocking questions: auto-resolves false blockers from existing specs/brief, or drafts A/B/C options + exact spec patches | Edits any file, makes product decisions |
| **Spec Applier** | Claude Code (`REVIEWER_MODEL`, locked to `docs/spec/` + `QUESTIONS.md`) | Applies developer-approved options (`[1..N]`) or wording batches (`scripts/run-plan.sh answer`) to `docs/spec/` | Edits code, tests, tasks, or invents unapproved changes |
| **Verifier** | Developer | Approves design options, runs the QA file in the target environment, triages findings, merges | — |

The workflow is tool-agnostic: models and limits live in each project's `scripts/automation.env`.

### Prerequisites

- **Core tools:** `git`, `python3` (stdlib only, no pip packages), and `jq` (`brew install jq`, used by `scripts/follow-log.sh`)
- **For automated runs (`scripts/run-plan.sh`):** [Claude Code](https://docs.anthropic.com/en/docs/claude-code) (`claude`, used for Planner and Reviewer) and [OpenCode](https://opencode.ai/) (`opencode`, used for Executor and Tester). Edit `scripts/automation.env` after running `opencode models` to pick any model providers configured on your machine.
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
│   │   ├── run-plan.sh        # Orchestrator: plan | execute | review | qa | qa --resume | answer
│   │   ├── check.sh           # Sync drift check + 4,000-token context budget + build.sh + test.sh
│   │   ├── follow-log.sh      # Live-formats Claude Code stream-json logs (requires jq)
│   │   └── clean-run.sh       # Archives run.log and cleans transient logs/arbiter/design-brief after merge
│   └── templates/
│       ├── QUESTIONS.md       # Starter open-questions log
│       └── automation.env     # Starter model & tool config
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
    └── android-kotlin/        # Reusable Android / Kotlin / Jetpack Compose stack pack
        ├── stack.json         # Recommended MCPs (Context7), Gradle/manifest protections, CLI prereqs, role tools
        ├── SETUP.md           # Step-by-step developer onboarding for Android
        ├── rules.md           # Reusable Kotlin & Jetpack Compose rules (KC1–KC10)
        ├── automation.md      # Android Planner / Tester / Reviewer addendum (Robolectric UI tests, @Ignore)
        ├── detekt-base.yml    # Reusable Detekt base configuration
        ├── scripts/           # Reusable lint-guards.sh (bans lint suppressions & GlobalScope)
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
# Or for an iOS or Android project:
~/dev/agent-harness/bin/init.sh --stack ios-swift
~/dev/agent-harness/bin/init.sh --stack android-kotlin
```

Then configure the three project-owned pieces:
1. **`harness.json`** — set `projectName`, `harness.repo`/`ref`, `sourcePaths`, `testPaths`, `protectedPaths`, `deniedShellCommands`, `mcpServers`, and `qa.target`.
2. **`scripts/build.sh` and `scripts/test.sh`** — implement the two project contract scripts:
   - `scripts/build.sh`: compiles/typechecks and runs all linters (exits non-zero on error).
   - `scripts/test.sh [--build-only]`: runs unit tests (with `--build-only`, compiles tests without running assertions for deferred-test tasks).
3. **`docs/project-rules.md`** (or `docs/<stack>-rules.md`) — document your folder layout, architecture boundaries, and project-specific rules.

Finally, lock to upstream (if you initialized from a local clone) and verify your environment:

```sh
scripts/update-harness.sh
python3 .harness/bin/doctor.py
scripts/check.sh
```

### Option B: Project already in progress

`init.sh` is **non-destructive**: it never overwrites existing `harness.json`, `scripts/build.sh`, `scripts/test.sh`, `scripts/automation.env`, `planning/QUESTIONS.md`, or `docs/*-rules.md`.

1. From your project root, run `~/dev/agent-harness/bin/init.sh --stack <stack|none>`.
2. If your repo already has an `AGENTS.md` or `CLAUDE.md` with project-specific instructions, move those project-specific bullets into `docs/project-rules.md` before running `sync.py` (which manages the universal `AGENTS.md` and `CLAUDE.md`).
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
Review `planning/PLAN.md`, `planning/tasks/pending/`, and the generated QA file. If the Planner raises blocking questions, the Spec Arbiter triages them automatically (resolving false blockers from existing specs or offering `[1..N]` / `[c]` Design Chat / `[d]` inline Claude).

### 3. Execute & Review
```sh
scripts/run-plan.sh execute
```
- Runs every pending task in dependency order (Executor or Tester per task).
- Runs `scripts/check.sh` and verifies role path boundaries after each attempt.
- Commits each passing task and moves it to `planning/tasks/done/`.
- Automatically runs the Spec Arbiter on any blocking question: false blockers resolve from existing specs and retry silently; real product decisions prompt `[1..N]` (apply option & resume), `[c]` (copy synced brief for your Design Chat), `[d]` (inline Claude), `[s]` (park & continue independent tasks), or `[q]` (stop).
- Automatically runs the final code review when no pending tasks remain (re-run manually with `scripts/run-plan.sh review [--redo|--full]`).
- Resolve any parked blocking questions or accumulated `wording`-only spec notes in one sweep with:
  ```sh
  scripts/run-plan.sh answer
  ```

### 4. Manual QA & fix rounds
1. Test the build using the plan's QA file (`planning/qa/<N>-<topic>.md`) and fill in its last Results table (`Pass`, `Fail`, `Accepted`, `N/A`). Do not commit yet.
2. If any `Fail` requires a spec change, update `docs/spec/` on the `auto/...` branch first and prefix **What you saw** with `Spec updated YYYY-MM-DD (<rule IDs>): ...`.
3. Run:
   ```sh
   scripts/run-plan.sh qa
   ```
   - If all rows pass with no comments → **Ready to merge**.
   - Otherwise → Planner turns every `Fail` and comment into fix tasks (or blocking questions → resolve in specs, commit, then run `scripts/run-plan.sh qa --resume`).
4. Run `scripts/run-plan.sh execute` to apply fixes and re-verify.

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

Review `git diff` and commit the updated `.harness/` snapshot plus any regenerated configs.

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

See [`stacks/README.md`](stacks/README.md) for the full `stack.json` schema, skill strategies (`bundled`, `script`, `external`), and concrete recipes for Web TypeScript, Backend (Go/Python/Node), and Android Kotlin.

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
