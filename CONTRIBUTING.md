# Contributing

Contributions are welcome — especially new technology stack packs (`stacks/<name>/`), bug fixes in `bin/` or `core/scripts/`, and clearer documentation.

## Adding a new stack pack

1. Read [`stacks/README.md`](stacks/README.md) for the `stack.json` schema and directory structure.
2. Create `stacks/<name>/` with at least:
   - `stack.json` (protected paths, denied shell commands, recommended MCP servers, skills strategy, CLI prerequisites, and default role tools)
   - `SETUP.md` (human onboarding guide)
   - `rules.md` (concise coding rules kept small enough to fit inside the 4,000-token context budget alongside `AGENTS.md` and `docs/*-rules.md`)
   - `automation.md` (optional Planner / Tester / Reviewer addendum)
   - `templates/` (starter `harness.json`, `build.sh`, `test.sh`)
3. Test your stack end to end in a temporary directory:
   ```sh
   tmp=$(mktemp -d)
   cp -R . "$tmp/.harness"
   (cd "$tmp" && .harness/bin/init.sh --stack <name> && python3 .harness/bin/sync.py --check)
   ```

## Core changes

- Keep `bin/` and `core/` strictly technology-agnostic (no stack-, framework-, or language-specific names; all stack specifics belong in `stacks/<name>/`).
- Keep `bin/*.py` on the Python 3 standard library only (zero external `pip` dependencies).
- Keep `core/AGENTS.md` concise so projects stay comfortably within the 4,000-token base budget.
- Run the harness self-check before committing:
  ```sh
  python3 tests/check-harness.py
  ```

## License

By contributing, you agree that your contributions will be released under [The Unlicense](LICENSE) (public domain).
