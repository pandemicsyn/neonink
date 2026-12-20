# Neon Ink — Agent Guidelines

## Start every session here

Read [PRODUCT.md](PRODUCT.md) before planning, implementing, reviewing or writing copy. This applies to every session, including delegated tasks and separate worktrees. Use it for the product vision, review workflow and tone. Check [ROADMAP.md](ROADMAP.md) for delivery status before describing a feature as available.

## Pull requests, screenshots and progress blurbs

For UI, rendering, theme, layout or interaction changes, embed current screenshots in the PR body. Use synthetic content, check for private data and stray overlays, and verify that the images load on GitHub. Leave video production to the dedicated video agent. Do not include videos in PRs.

Every delivered PR and milestone handoff must include a short **Tweet This Progress** blurb ready for X or LinkedIn.

Use `cap targets windows --json` to find the window, then `cap screenshot --window <WINDOW_ID> --no-automations --path /tmp/neonink-demo.png --json`. For an attached sheet, use `--screen <ID> --area X,Y,W,H` instead of `--window`.

Host screenshots on the `pr-assets` branch. Keep screenshots, recordings and synthetic benchmark fixtures out of feature branches and `main`.

## General Repository Conventions

- Treat user library directories as read-only unless a feature explicitly writes documents by design (never store app metadata, caches, or state inside user library folders).
- Keep commits focused and verify with `script/format.sh --lint`, `swift build` and `swift test` before opening or updating a PR. Run `script/format.sh` to fix formatting; it downloads the pinned SwiftFormat release into `.build/tools`. CI runs the same checks on every pull request, builds with `-Xswiftc -warnings-as-errors` and runs `python3 -B -m unittest discover -s script` for the release scripts. Fix warnings rather than suppressing them. Run `swift build --build-tests -Xswiftc -warnings-as-errors` to reproduce the CI build locally.
- Use the local helpers in [script/README.md](script/README.md) during development. Run `script/check` for fast incremental checks, `script/test` for a full debug build and test pass (`--serial` for the canonical serial run), `script/verify` for the full CI-equivalent check before opening or updating a PR, and `script/bench` for isolated release-mode 2 MiB Markdown renderer benchmarks.
- The package uses the Swift 6 language mode. Fix concurrency diagnostics with real isolation (`@MainActor`, `Sendable`, actors) instead of `@unchecked Sendable` or `nonisolated(unsafe)`, unless the code explains why it is safe.
- Change formatting rules in `.swiftformat` in their own commit, apply them in a separate formatting-only commit and add that commit to `.git-blame-ignore-revs`.
- Only mark items complete in [ROADMAP.md](ROADMAP.md) with verified build/test evidence.
