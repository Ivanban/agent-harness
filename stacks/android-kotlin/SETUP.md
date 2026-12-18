# Android / Kotlin / Jetpack Compose stack setup

One-time developer setup for any Android project using the `android-kotlin` stack pack.

## 1. CLI prerequisites

Install the local tools checked by `python3 .harness/bin/doctor.py`:

- **JDK 17 or 21** (`java -version` — Android Studio's JBR, Eclipse Temurin, or SDKMAN)
- **Android SDK** with `ANDROID_HOME` (or `local.properties` `sdk.dir`) configured
- **`jq`** (`brew install jq` on macOS, `apt install jq` on Ubuntu/Debian) for `scripts/follow-log.sh`
- **Gradle wrapper (`./gradlew`)** committed at the repository root (executable: `chmod +x gradlew`)

## 2. Wire static checks in Gradle

`scripts/build.sh` runs `./gradlew assembleDebug ktlintCheck detekt lintDebug --console=plain` plus `.harness/stacks/android-kotlin/scripts/lint-guards.sh`. Configure these plugins in your root `build.gradle.kts` and `gradle/libs.versions.toml`:

1. **Kotlin compiler warnings as errors:**
   ```kotlin
   kotlin {
       compilerOptions {
           allWarningsAsErrors = true
       }
   }
   ```
2. **ktlint** (for example `org.jlleitschuh.gradle.ktlint` with `compose_rules` / `.editorconfig` rules).
3. **detekt** (`io.gitlab.arturbosch.detekt`) layering the harness base config with your project overlay:
   ```kotlin
   detekt {
       buildUponDefaultConfig = true
       config.setFrom(
           rootProject.file(".harness/stacks/android-kotlin/detekt-base.yml"),
           rootProject.file("detekt.yml"),
       )
   }
   ```
4. **Android Lint** in your Android modules:
   ```kotlin
   android {
       lint {
           abortOnError = true
           warningsAsErrors = true
       }
   }
   ```

## 3. Configure Compose UI tests (Robolectric JVM + optional emulator)

`scripts/ui-test.sh` runs Compose UI tests on the JVM via **Robolectric** by default (no emulator required during `execute` or `review`) and supports `--instrumented` for real emulator/device runs:

1. Enable Android resources in JVM unit tests in your Android module's `build.gradle.kts`:
   ```kotlin
   android {
       testOptions {
           unitTests {
               isIncludeAndroidResources = true
           }
       }
   }
   ```
2. Add `androidx.compose.ui:ui-test-junit4`, `androidx.compose.ui:ui-test-manifest` (`debugImplementation`), and `org.robolectric:robolectric` (`testImplementation`) to `gradle/libs.versions.toml`.
3. Name Robolectric Compose UI test suites `*UiTest` (or customize `UI_TEST_FILTER` in `scripts/ui-test.sh`) so `scripts/ui-test.sh` targets UI suites while `scripts/ui-test.sh --only <Suite>` scopes to a single suite.
4. Optional: to avoid running Robolectric UI tests twice (once in `scripts/test.sh` and once in `scripts/ui-test.sh`), exclude `*UiTest` from `scripts/test.sh` or set up a Gradle filter.
5. Optional: for instrumented runs on an emulator or USB device, boot an AVD (or connect a device with USB debugging) and run `scripts/ui-test.sh --instrumented`.

## 4. Context7 MCP (recommended)

Context7 (`https://mcp.context7.com/mcp`) gives Planner, Executor, and Reviewer access to up-to-date Kotlin, AndroidX, Material 3, and Jetpack Compose docs so agents verify recent APIs instead of guessing.

- `python3 .harness/bin/sync.py` automatically configures Context7 in `.mcp.json`, `.claude/settings.json`, and `opencode.json`.
- To opt out in a specific project, add `"disabledMcpServers": ["context7"]` to `harness.json` and re-run `sync.py`.

## 5. Optional agent skills

If you install external Android/Compose skills into `.agents/skills/<skill-name>/SKILL.md`, list their names in `skills` in `harness.json`, re-run `python3 .harness/bin/sync.py`, and document when tasks should load them in `docs/android-rules.md`.

## 6. Verify your setup

```sh
python3 .harness/bin/doctor.py
scripts/check.sh
```
