# Neon Ink — Agent Guidelines

## Every session

Read [PRODUCT.md](PRODUCT.md) first, including in delegated tasks and separate worktrees. Check [ROADMAP.md](ROADMAP.md) before describing features as available. Mark items complete only with verified build and test results.

Apply [progressive disclosure](PRODUCT.md#progressive-disclosure) to UI changes. Check that actions are easy to find when needed and that controls fit in a narrow window. In the [sidebar](PRODUCT.md#sidebar-navigation), give names priority and keep them steady on hover, selection and keyboard focus.

Review changed user-facing text against [Copy and tone](PRODUCT.md#copy-and-tone), including errors, empty states, tooltips and accessibility labels. Write guides and the README for packaged Mac app users. Keep build instructions in developer docs and version history in release notes.

Protect user libraries. Only write documents when the feature requires it. Never store app metadata, caches or state there.

## Pull requests

- Aim for one PR per user-facing feature with focused commits, tests and docs.
- Before interactive UI testing or screenshots, run `caffeinate -diu -t 1800 &` to keep the display awake for 30 minutes. Renew only while actively testing. Never change system sleep settings or start an unbounded keep-awake process.
- For visual or interaction changes, use [script/screenshot](script/README.md#screenshots) with synthetic content. Check for private data and overlays, host on `pr-assets`, embed in the PR and verify the images load. Leave videos to the video agent and out of PRs. Keep captures and synthetic benchmark fixtures off feature branches and `main`.
- Include a short **Tweet This Progress** blurb in every PR and milestone handoff. Direct readers to [neonink.app](https://neonink.app/). Follow [RELEASING.md](RELEASING.md) for releases.

## Verification

Use focused checks during development. Before opening or updating a PR, choose checks from the full diff against the base and report results.

- Use `script/check smoke` for a quick reader, save and review check, `script/check <area>` or `script/check --filter 'SuiteA|SuiteB'` while editing, and `script/build --product NeonInk` for a build alone. Separate worktrees can build and test immediately. These helpers protect the build products in the current checkout. If a helper is waiting for this checkout, let it finish without starting another copy.
- When several agents share a Mac, keep static reviews build-free. Give implementation agents focused checks and run `script/verify` on the integrated change before the PR. Leave [build parallelism](script/README.md#sharing-a-mac) to SwiftPM by default. Use `script/build --show-budget` to inspect local settings. Run benchmarks on an idle Mac because other worktrees can start during measurements.
- Treat `demo/FieldNotesResources.swift` and `demo/Field Notes/` as app changes. The app bundles Field Notes.
- Only root Markdown, `docs/`, other `demo/` files or `.agents/skills/` changed? Run `git diff --check` and verify changed links, samples, skills or helpers. Build the site for published docs. Skip Swift checks.
- Tooling only? Test the affected tools.
- App, Swift package or test changes, including mixed PRs? Run `script/verify`. A successful [verification hook](script/README.md#pre-commit-hook-scriptsetup-hooks) counts for the unchanged tree.

Fix warnings. Use Swift 6 isolation. Explain why any `@unchecked Sendable` or `nonisolated(unsafe)` exception is safe. Use `script/format.sh` for formatting and follow the [formatting rules workflow](script/README.md#changing-formatting-rules) for rule changes.
