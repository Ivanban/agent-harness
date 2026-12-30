# iOS / SwiftUI stack setup

One-time developer setup for any iOS project using the `ios-swift` stack pack.

## 1. CLI prerequisites

Install the local tools checked by `.harness/bin/harness doctor`:

```sh
brew install swiftlint
```

Make sure Xcode is installed and selected (`xcode-select -p`) and that you have an iOS Simulator runtime matching your project's deployment target. Adjust `IOS_VERSION` / `PREFERRED` in your project's `scripts/test.sh` and the skill list in `scripts/update-skills.sh` if you target a different Xcode/iOS release.

## 2. Sosumi MCP (recommended)

Sosumi (`https://sosumi.ai/mcp`) gives Planner, Executor, and Reviewer access to current Apple SDK documentation so agents verify recent APIs instead of guessing.

- `.harness/bin/harness sync` automatically configures Sosumi in `.mcp.json`, `.claude/settings.json`, `opencode.json`, `.agents/plugins/harness-<slug>/mcp_config.json`, `.codex/config.toml`, and `.gemini/settings.json`.
- To opt out in a specific project, add `"disabledMcpServers": ["sosumi"]` to `harness.json` and re-run `.harness/bin/harness sync`.

## 3. Xcode plugin for Claude Code (required for Reviewer previews)

The automated Reviewer renders `#Preview` snapshots through Xcode's `RenderPreview` MCP tool (it never launches the app):

1. Install the plugin from your terminal:
   ```sh
   claude plugin install xcode-integration@xcode
   ```
2. Check its server name with `claude mcp list` and set `XCODE_MCP` in `scripts/automation.env` (default: `mcp__plugin_xcode-integration_xcode`).
3. In Xcode Settings, set **Allow External Agents to Use Xcode Tools** to **Always** or **While Xcode is Open**.
4. Keep Xcode open on your project whenever you run `scripts/run-plan.sh execute` or `scripts/run-plan.sh review`.

## 4. Xcode-bundled Apple skills

Apple bundles official agent skills inside `Xcode.app` (such as `swiftui-specialist` and `swiftui-whats-new-27`). Keep them synced into `.agents/skills/` (never edit them manually):

```sh
scripts/update-skills.sh
```

Re-run `scripts/update-skills.sh` after every Xcode update, review `git diff -- .agents/skills`, and commit the refresh.

To add optional Apple skills (for example `app-intents-specialist` or `swift-concurrency`):
1. Add the skill name to `skills` in `harness.json` and `SKILLS` in `scripts/update-skills.sh`.
2. Run `scripts/update-skills.sh` and `.harness/bin/harness sync`.
3. Document when tasks should reference it in your project's `docs/ios-rules.md` skill index.

## 5. Verify your setup

```sh
.harness/bin/harness doctor
scripts/check.sh
```
