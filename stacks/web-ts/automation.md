# Web TypeScript automation addendum

Stack-specific additions to `.harness/core/docs/AUTOMATION.md` for `web-ts` projects. Read only the section matching your role.

## Planner

- **Documentation tool:** Context7 MCP (`mcp__context7`) is available to verify recent Next.js, React 19, Tailwind CSS, Base UI, Zod, and Postgres APIs before writing tasks.
- **Config boundaries:** Never plan a task that changes `package.json`, lockfiles (`bun.lock`, `package-lock.json`, `pnpm-lock.yaml`), `tsconfig.json`, `eslint.config.*`, `next.config.*`, `postcss.config.*`, or `components.json`; log those in `planning/QUESTIONS.md`.
- **Verification types:** This stack has no headless preview renderer MCP, so do **not** use `Verification: preview`. Use `Verification: unit` for `src/lib/`, adapters, and pure route logic, `Verification: ui-test (<Suite>)` for Playwright E2E flows (once configured), and `Verification: manual` for visual, map, and responsive polish.
- **Skills:** List `Skills:` only for specialized UI, composition, or performance work (see `.harness/stacks/web-ts/rules.md` and `docs/web-rules.md`).

## Executor and Tester

- **Tester defect marking:** Mark failing code defects with `test.failing("KNOWN: <rule-id> — <short reason>", ...)` (Bun test / Vitest) + the spec rule ID — never alter expected values to match buggy code.
- **Tester compile check:** Run `scripts/test.sh --build-only` (which typechecks test files via `tsc --noEmit` without executing assertions) for unit tests, and `scripts/ui-test.sh --build-only` for Playwright E2E tests.
- **Tester UI test inspection:** For `Verification: ui-test` tasks, read component files to inspect accessible roles, labels, and shared `data-testid` constants so Playwright selectors are accurate on the first pass; still derive all expected behaviors and assertions strictly from the spec.
- **Executor `To verify`:** Leave `N/A` unless `docs/web-rules.md` configures a project visual/screenshot check; manual visual, map, and responsive spot-checks surface in the Reviewer's Sign-off Brief (or QA file).

## Reviewer

- **Tools:** Context7 MCP (`mcp__context7`) verifies doubtful Next.js, React, Tailwind CSS, Base UI, Zod, or Postgres APIs.
- **UI tests (step 1):** When `scripts/ui-test.sh` ran for the review, verify its log in **Checked** alongside `scripts/check.sh` (note whether Playwright ran scoped, ran full, or skipped cleanly because no E2E tests or affected suites exist); any failure disqualifies `VERDICT: pass`.
- **Visual / preview checks (step 3):** Mark `N/A` unless `docs/web-rules.md` defines a project visual/screenshot verification step.
- **Known issues (step 4):** Inspect every `test.failing("KNOWN: ...")` added in the commit range (unit and E2E tests); each one represents a code defect.
