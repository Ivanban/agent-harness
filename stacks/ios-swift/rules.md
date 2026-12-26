# iOS, Swift, and SwiftUI stack rules

Reusable stack rules for Swift 6 and SwiftUI iOS projects. Read alongside `AGENTS.md` and the project's `docs/ios-rules.md` on every task. On a conflict with `docs/spec/`, the spec wins: log it in `planning/QUESTIONS.md`.

## Swift and platform rules (beyond tooling)

- **Testing:** Unit tests use Swift Testing (`import Testing`), never `XCTest` (mark code defects with `withKnownIssue` + `<spec>/<ID>`). UI tests use `XCTestCase` + `XCUIAutomation` (`XCTExpectFailure` + `<spec>/<ID>`; Xcode 27.3 `FB25692723` breaks sequential Swift Testing UI launches). Name the simulator used in the handover.
  - **Fast UI tests:** Keep `XCTestCase` classes balanced (~2–4 cohesive test methods, 1 cold launch per test) for `xcodebuild` parallel simulator clones; disable animations under `#if DEBUG` `--ui-testing`; prefer immediate-check polling over XCUI's `waitForExistence`/`waitForNonExistence` (~1s initial poll delay); avoid `.accessibilityIdentifier` on SwiftUI containers wrapping identified children; tap `Form` `Toggle`s via `toggle.switches.firstMatch`; dismiss iOS 26+ popover `confirmationDialog` Cancel by tapping outside.
- **Models:** Domain and model types are `Sendable` value types (`struct` or `enum`).
- **Synchronized folders:** When the app target uses Xcode synchronized folders, new files are picked up automatically without editing `project.pbxproj`.
- **Recent Apple APIs:** Confirm recent iOS/Apple framework signatures in official Apple docs (Sosumi MCP / Xcode docs) first.
- **Helper and extension layout** (beyond SwiftLint's `file_name` and `one_type_per_file`):
  - Single-file helper: nested `private` (`fileprivate` if `#Preview` or a file-scope extension names it).
  - Feature-shared or over length limits: nested internal in `Owner+Nested.swift` (`ListEditorView+NameSection.swift`). Cross-feature: own top-level file.
  - Top-level exceptions: `private` preview helpers at bottom of view file; types with `static` stored properties for a generic owner; `public` core module types (keep spec API names flat).
  - Explicit access levels on file-local helpers. Extensions live in the type's file or `Type+Topic.swift` (`private` single-file stays in file).

## SwiftUI rules (SW1–SW12)

Stable IDs quoted by tasks instead of loading full SwiftUI skill files.

- **SW1. Separate `View` types.** Split sections into `View` structs taking **only the fields they read** (not the parent model).
- **SW2. Unary row views.** A `ForEach`/`List` row yields one root view (no 0/2-root `if` or multi-sibling `Group`). Use stable `Identifiable` identity — never `id: \.self` on non-unique values, indices, or offsets.
- **SW3. Cheap `init`.** Store inputs only; no decoding, formatting, sorting, or allocation (prepare in the model layer).
- **SW4. No single-child `Group`.** Use `Group` only for multiple siblings or an `if/else` sharing a modifier.
- **SW5. Text is `LocalizedStringResource`.** User-facing text properties/params use `LocalizedStringResource` (never `String`); views use generated String Catalog symbols; debug/non-localized UI uses `Text(verbatim:)`; user content is never localized. Add new keys to the String Catalog first.
- **SW6. `#Preview` rules.** Place `#Preview` blocks at the bottom of each view file using shared preview support. `Owner+Nested.swift` sections have no previews (shown via owner). Add extra previews only for hard-to-reach states or a spec's Previews list. Preview helpers: `private` at bottom of view file; shared data/free functions in `Debug/PreviewSupport.swift` (split into `#if DEBUG` `Debug/PreviewSupport+<Topic>.swift` if > 400 lines); type extensions in `Debug/<Type>+Preview.swift`.
- **SW7. Nested naming.** Drop owner stem (`ListEditorView.NameSection`), unless colliding with SwiftUI (`Layout`, `Section`, `Group`, ... → `TimerRow.RowLayout`). Nested-of-nested goes in the outermost owner and keeps its name. Reference nested types unqualified inside their owner or `extension Owner` — omit redundant `Owner.` / `Self.` prefixes (enforced by `check-nested-qualification.py`).
- **SW8. Minimal observation.** Only views reading high-frequency/ticking state re-render on ticks; pass plain values to idle/finished views, pass values/closures down, read `@Environment` only where needed.
- **SW9. Typography and color.** Semantic text styles, explicit `.fontWeight(_:)`, and system semantic colors only (enforced by SwiftLint).
- **SW10. Accessibility.** Hide decorative drawing (progress fills, marks, redundant dots). Interactive elements keep 44 × 44 pt tap targets and accessibility labels.
- **SW11. Thin `body`.** Keep `var body` about view structure, not data preparation: at most 3 top-level local bindings (`let`/`var`, excluding `@Bindable var`) and no local closure/view-factory bindings (`let x = { ... }`) in `body`. Group multi-step derivations into a value struct (`let data = ...`) initialized outside `body` (enforced by `check-view-body.py`).
- **SW12. View-first type order.** Inside a `View` type, place nested types below `var body`. In any type or extension containing nested `View` types, declare `View` structs before non-`View` supporting types (`struct`, `enum`, `class`, `actor`, `ViewModifier`) (enforced by `check-view-type-order.py`).

## Skill index pattern

Skills live in `.agents/skills/` (`.claude/skills` symlinks to it), synced from Xcode via `scripts/update-skills.sh` — never edit them manually. Skills are not auto-loaded; tasks name them in `Skills:` only for unusual work (custom `Layout`, animation, non-trivial environment key, tricky `ForEach` identity) and state why. Default for SwiftUI is `SW1`–`SW12` above.
