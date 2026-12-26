# Android, Kotlin, and Jetpack Compose stack rules

Reusable stack rules for Kotlin and Jetpack Compose Android projects. Read alongside `AGENTS.md` and the project's `docs/android-rules.md` on every task. On a conflict with `docs/spec/`, the spec wins: log it in `planning/QUESTIONS.md`.

## Kotlin and platform rules (beyond tooling)

- **Testing:** Unit tests use JUnit + Kotlin/Coroutines Test (`runTest`) under `src/test/`. Compose UI tests use Compose Test (`createComposeRule` / `createAndroidComposeRule`) on Robolectric JVM (`src/test/`) by default, or instrumented tests (`src/androidTest/`) for real OS/device behaviors. Mark code defects with `@Ignore("KNOWN: <spec>/<ID> — <summary>")` (or `@Disabled(...)` on JUnit 5), never alter expected values. Name the JDK and Robolectric/device environment reported by the test script in the handover.
- **Models and state:** Domain and UI state types are immutable (`data class`, `sealed interface`, `enum class` with `val` properties and read-only collections). Expose `StateFlow` / `Flow` publicly, never `MutableStateFlow` or mutable collections.
- **Coroutines and concurrency:** Inject `CoroutineDispatcher`s into testable logic (never hardcode `Dispatchers.IO` or `Dispatchers.Default`). Never use `GlobalScope`, and never use `runBlocking` in production code. Collect flows in UI lifecycle-safely (`collectAsStateWithLifecycle()`).
- **Recent AndroidX and Compose APIs:** Confirm recent Material 3, Navigation, and AndroidX signatures in official docs (Context7 MCP) first.
- **No lint escape hatches:** Never silence checks with `ktlint-disable`, `@Suppress`, or `@SuppressLint` in production code; fix the underlying violation instead (enforced by `lint-guards.sh`).

## Jetpack Compose rules (KC1–KC10)

Stable IDs quoted by tasks instead of loading full Compose skill files.

- **KC1. Stateless composables and state hoisting.** Separate screen routes (which bind a `ViewModel` or state holder) from stateless UI composables taking plain state values and event lambdas (`onClick`, `onValueChange`). Never pass a `ViewModel` into child composables.
- **KC2. `Modifier` convention.** Every reusable composable accepts `modifier: Modifier = Modifier` as its first optional parameter and applies it only to its root layout node.
- **KC3. Stable lazy keys.** Always supply a stable, unique `key = { ... }` (never list index) on `LazyColumn`/`LazyRow`/`LazyVerticalGrid` `items(...)`, plus `contentType` for heterogeneous lists.
- **KC4. Side-effect hygiene.** Perform no I/O, formatting, sorting, or heavy allocation directly during composition; hoist into the state/model layer or wrap pure derivations in `remember(keys)` / `derivedStateOf`. Run side effects only inside `LaunchedEffect`, `DisposableEffect`, or event-triggered coroutines.
- **KC5. String resources only.** User-facing text uses `stringResource(R.string.*)` / `pluralStringResource(...)` (never hardcoded string literals in UI). User-authored content is never localized. Add new keys to `strings.xml` first.
- **KC6. `@Preview` hygiene.** Keep `@Preview` functions `private` at the bottom of screen/component files with realistic sample data; share non-trivial fixtures in a debug preview helper (`PreviewFixtures.kt`).
- **KC7. Minimal recomposition scope.** Pass only the fields a child composable reads; defer high-frequency or ticking state reads into lambdas (`offset { ... }`, `drawBehind { ... }`) or narrow leaf composables.
- **KC8. Theme tokens only.** Use `MaterialTheme.colorScheme`, `MaterialTheme.typography`, and project theme tokens — never raw `Color(0x...)` or hardcoded `sp` font sizes in feature composables.
- **KC9. Accessibility and touch targets.** Keep interactive controls at least `48 × 48 dp` (`minimumInteractiveComponentSize` or explicit size) with meaningful `contentDescription` / semantics. Mark decorative icons and drawings with `contentDescription = null`.
- **KC10. Stable UI test tags.** Prefer semantic text and roles in Compose UI tests; when a `Modifier.testTag(...)` is needed for disambiguation, define its tag in a shared constants object used by both production UI and tests.

## Skill index pattern

Optional project skills live in `.agents/skills/` (`.claude/skills` symlinks to it). Skills are not auto-loaded; tasks name them in `Skills:` only for unusual work (custom `Layout`, complex animations, Canvas drawing, tricky Wear/Widget/Media integrations) and state why. Default for Compose is `KC1`–`KC10` above.
