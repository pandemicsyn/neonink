# Neon Ink — Agent Guidelines

## Pull Requests & Visual Evidence

All pull requests with UI, rendering, theme, layout, or user-interaction changes **must** include screenshots and/or screen recordings demonstrating the change.

`cap` (Cap CLI, `/Users/pandemicsyn/.cap/bin/cap`) is installed and ready on this machine for capturing, editing, and sharing visual evidence. Pass `--json` to any `cap` command for machine-readable output:

- **Discover capture targets:** `cap targets windows --json` (or `cap targets screens --json`)
- **Capture a window screenshot:** `cap screenshot --window <WINDOW_ID> --path /tmp/neonink-demo.png --json`
- **Record a window demo:**
  - Start: `cap record start --window <WINDOW_ID> --window-only --detach --path /tmp/neonink-demo.cap --json`
  - Stop: `cap record stop --json`
- **Inspect / edit / export a `.cap` project:** `cap project --help` and `cap export --help`
- **Upload a shareable link for a PR:** `cap upload --export /tmp/neonink-demo.cap --name "<PR title>" --json`

Do not commit temporary screenshots, `.cap` recordings, or synthetic benchmark fixtures into the repository unless explicitly requested; attach images or include `cap upload` shareable links in the PR description instead.

## General Repository Conventions

- Treat user library directories as read-only unless a feature explicitly writes documents by design (never store app metadata, caches, or state inside user library folders).
- Keep commits focused and verify with `swift build` and `swift test` before opening or updating a PR.
- Only mark items complete in [ROADMAP.md](ROADMAP.md) with verified build/test evidence.
