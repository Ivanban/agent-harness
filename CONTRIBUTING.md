# Contributing

Contributions are welcome — especially new technology stack packs (`stacks/<name>/`), bug fixes in `cli/Sources/`, `bin/`, or `core/`, and clearer documentation.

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

## Cutting a release

Releases use a **hybrid CI + local macOS** pipeline so we get fast Apple Silicon builds without waiting on congested GitHub-hosted macOS runners or exposing a self-hosted runner on a public repository:

1. **Push a version tag** to trigger `.github/workflows/release.yml`, which builds the Linux (`x86_64`, `aarch64` static musl) and Windows (`x86_64`) binaries and uploads them to a **draft** GitHub Release:
   ```sh
   git tag vX.Y.Z
   git push origin vX.Y.Z
   ```
2. **Build macOS (`arm64`) locally and publish the release** from an Apple Silicon Mac (requires `swift` and authenticated `gh` CLI):
   ```sh
   scripts/publish-macos-release.sh vX.Y.Z
   ```
   The script checks out `vX.Y.Z` in an isolated temporary worktree (leaving your working tree untouched), runs `swift test`, stamps `Version.swift`, builds the 4 `macos-arm64` release tarballs, waits for the Linux + Windows GitHub Actions run if it is still finishing, merges a unified `SHA256SUMS.txt` across all platforms, uploads the macOS assets, and flips the draft release to published.
   - Pass `--keep-draft` to review the release in GitHub before publishing manually.
   - Pass `--skip-tests` if you already ran the full test suite on the exact tagged commit.

## License

By contributing, you agree that your contributions will be released under [The Unlicense](LICENSE) (public domain).
