# Neon Ink — Agent Guidelines

## Start every session here

Read [PRODUCT.md](PRODUCT.md) before planning, implementing, reviewing or writing copy. This applies to every session, including delegated tasks and separate worktrees. Use it for the product vision, review workflow and tone. Check [ROADMAP.md](ROADMAP.md) for delivery status before describing a feature as available.

## Pull Requests, Visual Demos & Progress Blurbs

All pull requests with UI, rendering, theme, layout, or user-interaction changes **must** include screenshots and/or a short, high-quality screen recording suitable for sharing directly on **X / LinkedIn**.

Every delivered PR and milestone handoff **must** also include a short **"Tweet This Progress"** blurb ready to post to X / LinkedIn (linking the Cap demo when applicable).

### Producing Social-Ready Demos with Cap

`cap` (Cap CLI, `/Users/pandemicsyn/.cap/bin/cap`) is installed and authenticated on this machine. Pass `--json` to any `cap` command for machine-readable output:

- **Discover capture targets:** `cap targets windows --json` (or `cap targets screens --json`)
- **Capture a clean screenshot:** `cap screenshot --window <WINDOW_ID> --no-automations --path /tmp/neonink-demo.png --json` (or `--screen <ID> --area X,Y,W,H` to include attached SwiftUI sheets)
- **Record a Studio demo:**
  - Start: `cap record start --screen <ID> --area X,Y,W,H --detach --no-keyboard --no-automations --fps 60 --path /tmp/neonink-demo.cap --json` (or `--window <ID> --window-only` when no sheets are shown)
  - Drive UI actions via direct menu item clicks rather than global hotkeys so third-party macOS shortcuts (e.g. 1Password `⌘\`) are never triggered.
  - Stop: `cap record stop --id <RECORDING_ID> --json` and validate with `cap project validate <path.cap> --json`.
- **Edit for X / LinkedIn polish (`cap project edit`):**
  - Use `aspectRatio: "wide"` (16:9), a clean gradient or brand-matched Studio background, padding, squircle rounding, soft shadow, cursor hidden when scripted, trimmed dead lead-in/lead-out, and tasteful zooms (`zoomSegments`).
  - Always inspect exported frames before uploading to verify zero UI glitches or stray OS overlays.
- **Export & upload:**
  - Export: `cap export <path.cap> --output /tmp/neonink-demo.mp4 --format mp4 --resolution 1920x1080 --fps 60 --quality maximum --enhance-screen --json`
  - Upload for shareable link: `cap upload /tmp/neonink-demo.mp4 --name "<Title>" --json`

Do not commit temporary screenshots, `.cap` projects, `.mp4` videos, or synthetic benchmark fixtures into `main` or feature branches; link Cap videos and/or host PR images cleanly outside feature history.

## General Repository Conventions

- Treat user library directories as read-only unless a feature explicitly writes documents by design (never store app metadata, caches, or state inside user library folders).
- Keep commits focused and verify with `script/format.sh --lint`, `swift build` and `swift test` before opening or updating a PR. Run `script/format.sh` to fix formatting; it downloads the pinned SwiftFormat release into `.build/tools`. CI runs the same checks on every pull request, builds with `-Xswiftc -warnings-as-errors` and runs `python3 -B -m unittest discover -s script` for the release scripts. Fix warnings rather than suppressing them. Run `swift build --build-tests -Xswiftc -warnings-as-errors` to reproduce the CI build locally.
- The package uses the Swift 6 language mode. Fix concurrency diagnostics with real isolation (`@MainActor`, `Sendable`, actors) instead of `@unchecked Sendable` or `nonisolated(unsafe)`, unless the code explains why it is safe.
- Change formatting rules in `.swiftformat` in their own commit, apply them in a separate formatting-only commit and add that commit to `.git-blame-ignore-revs`.
- Only mark items complete in [ROADMAP.md](ROADMAP.md) with verified build/test evidence.
