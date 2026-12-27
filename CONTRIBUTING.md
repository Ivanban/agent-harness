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
   (cd "$tmp" && "$PWD/bin/init.sh" --stack <name> && .harness/bin/harness sync --check)
   ```

## Core changes

- Keep `cli/Sources/HarnessCore/` and `core/` strictly technology-agnostic (no stack-, framework-, or language-specific names; all stack specifics belong in `stacks/<name>/` and its companion `harness-<stack>` binary).
- Keep `cli/Sources/HarnessCore/` free of Apple-only frameworks so `harness`, `harness-web`, and `harness-android` compile cleanly on macOS, Linux (Static Linux SDK), and Windows.
- Keep `core/AGENTS.md` concise so projects stay comfortably within the 4,000-token base budget.
- Run the Swift test suite before committing:
  ```sh
  swift test --package-path cli
  ```
- Tag releases with `git tag vX.Y.Z && git push origin vX.Y.Z` to trigger `.github/workflows/release.yml` and publish cross-platform binaries.

## License

By contributing, you agree that your contributions will be released under [The Unlicense](LICENSE) (public domain).
