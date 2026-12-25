# Web TypeScript (Next.js, React, Tailwind, Bun) stack setup

One-time developer setup for any TypeScript web project using the `web-ts` stack pack.

## 1. CLI prerequisites

Install the local tools checked by `python3 .harness/bin/doctor.py`:

- **Bun** (`curl -fsSL https://bun.sh/install | bash` — ensure `$HOME/.bun/bin` is on your `PATH`)
- **Node.js LTS** (`https://nodejs.org/` or `brew install node` — required by Next.js / Playwright tooling)
- **`jq`** (`brew install jq` on macOS, `apt install jq` on Ubuntu/Debian) for `scripts/follow-log.sh`

## 2. Wire static checks in `package.json` and `tsconfig.json`

`scripts/build.sh` runs `bun run typecheck`, `bun run lint`, and `.harness/stacks/web-ts/scripts/lint-guards.sh`. Configure these in your project:

1. **Strict TypeScript (`tsconfig.json`):**
   ```json
   {
     "compilerOptions": {
       "strict": true,
       "noUncheckedIndexedAccess": true,
       "noEmit": true
     }
   }
   ```
2. **Scripts in `package.json`:**
   ```json
   {
     "scripts": {
       "typecheck": "tsc --noEmit",
       "lint": "eslint ."
     }
   }
   ```
3. **ESLint (`eslint.config.*`):** Enable Next.js Core Web Vitals, TypeScript strict rules (disallowing `any`), and React Hooks rules. `lint-guards.sh` enforces additional static guards across production `src/` files (banning `eslint-disable`, `@ts-ignore`, `@ts-nocheck`, `dangerouslySetInnerHTML`, `console.log(` in `src/app/` and `src/components/`, and non-`NEXT_PUBLIC_` `process.env.` reads in `src/components/`).

## 3. Context7 MCP (recommended)

Context7 (`https://mcp.context7.com/mcp`) gives Planner, Executor, and Reviewer access to up-to-date Next.js, React, Tailwind CSS, Base UI, Zod, and Postgres docs so agents verify recent APIs instead of guessing.

- `python3 .harness/bin/sync.py` automatically configures Context7 in `.mcp.json`, `.claude/settings.json`, and `opencode.json`.
- To opt out in a specific project, add `"disabledMcpServers": ["context7"]` to `harness.json` and re-run `sync.py`.

## 4. Optional Playwright E2E tests (add later when ready)

`scripts/ui-test.sh` exits `0` cleanly with an informational message until Playwright is configured, so `scripts/check.sh` and review runs work out of the box before E2E tests exist.

When you are ready to add Playwright E2E tests:

1. Install Playwright and browser binaries:
   ```sh
   bun add -d @playwright/test
   bun x playwright install chromium
   ```
2. Create `playwright.config.ts` (pointing `testDir` at e.g. `./e2e` and configuring `webServer` if tests boot Next.js automatically) and place E2E specs in `e2e/*.spec.ts`.
3. Add `"e2e/**"` (or your chosen E2E directory) to `testPaths` in `harness.json` so Tester agents are allowed to edit E2E test files, then re-run `python3 .harness/bin/sync.py`.
4. `scripts/ui-test.sh` supports:
   - `scripts/ui-test.sh --build-only` (typechecks test files via `bun run typecheck` without launching browsers)
   - `scripts/ui-test.sh --only <Suite[,SuiteB]>` (runs matching Playwright spec files)
   - `scripts/ui-test.sh --changed <base>` (skips when no UI-impacting files changed since `<base>`)

## 5. External agent skills (`.agents/skills/`)

The `web-ts` stack uses external skills (not bundled in `.harness/`). Install the skills you want into `.agents/skills/<skill-name>/SKILL.md`:

- **Recommended:**
  - `web-design-guidelines` — reviewing/auditing UI, accessibility, and UX
  - `vercel-composition-patterns` — designing reusable or compound React components
- **Optional:**
  - `react-best-practices` — optimizing rendering, data fetching, or bundle size

After installing a skill into `.agents/skills/<name>/SKILL.md` (for example with `npx skills add vercel-labs/agent-skills --skill web-design-guidelines vercel-composition-patterns`), list the installed skill names under `"skills"` in `harness.json`, re-run `python3 .harness/bin/sync.py` (which maintains the `.claude/skills -> ../.agents/skills` symlink), and note when tasks should load them in `docs/web-rules.md`.

## 6. Verify your setup

```sh
python3 .harness/bin/doctor.py
scripts/check.sh
```
