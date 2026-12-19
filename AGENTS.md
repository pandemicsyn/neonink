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
- Keep commits focused and verify with `swift build` and `swift test` before opening or updating a PR.
- Only mark items complete in [ROADMAP.md](ROADMAP.md) with verified build/test evidence.
