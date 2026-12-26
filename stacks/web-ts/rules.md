# Web TypeScript (Next.js, React, Tailwind, Bun) stack rules

Reusable stack rules for TypeScript web apps (Next.js App Router, React, Tailwind CSS, Bun). Read alongside `AGENTS.md` and the project's `docs/web-rules.md` on every task. On a conflict with `docs/spec/`, the spec wins: log it in `planning/QUESTIONS.md`.

## TypeScript and platform rules (beyond tooling)

- **Strict TypeScript and no escape hatches:** Keep `strict: true` and `noUncheckedIndexedAccess: true`; never use `any`, `@ts-ignore`, `@ts-nocheck`, or `eslint-disable` in production code (enforced by ESLint + `lint-guards.sh`).
- **Runtime boundary validation:** Validate every untrusted boundary (external APIs, CSV/JSON files, HTTP query/route params, LLM JSON outputs) at runtime with `zod`.
- **Offline unit tests and defect marking:** Unit tests run 100% offline with zero live network calls (`bun test` / Vitest). Mark failing code defects with `test.failing("KNOWN: <spec>/<ID> — <summary>", ...)` — never alter expected values to match buggy code.
- **Recent web APIs:** Verify recent Next.js, React 19, Tailwind v4, Base UI, and Zod APIs via Context7 MCP before writing code.

## Web and React architecture rules (WT1–WT10)

Stable IDs quoted by tasks instead of loading full skill files.

- **WT1. Server vs. Client boundary.** Default to Server Components; add `"use client"` only on interactive leaf components. Never import server-only modules (`db.ts`, `node:*`, secrets) into client components.
- **WT2. Pure domain logic outside UI and routes.** Keep parsing, formatting, date/text normalization, and business logic in pure modules under `src/lib/` (100% unit-testable offline). Keep route handlers (`route.ts`) and React components thin.
- **WT3. Focused files and composition.** One component/adapter per file; prefer explicit composition and `shadcn/ui` primitives in `src/components/ui/` over boolean-prop proliferation.
- **WT4. Design tokens only.** Style with semantic Tailwind/CSS tokens from `globals.css` — never hardcode ad-hoc hex colors or literal shadows in feature components.
- **WT5. Clean state and effect hygiene.** Compute derived values during render instead of syncing state in `useEffect`. Reserve `useEffect` for external system sync (DOM/map libraries, listeners, cancellable fetches with `AbortController`).
- **WT6. No async waterfalls and bounded payloads.** Run independent server awaits with `Promise.all`; enforce explicit query limits and appropriate `Cache-Control` headers on API routes.
- **WT7. Boundary security and SQL safety.** Parameterized queries only (never interpolate user input into SQL), escape `LIKE`/`ILIKE` wildcards, validate external `http(s)` URLs, and use `rel="noopener noreferrer"` on `target="_blank"` links.
- **WT8. Accessibility and interaction.** Semantic HTML (`<button>`, `<label>`, landmarks), `aria-label` on icon-only controls, visible `:focus-visible` ring, WCAG AA contrast, `>= 44×44px` mobile touch targets, and `prefers-reduced-motion` support.
- **WT9. Explicit failure, loading, and empty states.** Never silently swallow errors or crash on one bad record; handle loading, empty, error+retry, and broken-image states cleanly.
- **WT10. Stable E2E test selectors.** Prefer accessible roles/labels (`getByRole`, `getByLabel`) in Playwright tests; when disambiguation is needed, share `data-testid` constants between UI and tests.

## Skill index pattern

Optional project skills live in `.agents/skills/` (`.claude/skills` symlinks to it). Skills are not auto-loaded; tasks name them in `Skills:` only for specialized UI/accessibility audits (`web-design-guidelines`), reusable/compound component design (`vercel-composition-patterns`), or rendering/data-fetching/bundle optimization (`react-best-practices`), and state why. Default for web TypeScript work is `WT1`–`WT10` above.
