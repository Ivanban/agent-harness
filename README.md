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
| **Designer** | Developer + chat model (`harness-designer` skill + `harness mcp`) | Strong reasoning | Works on `main` only: writes `docs/spec/`, `docs/design/`, `planning/run/briefs/<slug>.md`, audits plans via `harness_read_run` / `planning/run/active/<slug>/`, triggers `plan`/`execute` (with approval), resolves questions & syncs specs | Writes production code, opens worktrees, auto-commits on `main` |
| **Planner** | `PLANNER_RUNNER` / `PLANNER_MODEL` | Strong reasoning | Reads specs (and `planning/run/design-brief.md`), writes tasks (`planning/tasks/pending/`) and `planning/PLAN.md` | Edits code or specs, runs shell commands |
| **Executor** | `EXECUTOR_RUNNER` / `EXECUTOR_MODEL` (escalates to `ESCALATION_*`) | Fast or mid-tier coding | Implements one task in a fresh session, runs `scripts/build.sh`, writes `## Handover` | Commits, edits specs/harness, runs the app |
| **Tester** | `TESTER_RUNNER` / `TESTER_MODEL` (separate session) | Mid-tier / strong coding *(avoid flash/small, esp. for UI tests)* | Writes unit and UI/E2E tests strictly from spec rules (public signatures for unit tests; view structure/identifiers for UI tests) and checks that they compile | Runs tests (the script does), edits production code, alters expected values to match buggy code |
| **Reviewer** | `REVIEWER_RUNNER` / `REVIEWER_MODEL` | Strong reasoning / audit (`>=` Executor) | Audits every task against specs, UI test logs (scoped or full) & previews, disposes handover risks, writes `## Sign-off Brief` | Edits production code or specs, runs the app |
| **Spec Arbiter** | `ARBITER_RUNNER` / `ARBITER_MODEL` (read-only) | Strong reasoning | Triages blocking questions: auto-resolves false blockers from existing specs/brief, or drafts A/B/C options + exact spec patches | Edits any file, makes product decisions |
| **Spec Applier** | `ARBITER_RUNNER` / `ARBITER_MODEL` (locked to approved files) | Strong reasoning | Applies developer-approved options (`[1..N]`) or wording batches (`scripts/run-plan.sh answer`) to `docs/spec/` | Edits code, tests, tasks, or invents unapproved changes |
| **Verifier** | Developer | — | Approves plans & design options, smoke-tests build, signs off or submits feedback (`signoff`), merges | — |

The workflow is **runner- and model-agnostic**: each role picks its own CLI runner (`claude`, `opencode`, `agy`, `gemini`, `codex`, or `custom`) and model in `scripts/automation.env`.

### Prerequisites

- **Core tools:** `git` (compiled Swift CLI binaries `harness` and `harness-<stack>` are downloaded automatically from GitHub Releases and cached locally — no `python3`, `jq`, or Swift toolchain required on target machines; local `--local` development builds via `swift`).
- **For automated runs (`scripts/run-plan.sh`):** Any supported CLI runner configured in `scripts/automation.env` — e.g. Google Antigravity CLI (`agy`), [Claude Code](https://docs.anthropic.com/en/docs/claude-code) (`claude`), [OpenCode](https://opencode.ai/) (`opencode`, including Anthropic/OpenAI/Google/OpenRouter/local Ollama models), Gemini CLI (`gemini`), OpenAI Codex CLI (`codex`), or a custom command (`*_CMD`).
- **Stack tools (optional):** checked automatically by `.harness/bin/harness doctor` (see `stacks/<name>/SETUP.md`).

---

## Repository structure

```text
agent-harness/
├── bin/
│   ├── harness-exec           # Minimal POSIX launcher (resolves/downloads/verifies cached Swift binaries)
│   ├── harness-exec.ps1       # Minimal Windows PowerShell launcher
│   ├── harness                # Delegates to compiled `harness` binary (init, sync, update, doctor, runs, arbiter, qa-results, check, clean-run, follow-log, run-plan, mcp)
│   ├── harness-ios            # Delegates to compiled `harness-ios` binary (SwiftSyntax SW7/SW11/SW12 lint, slot-env, pick-simulator, review-context, update-skills)
│   ├── harness-web            # Delegates to compiled `harness-web` binary (lint-guards)
│   ├── harness-android        # Delegates to compiled `harness-android` binary (lint-guards)
│   └── init.sh                # Delegates to `harness init`
├── cli/                       # SwiftPM workspace (not vendored into consuming projects; built by GitHub Actions on `v*` tags)
│   ├── Package.swift          # Products: `harness`, `harness-ios`, `harness-web`, `harness-android`
│   ├── Sources/               # HarnessCore, HarnessCLI, IOSKit (SwiftSyntax), HarnessIOSCLI, StackGuardsKit, HarnessWebCLI, HarnessAndroidCLI
│   └── Tests/                 # Swift Testing suites (`swift test`)
├── core/
│   ├── AGENTS.md              # Universal coding-agent instructions (synced to project root)
│   ├── CLAUDE.md              # @AGENTS.md (synced to project root)
│   ├── docs/
│   │   ├── AUTOMATION.md      # Universal Designer / Planner / Executor / Tester / Reviewer / Spec Arbiter rules
│   │   ├── DOC-FORMAT.md      # Spec and Markdown documentation conventions
│   │   ├── TASK-FORMAT.md     # Task file format and Verification types
│   │   └── QA-FORMAT.md       # Manual QA file format and fix-round rules
│   ├── skills/
│   │   └── harness-designer/  # Bundled core skill synced to .agents/skills/harness-designer/SKILL.md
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
    │   ├── rules.md           # Reusable Swift 6 & SwiftUI rules (SW1–SW12)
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
- **One manifest (`harness.json`) drives everything:** `.harness/bin/harness sync` merges `stacks/<name>/stack.json` defaults with the project's `harness.json` and generates all tool-specific config files automatically:
  - `AGENTS.md` and `CLAUDE.md`
  - `.claude/settings.json`, `.claude/automation-settings.json`, and `.claude/spec-editor-settings.json`
  - `.mcp.json` (Claude Code), `opencode.json` (OpenCode), `.agents/plugins/harness-<slug>/{plugin.json,mcp_config.json}` (per-project namespaced Antigravity workspace plugin using portable `${PLUGIN_ROOT}` paths), `.codex/config.toml` (Codex), and `.gemini/settings.json` (Gemini CLI) — including the built-in `harness` Designer <-> Planner MCP server and configured stack/project MCPs, respecting `disabledMcpServers`
  - `.opencode/agents/executor.md` and `.opencode/agents/tester.md`
  - Thin executable wrappers in `scripts/{run-plan.sh,check.sh,follow-log.sh,clean-run.sh,update-harness.sh}`
  - Bundled core skill `.agents/skills/harness-designer/SKILL.md`, `.claude/skills -> ../.agents/skills` symlink, and any `bundled` stack skills

`scripts/check.sh` runs `.harness/bin/harness sync --check` on every check so generated configs can never silently drift out of sync with `harness.json` or `.harness/`, and warns if `.harness/` has unexported local edits or was vendored from a local checkout.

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
.harness/bin/harness doctor
scripts/check.sh
```

### Option B: Project already in progress

`init.sh` is **non-destructive**: it never overwrites existing `harness.json`, `scripts/build.sh`, `scripts/test.sh`, `scripts/automation.env`, `planning/QUESTIONS.md`, or `docs/*-rules.md`.

1. From your project root, run `~/dev/agent-harness/bin/init.sh --stack <stack|none>`.
2. If your repo already has an `AGENTS.md` or `CLAUDE.md` with project-specific instructions, `init.sh` migrates them automatically into `docs/*-rules.md` before `harness sync` writes the universal `AGENTS.md` and `CLAUDE.md`.
3. Merge your existing build/lint/test commands into `scripts/build.sh` and `scripts/test.sh`.
4. Run `scripts/update-harness.sh`, `.harness/bin/harness doctor`, and `scripts/check.sh`.
5. You do **not** need to write specs for legacy code upfront — add specs under `docs/spec/` incrementally for new features or refactors.

### Cloning a project that uses `.harness`

A plain `git clone <project-repo-url>` is all that's needed — `.harness/` is committed directly in the repo.

---

## Day-to-day workflow inside a project

### 1. Design
Write or update the feature spec in `docs/spec/` on `main` following `.harness/core/docs/DOC-FORMAT.md` (metadata block, numbered rule IDs that never change, worked examples, out of scope), then commit on `main`. Your interactive Designer chat (Antigravity, Claude, OpenCode) stays permanently on `main` and never needs to open worktree folders:

- **Bundled `harness-designer` skill + built-in `harness` MCP server:** `harness sync` installs `.agents/skills/harness-designer/SKILL.md` and wires `.harness/bin/harness mcp` automatically into `.mcp.json` (Claude Code), `opencode.json` (OpenCode), `.agents/plugins/harness-<slug>/{plugin.json,mcp_config.json}` (Antigravity, namespaced per `projectName` using portable `${PLUGIN_ROOT}` paths and explicit `--repo` pinning), `.codex/config.toml` (Codex, with `env_vars` forwarding for headless isolation), and `.gemini/settings.json` (Gemini CLI) — hard-disabled for headless automated agents and worktree slots across all runners. From your Designer chat on `main`, you can write a per-run brief (`harness_write_brief` → `planning/run/briefs/<slug>.md`), start planning (`harness_plan`), audit the generated plan and tasks (`harness_read_run`), approve execution (`harness_execute`), resolve blocking questions after committing spec updates on `main` (`harness_resolve_question`), and sync specs across active runs (`harness_sync_specs`).
- **Read-only mirror (fallback without MCP):** every active parallel run automatically mirrors its `meta.json`, `plan.md`, `questions.md`, `arbiter/`, `tasks/`, and `review.md` as plain gitignored files under `planning/run/active/<slug>/` on `main`.
- **CLI spec sync:** `scripts/run-plan.sh sync-specs [<slug>|--all]` pulls committed `docs/spec/` and `docs/design/` updates from `main` into active parallel run worktrees (never auto-commits on `main`).

### 2. Plan
```sh
scripts/run-plan.sh plan "<phase>: <specs, rule IDs, out of scope>"
# Follow live in another terminal (auto-switches as each phase/task log starts):
scripts/follow-log.sh
# Or target a specific parallel run or file (pass --verbose for full text):
scripts/follow-log.sh --run <slug>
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
For parallel runs, `scripts/run-plan.sh merge <slug>` automatically removes the run's ephemeral planning artifacts (`planning/plans/<slug>.md`, `questions/`, `feedback/`, `tasks/done/`, `reviews/`, `qa/`) in a final commit before merging into `main` (keeping 100% of the history in Git while leaving `main` spotless), archives `run.log` (retaining the last 10 in `planning/run/archive/`), and releases the slot.

For single-run mode, merge `auto/...` into `main`, archive timings, and optionally sweep historical planning files on `main`:

```sh
scripts/clean-run.sh
scripts/run-plan.sh prune [--dry-run]
```

### Parallel runs quick reference

Run multiple independent phases concurrently in reusable Git worktree slots (`../<repo>-wt/slot-1..N`, branch `auto/<slug>`) while your Designer chat stays on `main`:

```sh
scripts/run-plan.sh --run <slug> plan "<phase>"     # allocates slot, guards dirty specs, auto-copies briefs/<slug>.md
scripts/run-plan.sh --run <slug> execute            # executes tasks + review in isolated slot
scripts/follow-log.sh --run <slug>                  # live log stream for a parallel run
scripts/run-plan.sh status                          # shows slots, stages, questions, review verdicts & spec sync drift
scripts/run-plan.sh sync-specs [<slug>|--all]       # pulls committed docs/spec/ updates from main into active worktrees
scripts/run-plan.sh answer --all                    # triages parked questions across all active runs
scripts/run-plan.sh --run <slug> signoff            # review Sign-off Brief -> [a] approve or [f] feedback
scripts/run-plan.sh merge <slug>                    # auto-cleans planning artifacts, merges to main, checks & releases slot
scripts/run-plan.sh clean <slug> [--force]          # discards/releases a slot
scripts/run-plan.sh prune [--dry-run]               # sweeps historical merged planning files on main + trims archives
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

1. Edit in your standalone `agent-harness` clone and run `swift test --package-path cli`.
2. Push a version tag (`git tag vX.Y.Z && git push origin vX.Y.Z`) so GitHub Actions builds the Linux (static musl) and Windows binaries into a draft release, then run `scripts/publish-macos-release.sh vX.Y.Z` on an Apple Silicon Mac to build the macOS (`arm64`) binaries, update `SHA256SUMS.txt`, and publish the release (see [`CONTRIBUTING.md`](CONTRIBUTING.md#cutting-a-release)).
3. Test live inside a consuming project before tagging:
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
- **`skills`**: Skills enabled for this project (verified by `harness doctor`; synced automatically for `bundled` stacks).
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
