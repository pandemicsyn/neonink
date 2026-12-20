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

Runs opt-in, release-mode reader performance benchmarks in a separate `.build/bench` scratch directory so debug builds stay untouched. Each invocation runs 1 warmup followed by 5 fresh-process measured samples per workload by default. Normal `swift test` and `script/verify` runs skip benchmark tests unless `NEONINK_RUN_BENCHMARKS=1` is set.

- `script/bench` runs the built-in temporary synthetic 2 MiB Markdown workload (`first readable`, scroll hitches vs frame budget, memory footprint) and a temporary Mermaid cache lifecycle workload (prose-first open, real cold WebKit render, warm memory hit, and warm persistent disk reopen in an isolated temporary cache).
- `--corpus [PATH]` or `NEONINK_CORPUS_DIR` adds the external synthetic Harbor/Ridge corpus workloads (`Harbor/archive/2097152.md` and read-only Mermaid cache runs on Harbor's diagram documents). Omitting `PATH` uses `NEONINK_CORPUS_DIR` when set, or `Benchmarks/Generated` in an existing `test/reader-corpus` worktree. Keep synthetic fixtures out of feature branches and `main`, and never point benchmarks at a private library.
- `--runs N` sets the sample count, `--skip-build` reuses the existing `.build/bench` test bundle, and `--frame-budget-ms MS` sets the primary scroll hitch deadline (default `16.67` ms for 60 Hz; use `8.33` for 120 Hz ProMotion; both 60 Hz and 120 Hz stats are recorded in JSON).
- `--json` writes machine-readable JSON (including git, Swift, macOS, CPU, RAM and methodology metadata) to standard output while progress goes to standard error. `--output PATH` writes the same JSON report to a file.
- `--baseline PATH` compares the current run against a previously saved JSON report. `--compare BASELINE CANDIDATE` compares two saved JSON reports directly without building or running benchmarks, surfacing deltas and hardware/OS/budget mismatch warnings.

### Measurement scope and proxies

- **First readable content** measures disk load, Markdown parsing and attributed rendering, plus native AppKit `NSTextView` layout and synchronous offscreen `cacheDisplay(in:to:)` draw callbacks in a non-ordered borderless `NSWindow`. This is a native layout and display-callback proxy; it excludes app launch, WindowServer compositing, GPU scanout and physical display pixels.
- **Scroll hitches** measure 30 programmatic 240 pt viewport scroll steps across top, middle and near-end regions (non-contiguous layout plus offscreen `cacheDisplay`) against the frame budget. They exclude trackpad input latency, AppKit scroll momentum physics and physical display VSync.
- **Memory** reports in-process Darwin `task_vm_info` physical footprint (`phys_footprint`) and resident size per fresh `xctest` process. It does not include out-of-process WebKit `WebContent` or GPU helper processes during Mermaid rendering.
- **Mermaid cache behavior** exercises the real `MermaidSnapshotService`, bundled `MermaidWebViewSnapshotRenderer` and `MermaidSnapshotDiskCache` inside a temporary private directory and temporary `WKContentRuleListStore`, verifying real cold misses, warm memory hits and warm disk reopens after service invalidation without touching user caches, user settings or library directories.
