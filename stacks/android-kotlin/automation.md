# Android / Kotlin / Jetpack Compose automation addendum

Stack-specific additions to `.harness/core/docs/AUTOMATION.md` for `android-kotlin` projects. Read only the section matching your role.

## Planner

- **Documentation tool:** Context7 MCP (`mcp__context7`) is available to verify recent Kotlin, AndroidX, Material 3, and Jetpack Compose APIs before writing tasks.
- **Config boundaries:** Never plan a task that changes `build.gradle.kts`, `settings.gradle.kts`, `gradle/libs.versions.toml`, `gradle.properties`, `AndroidManifest.xml`, `detekt.yml`, or `.editorconfig`; log those in `planning/QUESTIONS.md`.
- **Verification types:** This stack has no headless preview renderer MCP, so do **not** use `Verification: preview`. Use `Verification: unit` for pure domain/state/ViewModel logic, `Verification: ui-test (<Suite>)` for Compose UI flows tested via Robolectric JVM (or instrumented tests), and `Verification: device` or `Verification: manual` for visual layout polish, animations, edge-to-edge/system bar behavior, and real-device hardware/OS integrations.
- **Skills:** List `Skills:` only for unusual work (see `.harness/stacks/android-kotlin/rules.md` and `docs/android-rules.md`).

## Executor and Tester

- **Tester defect marking:** Mark failing code defects with `@Ignore("KNOWN: <rule-id> — <short reason>")` (JUnit 4) or `@Disabled("KNOWN: <rule-id> — <short reason>")` (JUnit 5) + the spec rule ID — never alter expected values to match buggy code.
- **Tester UI test inspection:** For `Verification: ui-test` tasks, read Compose UI files to inspect `Modifier.testTag(...)` constants, semantic properties, and composable hierarchy so UI queries are accurate on the first pass; still derive all expected behaviors and assertions strictly from the spec.
- **Tester handover:** Include the JDK version, Gradle task, and Robolectric SDK or Android device/emulator reported by `scripts/test.sh` or `scripts/ui-test.sh`.
- **Executor `To verify`:** Leave `N/A` unless `docs/android-rules.md` configures a project visual/screenshot check; manual visual and device checks live in the plan's QA file.

## Reviewer

- **Tools:** Context7 MCP (`mcp__context7`) verifies doubtful Kotlin, AndroidX, Material 3, or Compose APIs.
- **UI tests (step 1):** When `scripts/ui-test.sh` ran for the review, verify its log in **Checked** alongside `scripts/check.sh`; any failure disqualifies `VERDICT: pass`.
- **Visual / preview checks (step 3):** Mark `N/A` unless `docs/android-rules.md` defines a project visual/screenshot verification step.
- **Known issues (step 4):** Inspect every `@Ignore("KNOWN: ...")` / `@Disabled("KNOWN: ...")` added in the commit range (unit and UI tests); each one represents a code defect.
