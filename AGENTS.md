# Neon Ink — Agent Guidelines

## Start every session here

Read [PRODUCT.md](PRODUCT.md) before planning, implementing, reviewing or writing copy. This applies to every session, including delegated tasks and separate worktrees. Use it for the product vision, review workflow and tone. Check [ROADMAP.md](ROADMAP.md) for delivery status before describing a feature as available.

Before finishing a feature, review all new or changed user-facing text against [Copy and tone](PRODUCT.md#copy-and-tone), including errors, empty states, tooltips and accessibility labels.

Write the README and user guides for someone using the packaged Mac app. Describe the workflow as it should read at release. Keep version history in the release notes and build instructions in developer docs. Don’t ask readers to compile the app to use a feature.

## Pull requests, screenshots and progress blurbs

Aim for one PR per user-facing feature within a milestone. Keep the implementation, tests and documentation together. Use focused checks during development and apply the verification rules below to the combined feature before opening or updating its PR.

For UI, rendering, theme, layout or interaction changes, embed current screenshots in the PR body. Use synthetic content, check for private data and stray overlays, and verify that the images load on GitHub. Leave video production to the dedicated video agent. Do not include videos in PRs.

Every delivered PR and milestone handoff must include a short **Tweet This Progress** blurb ready for X or LinkedIn.

Use the Astro landing page and Starlight docs at [neonink.app](https://neonink.app/) for readers. For release work, follow [RELEASING.md](RELEASING.md) and publish to GitHub Releases as a `1.0.0-beta.N` prerelease until the owner changes the release line.

Use `cap targets windows --json` to find the window, then `cap screenshot --window <WINDOW_ID> --no-automations --path /tmp/neonink-demo.png --json`. For an attached sheet, use `--screen <ID> --area X,Y,W,H` instead of `--window`.

Host screenshots on the `pr-assets` branch. Keep screenshots, recordings and synthetic benchmark fixtures out of feature branches and `main`.

## General Repository Conventions

- Treat user library directories as read-only unless a feature explicitly writes documents by design (never store app metadata, caches, or state inside user library folders).
- Use `script/check smoke` for a quick reader, save and review check, `script/check <area>` or `script/check --filter 'SuiteA|SuiteB'` while editing, and `script/build --product NeonInk` for a build alone. These helpers coordinate Swift work across worktrees. Direct `swift build`, `swift test` and `swift run` bypass the queue. If a helper is waiting, let it finish without starting a second copy.
- When several agents share a Mac, keep static reviews build-free. Give implementation agents focused checks and run `script/verify` on the integrated change before the PR. Keep benchmark runs separate from other heavy work.
- Keep commits focused. Choose checks from the full PR diff against the base branch. For changes confined to root Markdown, `docs/`, `demo/` or `.agents/skills/`, skip Swift formatting, builds and tests. Run `git diff --check` and verify what changed (links, sample files, skill validation or a helper run). Check the site build for published docs. Report those results in the PR.
- For app, Swift package or test changes, including mixed PRs, run `script/verify` before opening or updating the PR. It runs SwiftFormat lint, builds with warnings as errors, runs Swift tests and checks Python release scripts. Use `script/format.sh` to fix formatting. Fix warnings instead of suppressing them. For tooling-only changes, test the affected tools.
- With the tracked hook enabled and all changes staged, `NEONINK_VERIFY_COMMIT=1 git commit -m "…"` runs `script/verify` inside the hook. Count it once for that unchanged tree only after the hook reports success. See [local helpers](script/README.md) for the pre-commit hook (`script/setup-hooks`), targeted checks, full verification and renderer benchmarks.
- The package uses the Swift 6 language mode. Fix concurrency diagnostics with real isolation (`@MainActor`, `Sendable`, actors) instead of `@unchecked Sendable` or `nonisolated(unsafe)`, unless the code explains why it is safe.
- Change formatting rules in `.swiftformat` in their own commit, apply them in a separate formatting-only commit and add that commit to `.git-blame-ignore-revs`.
- Only mark items complete in [ROADMAP.md](ROADMAP.md) with verified build/test evidence.
