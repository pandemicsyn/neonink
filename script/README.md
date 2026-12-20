# Local development scripts

Run the commands below from the repository root. They also work from other directories when invoked by their full path. Use `script/format.sh` to apply SwiftFormat fixes.

## `script/check`

Fast incremental checks with `-warnings-as-errors` during active work.

- `script/check` inspects uncommitted changes (modified, staged and untracked) and runs matching Swift suites, Python script tests for `script/` edits, or `script/test` when shared Swift code, test helpers or package manifests change. On a clean tree it runs the `reader` smoke check. For edits limited to root Markdown, `docs/`, `demo/` or `.agents/skills/`, it runs `git diff --check HEAD` without starting Swift. Stage new files to include them in that whitespace check. Verify changed links, samples and helpers separately.
- `script/check <area>` targets one area (`reader`, `editor`, `review`, `mcp`, `stl`, `mermaid`, `search` or `library`).
- `script/check --filter REGEX` runs an incremental `swift test` with a custom filter regex.

## `script/test`

Full debug test run from a single warnings-as-errors build.

- `script/test` builds debug tests once, then runs `NeonInkAppTests` via `xcrun xctest` concurrently with `swift test` for core and Swift Testing suites.
- `script/test --serial` runs the canonical serial `swift test --skip-build` pass after building.
- `script/test --skip-build` reuses prebuilt debug test products. Only use it when your current edits are already compiled.

## `script/verify`

Explicitly runs the full app checks in order, failing fast with one build. Content-only PRs skip the Mac CI workflow. The separate site workflow still covers published docs.

1. `script/format.sh --lint`
2. `script/test --serial` (warnings-as-errors build and canonical serial Swift suite)
3. `python3 -B -m unittest discover -s script`

## `script/bench`

Runs optimized release-mode 2 MiB Markdown renderer benchmarks in a separate `.build/bench` scratch directory so debug builds stay untouched. Each invocation runs 1 warmup followed by 5 measured samples by default.

- `script/bench` runs the built-in synthetic 2 MiB workload.
- `script/bench --json` writes machine-readable results to standard output. Progress goes to standard error.
- `--runs N` sets the sample count, and `--skip-build` reuses the existing `.build/bench` test bundle.
- `--corpus [PATH]` or `NEONINK_CORPUS_DIR` adds the external synthetic two-library reader walkthrough. Omitting `PATH` uses `NEONINK_CORPUS_DIR` when set, or `Benchmarks/Generated` in an existing `test/reader-corpus` worktree. Keep synthetic fixtures out of feature branches and `main`, and never point benchmarks at a private library.

Timings cover in-process loading, rendering and programmatic scrolling. They exclude compilation, test startup and physical display frame delivery.
