# Stack packs

A stack pack under `stacks/<name>/` bundles reusable rules, tooling metadata, MCP recommendations, skills, and linter defaults for a specific technology (such as iOS/SwiftUI, Web/TypeScript, Backend Go/Python/Node, or Android/Kotlin).

Projects opt into one or more stacks via `"stacks": ["<name>"]` in `harness.json`.

## Stack pack structure

```text
stacks/<name>/
├── stack.json          # Required: machine-readable defaults, MCPs, plugins, skills, prerequisites
├── SETUP.md            # Recommended: human onboarding checklist (why each tool/MCP/skill is used)
├── rules.md            # Recommended: concise coding rules loaded on every task (keep small — 4k token budget!)
├── automation.md       # Optional: stack-specific Planner / Tester / Reviewer rules
├── skills/             # Optional: custom skills bundled inside this stack (when skills.strategy == "bundled")
├── scripts/            # Optional: reusable linter / skill-sync helpers
└── templates/          # Optional: starter harness.json, build.sh, test.sh, ui-test.sh used by bin/init.sh
```

## `stack.json` schema

```json
{
  "schemaVersion": 1,
  "name": "web-ts",
  "description": "TypeScript web frontend (React / Next.js / Vite)",
  "defaultProjectRules": "docs/web-rules.md",
  "defaultProtectedPaths": ["eslint.config.*", "tsconfig.json", "package.json"],
  "defaultAskPaths": ["package.json"],
  "defaultDeniedShellCommands": ["npm test *", "pnpm test *", "npx vitest *"],
  "reviewPreflight": "",
  "mcpServers": {
    "context7": {
      "recommended": true,
      "purpose": "Up-to-date library documentation",
      "claude": { "type": "http", "url": "https://mcp.context7.com/mcp" },
      "opencode": { "type": "remote", "url": "https://mcp.context7.com/mcp" },
      "antigravity": { "url": "https://mcp.context7.com/mcp" },
      "claudeToolPrefix": "mcp__context7",
      "roles": ["planner", "executor", "reviewer"]
    }
  },
  "agentPlugins": [],
  "skills": {
    "strategy": "bundled",
    "recommended": [
      { "name": "react-patterns", "when": "Non-trivial state, suspense, or performance work" }
    ],
    "optional": []
  },
  "prerequisites": [
    { "name": "node", "check": "command -v node", "install": "Install Node.js LTS" },
    { "name": "pnpm", "check": "command -v pnpm", "install": "corepack enable pnpm" }
  ],
  "toolVars": {
    "CONTEXT7_MCP": "mcp__context7"
  },
  "roleTools": {
    "planner": ["${CONTEXT7_MCP}"],
    "reviewer": ["${CONTEXT7_MCP}"]
  }
}
```

- **`defaultProjectRules`** *(optional)*: path of the project-rules stub created by `bin/init.sh` (defaults to `docs/project-rules.md`).
- **`toolVars`** *(optional)*: default values for `${VAR}` placeholders inside `roleTools` (overridable via environment variables or `scripts/automation.env`). Keeps `HarnessCore` / `run-plan` free of stack-specific tool prefixes.

### Skill strategies

- **`bundled`**: Place skills in `stacks/<name>/skills/<skill-name>/SKILL.md`. `harness sync` copies enabled skills into the project's `.agents/skills/` and verifies they stay in sync.
- **`script`**: Extract skills from a local SDK/tool via a stack CLI/script (for example `harness-ios update-skills` / `stacks/ios-swift/scripts/update-skills.sh` pulls Apple's skills from `Xcode.app`). `harness doctor` checks that `.agents/skills/<name>/SKILL.md` exists and prints the script command if missing.
- **`external`**: Document the install command in `SETUP.md`; `harness doctor` verifies presence in `.agents/skills/<name>/SKILL.md`.

## Included stacks and recipes

| Concern | `ios-swift` (included) | `android-kotlin` (included) | `web-ts` (included) | `backend-*` (Go / Python / Node) |
|---|---|---|---|---|
| `scripts/build.sh` | `xcodebuild` + `swiftlint.sh` | `./gradlew assembleDebug ktlintCheck detekt lintDebug` + `lint-guards.sh` | `bun run typecheck` + `bun run lint` + `lint-guards.sh` | `go build` / `ruff`+`mypy` / `cargo check` |
| `scripts/test.sh [--build-only]` | `xcodebuild test` / `build-for-testing` | `./gradlew testDebugUnitTest` / `compileDebugUnitTestKotlin` | `bun test` / `bun run typecheck` | `go test ./...` / `pytest` / `go test -c` |
| `scripts/ui-test.sh [--build-only]` | `xcodebuild test` (XCUIAutomation) | Robolectric Compose UI tests (`--instrumented` for emulator/device) | Playwright (`--build-only`, `--only`, `--changed`; no-op until configured) | N/A |
| `defaultDeniedShellCommands` | `xcodebuild *`, `swift test *` | `./gradlew *`, `gradle *`, `adb *` | `bun test *`, `npm test *`, `pnpm test *`, `npx tsc *`, `npx eslint *`, `npx vitest *`, `npx playwright *` | `go test *`, `pytest *`, `cargo test *` |
| Tester defect marker (`automation.md`) | `withKnownIssue` / `XCTExpectFailure` | `@Ignore("KNOWN: engine/R4")` / `@Disabled(...)` | `test.failing("KNOWN: engine/R4 — ...")` | `t.Skip("KNOWN: engine/R4")` / `@pytest.mark.xfail` |
| Reviewer visual check (`automation.md`) | Xcode `RenderPreview` | N/A (manual QA / optional screenshot tests) | N/A (manual QA / Playwright / optional screenshots) | N/A |
| `reviewPreflight` | `pgrep -x Xcode` | None (`""`) | None (`""`) | None (`""`) |
| Recommended MCPs (`stack.json`) | `sosumi`, Xcode plugin | `context7` | `context7` | `context7` |
| `qa.target` (`harness.json`) | `"the iPhone"` | `"the Android device / emulator"` | `"Chrome (desktop & mobile)"` | `"staging API / Postman"` |
