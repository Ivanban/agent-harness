# iOS / SwiftUI automation addendum

Stack-specific additions to `.harness/core/docs/AUTOMATION.md` for `ios-swift` projects. Read only the section matching your role.

## Planner

- **Documentation tool:** Sosumi MCP (`mcp__sosumi`) is available to verify recent Apple APIs before writing tasks.
- **Config boundaries:** Never plan a task that changes `project.pbxproj`, `Package.swift`, entitlements, capabilities, or build settings; log those in `planning/QUESTIONS.md`.
- **Previews (SW6):** Ask for new `#Preview`s only for states that are hard to reach in the running app. Interactive behavior and navigation belong in the QA file.
- **Skills:** List `Skills:` only for unusual work (see `.harness/stacks/ios-swift/rules.md` and `docs/ios-rules.md`).

## Executor and Tester

- **Tester defect marking:** Mark failing code defects with `withKnownIssue` (unit tests) or `XCTExpectFailure` (UI tests) + the spec rule ID (never alter expected values to match buggy code).
- **Executor previews:** The Reviewer checks previews, not you. In a parallel run (`HARNESS_RUN_ID` is set, or the task ID starts with a run slug) never call `RenderPreview` or open an Xcode workspace: all runs share one Xcode, and only the Reviewer holds its lock. Otherwise render at most twice per task, and never measure pixels: if a size is still in doubt, say so under **Risks**.
- **Executor `To verify`:** Name only the `#Preview`s that show this task's change and what each must show (following any locale/text-size rules in `docs/ios-rules.md`).

## Reviewer

- **Tools:** The Xcode plugin's `RenderPreview` renders SwiftUI previews (`XcodeListWorkspaces` / `XcodeOpenWorkspace` / `XcodeCloseWorkspace` target the exact worktree project); Sosumi MCP verifies doubtful Apple APIs. Never write that you cannot render previews without having called `RenderPreview`, and quote its error in **Checked** if it fails.
- **Previews (step 3):** For every `Verification: preview` task, verify the workspace identifier matches the exact project/workspace path given in the prompt (open it with `XcodeOpenWorkspace` if not already open — never render from another checkout/worktree — and close it with `XcodeCloseWorkspace` if you opened it). Call `RenderPreview` on the previews each task's handover names (in every locale required by `docs/ios-rules.md`), sequentially when passing `previewLocalizationOverride`, and compare the rendered images with its acceptance criteria, the quoted rules, and its design board. Skipping a preview without calling `RenderPreview` disqualifies `VERDICT: pass`, and so does a failed render: if a render fails, write `VERDICT: needs-developer` and quote the exact error in **Checked**.
- **UI tests (step 1):** When `scripts/ui-test.sh` ran for the review, verify its log in **Checked** alongside `scripts/check.sh`; any failure disqualifies `VERDICT: pass`.
- **Known issues (step 4):** Inspect every `withKnownIssue` / `XCTExpectFailure` added in the commit range (unit and UI tests); each one represents a code defect.
