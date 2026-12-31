# Local development scripts

Run the commands below from the repository root. They also work from other directories when invoked by their full path. Use `script/format.sh` to apply SwiftFormat fixes; it caches the pinned binary across worktrees in `~/Library/Caches/neonink/tools` (`~/.cache/neonink/tools` on Linux, or `NEONINK_TOOL_CACHE_DIR`), falling back to `.build/tools`.

For a focused formatting pass, run `script/format.sh --files Sources/NeonInk/AppStore.swift --lint` from the repository root. Omit `--lint` to apply fixes to the listed files. Keep the full lint pass for verification.

## Changing formatting rules

Commit `.swiftformat` rule changes separately. Apply them with `script/format.sh` in a formatting-only commit, then add that commit to `.git-blame-ignore-revs`.

## Screenshots

Open a synthetic document in Neon Ink on an unlocked Mac. Run `script/screenshot` for a silent, shadowless PNG in a private temporary directory. The command prints its path. To choose a name, pass a new PNG path outside the checkout.

```sh
script/screenshot --list
script/screenshot --window 123 /tmp/reader.png
```

If several windows are visible, choose an ID from the list. For an attached sheet, select its parent window. It shows process IDs and bounds in screen points without exposing document titles. Window capture includes attached windows by default. If a sheet is missing, bring the window forward, check the area for private content, then use `script/screenshot --area 100,100,1200,800` (x, y, width, height). This captures **everything visible** in that rectangle, including other apps. For negative coordinates use `--area=-1200,100,1000,700`.

If macOS denies capture, check Screen & System Audio Recording under System Settings → Privacy & Security for the app running the command. Inspect the PNG before publishing. Upload it to `pr-assets` and embed the image in the PR body.

## Run from source

On macOS 27 or later, open Xcode 27 or later once to finish setup. Then run these commands in Terminal.

```sh
git clone https://github.com/pandemicsyn/neonink.git
cd neonink
script/build --product NeonInk
.build/debug/NeonInk
```

For a local build, run `"/path/to/Neon Ink.app/Contents/Helpers/neonink" open ./plan.md` directly from the unpacked app. From a checkout, build with `script/build --product NeonInkCLI`. Then `.build/debug/NeonInkCLI open ./plan.md --heading "Implementation"` looks up Neon Ink through macOS. Open the matching app bundle first.

## Sharing a Mac

Use `script/build` for a warnings-as-errors build without tests. It forwards SwiftPM arguments such as `--target NeonInkKit` and `--build-tests`. Run `script/build --show-budget` to inspect the settings without compiling.

Separate worktrees start builds and tests independently, including checks run by the commit hook. Benchmarks and releases no longer reserve the Mac. Older worktrees keep their previous scheduling rules until updated.

Within a checkout, the helpers take turns using the same build products. `script/test` keeps the checkout locked from compilation through the last test, and a release keeps it locked through staging. Wait messages go to standard error. The OS releases the lock when the helper exits. Leave `.build/neonink.lock` in place.

SwiftPM chooses its own job count by default. Several fresh builds at once can drive up CPU and memory use and take longer individually. To limit one command, use `NEONINK_BUILD_JOBS=4 script/check smoke` or `script/build --jobs 4 --product NeonInk`. An explicit `--jobs` or `-j` on `script/build` overrides the environment setting. XCTest workers are configured separately.

The build and test helpers omit the per-command `CODEX_TOOL_CALL_ID` from SwiftPM's environment so repeated agent calls can reuse compiled package manifests. SwiftPM still sees the toolchain, SDK, build settings and test inputs. This caches no test results.

## `script/check`

Fast incremental checks with `-warnings-as-errors` during active work.

- `script/check` inspects uncommitted changes (modified, staged and untracked) and runs matching Swift suites, Python script tests for `script/` edits, or `script/test` when shared Swift code, test helpers or package manifests change. On a clean tree it runs `script/check smoke`. Changes to `demo/FieldNotesResources.swift` or anything in `demo/Field Notes/` run `script/test` because the app bundles Field Notes. For edits limited to root Markdown, `docs/`, other `demo/` files or `.agents/skills/`, it runs `git diff --check HEAD` without starting Swift. Stage new files to include them in that whitespace check. Verify changed links, samples and helpers separately.
- `script/check smoke` builds the app test product and checks reader freshness, save reconciliation, and Markdown and HTML review journeys. Each suite must pass at least one case. Use `script/check reader` for the broader rendering, theme and HTML checks. Keep `script/verify` for full PR verification.
- `script/check <area>` targets one area. Choose `reader`, `editor`, `review`, `inbox`, `mcp`, `stl`, `mermaid`, `search`, `library`, `research`, `imports`, `links`, `notes` or `updates`. Run `script/check --help` for descriptions.
- `script/check kit` builds and runs only the Kit test product and its dependencies. For one suite, use `script/check --test-product NeonInkKitTests --filter NativeArticleTests`. When all Swift edits are recognizable test suites in the same product, automatic checks infer this scope. SwiftPM still resolves the package dependencies in a fresh checkout.
- `script/check --filter REGEX` runs an incremental `swift test` with a custom filter regex. Focused Swift checks use the pins in `Package.resolved` and fail if the lockfile is stale. After changing package dependencies, run `script/build` to resolve them first.

To repeat an XCTest without rebuilding, run `script/check --rerun-xctest NeonInkTests.DocumentSourceTests`. Append `/testMethodName` to run one method. This uses the existing debug bundle even if sources changed. Run `script/check --filter DocumentSourceTests` first and again after edits. Use the regular filter for Swift Testing or regex matches. Full PR verification stays the same.

## Portability

`script/verify` and the pre-commit hook check SwiftPM dependencies and direct imports for Documents, Core and Kit. Run just these checks with `python3 -B -m unittest script/test_portability.py` from the repository root. These checks and the appcast tests read the package manifest once per Python run in a separate scratch directory, so they can run during an app build.

`script/check-ios-documents` is manual only. With both iOS SDKs installed, it compiles NeonInkKit and a [Documents client](ReadMarkdown.swift) for arm64 iOS 18.4 device and simulator. It does not link or run an app.

## `script/test`

Full debug test run from a single warnings-as-errors build.

- `script/test` builds debug tests once, lists XCTest methods with `swift test list --disable-swift-testing --skip-build`, then runs XCTest suites across concurrent `xcrun xctest` workers alongside a single Swift Testing pass (`swift test --skip-build --disable-xctest`). Even a one-shard bundle gets explicit XCTest selectors to avoid running Swift Testing twice. If the listing fails, contains unsupported or duplicate identifiers, or misses a bundle, the runner falls back to one standard SwiftPM pass. Each shard must execute the listed number of tests, and the Swift Testing pass must report at least one.
- `script/test --workers N` (or `NEONINK_TEST_WORKERS=N`) sets the maximum number of active XCTest workers. The default is one worker per 4 GiB of RAM, capped at six and one fewer than the logical CPU count, with a minimum of one. Elevated memory pressure limits the default to two. Each suite chooses its workers independently. The runner splits longer bundles first and can queue a short bundle as an extra job. Swift Testing runs once alongside XCTest.
- `script/test --serial` runs the canonical serial `swift test --skip-build` pass after building.
- `script/test --skip-build` reuses prebuilt debug test products. Only use it when your current edits are already compiled.

## `script/verify`

Explicitly runs the full app checks in order, failing fast with one build. On GitHub Actions, `CI` automatically runs the Linux `Format` check (skipping content-only PRs), while the macOS `Build and test` job is manual-only via `workflow_dispatch`. The separate site workflow still covers published docs.

1. `script/format.sh --lint`
2. `script/test` (warnings-as-errors build and sharded Swift suite; pass `--serial` for the serial SwiftPM pass)
3. `python3 -B -m unittest discover -s script`

Appcast tests use the app’s Sparkle signer when available. In a fresh checkout, they resolve only the Sparkle revision from `Package.resolved` under `.build/appcast-tests/`. This also works when running Python tests directly.

## Pre-commit hook (`script/setup-hooks`)

Enable the tracked Git pre-commit hook once per clone (applies to all linked worktrees):

```sh
script/setup-hooks
```

For the final commit before a PR, stage the complete change and run `NEONINK_VERIFY_COMMIT=1 git commit -m "…"` with this hook enabled. The hook runs `script/verify` once, checks for unstaged or untracked files before and after, and rejects a changed index. Look for “script/verify passed for the staged tree” before counting this as PR verification. Run verification again if the code changes. Use a normal commit for partial staging.

On commit, `.githooks/pre-commit` invokes `script/pre-commit` to inspect staged changes and run only the checks that apply:

- **Staged Swift files** (including `demo/FieldNotesResources.swift`, excluding other `demo/` files, `.build/`, `site/`, `docs/` and `.agents/skills/`): lints the exact staged contents in one SwiftFormat invocation for ordinary paths, falling back to stdin for commas or line breaks (or the whole repo when `.swiftformat` or `script/format.sh` changes), failing fast before running tests.
- **`Sources/`, `Tests/`, `demo/FieldNotesResources.swift`, `demo/Field Notes/`, `Package.swift`, `Package.resolved` or root `*.swift`**: runs `script/test` (`swift build --build-tests -Xswiftc -warnings-as-errors` plus sharded tests), and `script/test_portability.py` when `NeonInkDocuments`, `NeonInkCore` or `NeonInkKit` changes.
- **`script/` (excluding `.md`), `.githooks/`, `installer/` or manifests**: runs `python3 -B -m unittest discover -s script`.
- **Docs, `site/`, `.github/`, other `demo/` files and `.agents/skills/` only**: skips format and tests immediately.

Run `script/pre-commit --dry-run` to inspect what would run for currently staged files. Bypass once with `git commit --no-verify` or `NEONINK_SKIP_PRE_COMMIT=1`, or disable with `git config --unset core.hooksPath`.

## Reader corpus

From the repository root, generate the two synthetic libraries once and validate them before each comparison.

```sh
python3 -B script/reader_corpus.py generate
python3 -B script/reader_corpus.py validate
NEONINK_CORPUS_DIR="$PWD/.build/reader-corpus" script/check --filter CorpusWalkthroughTests
```

Harbor and Ridge contain prose, lists, tables, code, Mermaid diagrams, local PNGs, links and HTML. Harbor also has multibyte Markdown documents at 1 MiB, 1 MiB plus one byte, 2 MiB and 2 MiB plus one byte. The walkthrough checks both rendered content and the over-limit fallback.

Both generator commands accept an optional directory. Generation requires a new directory and never overwrites one. Validation checks bytes, filenames and local links, and prints a SHA-256 workload ID. Use the same ID for release comparisons. Keep the generated folder outside libraries and out of Git. Retain the included [Neon Ink License](../LICENSE) when sharing the synthetic corpus.

## `script/bench`

Run benchmarks on an idle Mac. Other worktrees can compile and test during the run, which can skew the results.

Build only the `NeonInkAppTests` product and its dependencies in release mode in `.build/bench`. Run one warmup followed by five fresh XCTest processes per workload. The default workloads measure a 2 MiB Markdown note and a document with diagrams. Add `--corpus` to measure Harbor’s dense survey and field guide too.

```sh
script/bench --corpus --output .build/baseline.json
# After switching to the release to compare, on the same Mac and display
script/bench --corpus --output .build/candidate.json --baseline .build/baseline.json
script/bench --compare .build/baseline.json .build/candidate.json
```

- `--corpus PATH` selects the synthetic corpus explicitly. Otherwise `NEONINK_CORPUS_DIR` takes precedence, followed by `.build/reader-corpus` and the older `test/reader-corpus` worktree. Use only synthetic files.
- `--runs N` changes the sample count. Use `--skip-build` only when the release tests still match the checkout. `--json` sends the report to standard output. Use a new filename with `--output` to preserve previous measurements.
- `--frame-budget-ms` sets the duration against which to count slow scroll steps. The default is 16.67 ms at 60 Hz. Use 8.33 at 120 Hz or 6.9444 at 144 Hz. Match the budget across releases and check the report for differences in hardware and build context.

**First readable content** measures loading, parsing, rendering, layout and the first offscreen draw of the actual reader. A blank viewport fails the test. **Scroll** measures 30 programmatic 240-point steps near the start, middle and end. These measure CPU work including drawing to a bitmap. They exclude hardware presentation, input latency and time spent jumping between regions.

The JSON report records the input revision, viewport in points, backing scale and frame budget. With `--corpus`, the command validates all fixture files, including local assets, and records their combined workload ID. A run stops if inputs or viewport geometry differ between samples. Both `--baseline` and `--compare` require reports with `"schema_version": 2`. Regenerate older or unversioned reports with `script/bench`. Missing, unknown or mismatched comparison metadata marks the results as incompatible. Keep reports outside the corpus. The command refuses to overwrite an existing report.

**Memory** reports process footprint, peak footprint and resident memory. WebKit helper processes run separately. **Diagram cache** measures cold WebKit rendering, in-memory hits and reopening from disk with a fresh service and isolated cache. The test verifies the cache outcomes and compares the returned images.

### Measure real mouse wheel and trackpad input

Run `demo/launch --scroll` on an idle Mac. This packages a debug demo with a temporary library. Open **Scroll Lab → Scroll Test.md**. For a wheel, try five separate notches, pause for a second, then scroll faster. For a trackpad, scroll down slowly for two seconds, pause for a second, then flick down and let the note coast. Stay away from the edges of the document. Repeat in Read and Source. Wait a second after each gesture. Quit the demo to stop recording.

The printed session directory contains `gestures.log`. Lines beginning with `[ScrollInput] {` contain JSON with the mode, maximum display refresh rate and samples. Each sample has five fields in order.

1. Milliseconds since the scroll view received the first event.
2. Momentum flag (0 for direct input, 1 for momentum).
3. Kind (0 for a scroll event, 1 for a clip origin change, 2 for a display callback).
4. Vertical input units requested or points moved, positive down. Zero for display callbacks.
5. Milliseconds from the event timestamp to the scroll view’s wheel handler (kind 0), from the oldest pending nonzero event to the observed origin change (kind 1, −1 if unmatched), or between display callbacks (kind 2).

Only the demo with this flag records timings. For events, `precise` indicates points when true and wheel units when false. The report includes the scroll view’s `linePoints` setting. Compare wheel units with observed movement separately. Clip movement can include reflow and rubber-banding. Compare direct input and momentum separately. Display callbacks are a scheduling signal and do not measure physical presentation. Keep debug and release timings separate.

### Compare scrolling against AppKit

On an unlocked, idle Mac, keep the floating test panel visible. Run the release test separately from other builds and measurements.

```sh
caffeinate -diu -t 1800 &
NEONINK_RUN_BENCHMARKS=1 NEONINK_COMPARE_SCROLL=1 \
  swift test -c release -Xswiftc -warnings-as-errors --test-product NeonInkAppTests \
  --filter ReaderPerformanceBenchmarkTests/testScrollComparison
```

The test generates a temporary note with headings and TypeScript blocks. Set `NEONINK_SCROLL_PROSE=1` to substitute prose under the same headings. It runs AppKit, Source, Live and Read, then reverses the order. AppKit is a stock TextKit 2 text view with Source typography. Live and Read include folding. The isolated views exclude the surrounding SwiftUI window, editor reading-position controller, sidebar and inspector.

Set `NEONINK_SCROLL_WINDOW=1` to mount the complete main content view in a 1480 × 900 test window instead. This uses a temporary store and library, switches between Live, Source and Read, and measures each with Research closed and open. The inspector uses local sample results without making a search. Check the reported viewport sizes because opening Research narrows the document. For a size-matched control, omit the window flag and set, for example, `NEONINK_SCROLL_VIEWPORT=942x932` to use the measured document width and height in points. The app content runs in XCTest without the packaged app’s scene lifecycle. Events go directly to the note scroll view, so the comparison still excludes gesture routing and hardware latency.

For a pointer comparison, set `NEONINK_SCROLL_POINTER=note` or `NEONINK_SCROLL_POINTER=outside`. The probe moves the test window around the stationary pointer. Leave the pointer near the display center and check for skipped measurements if the window cannot fit. The default centers the window. Compare `pointer_over_note` across runs because AppKit can update the cursor as text moves beneath it.

For cursor measurements, add `NEONINK_SCROLL_FOCUSED=1` and run with `NEONINK_SCROLL_POINTER=note` and `outside` separately. This brings the benchmark to the front and focuses the document. Avoid typing or clicking during the run. Otherwise the panel ignores mouse events, which can change cursor routing and exaggerate delays. The test checks focus and attempts to return to the previous app afterward.

Each `[NeonInkCursor]` line reports the number of cursor update events and total elapsed time dispatching them across all phases in that view. This includes AppKit event handling and excludes cursor work outside event dispatch. The comparison now polls the XCTest event queue every millisecond to avoid batching cursor events. Keep focus and polling behavior consistent when comparing results.

Each phase lasts one target refresh rate's worth of callbacks. After idle, the probe delivers precise wheel events directly to each scroll view, requesting 2,400 then 14,000 points in total. Check `travel_points` and compare the same phase and document revision across modes. In each `[NeonInkDisplay]` record, `main_cpu` measures main-thread CPU time between callbacks, including deferred work. Compare it with elapsed callback time (`host`) and display-link timestamps (`display`). A late callback alone doesn't prove a missed presentation. These events bypass hardware, event queueing and momentum. Repeat noisy runs before attributing delays to a view.

Set `NEONINK_COMPARE_SCROLL=offscreen` instead of `1` to run without showing a panel. Each `[NeonInkOffscreen]` record summarizes 144 steps, each including event delivery, a main queue turn, layout and a full viewport bitmap draw. Use these times to compare rendering work across views. A full redraw costs more than reusing pixels during normal scrolling, and this test measures no display cadence.

### Live display check

On an unlocked Mac, run this separately from the offscreen measurements. It briefly shows a non-activating panel with the generated 2 MiB survey and closes it automatically. Keep the panel visible and the display configuration unchanged.

```sh
NEONINK_RUN_BENCHMARKS=1 NEONINK_RUN_LIVE_DISPLAY=1 \
  NEONINK_CORPUS_DIR="$PWD/.build/reader-corpus" \
  swift test --jobs 4 --scratch-path .build/bench -c release -Xswiftc -warnings-as-errors \
  --test-product NeonInkAppTests \
  --filter ReaderPerformanceBenchmarkTests/testLiveDisplayCadence
```

The `[NeonInkDisplay]` JSON lines report display-link timestamps and main-thread callback intervals during idle, scrolling, fast scrolling and two jumps into unseen text. Compare p95, maximum and the count above 1.5 frame periods. These timings measure callback cadence and scheduling delays. They cannot establish when pixels reach the panel. The probe measures the visible text area once the panel opens and AppKit lays out its scrollbars. It discards the run if the panel becomes fully occluded, changes screens or changes viewport, backing scale or target refresh rate. The refresh target comes from the screen. Watch for lower observed rates on adaptive displays. Check the XCTest output for skipped measurements. No display settings are changed.

### December 2026 baseline

The release build at `db05a62` ran on an Apple M3 with 16 GiB of memory and macOS 27.3. The viewport was 780 × 700 points at 2×. The corpus ID was `a8bd3c8a6ef4679a207ccf96cc950f9edc3a6204cfa6985c0912ee8d34631219`. Each result is the median of five fresh processes after one warmup.

| Markdown input | First readable | Scroll p95 | Peak footprint |
| --- | ---: | ---: | ---: |
| 2 MiB, 2 headings | 116.0 ms | 1.72 ms | 64.0 MiB |
| 2 MiB, 9,344 headings | 584.3 ms | 1.18 ms | 109.1 MiB |

All 300 offscreen scroll steps finished within 6.9444 ms. Opening the dense survey spent most of its time loading and rendering the document before the first draw.

| Mermaid input | First readable prose | Cold render | Memory hit | Disk reopen |
| --- | ---: | ---: | ---: | ---: |
| Synthetic plan, 2 diagrams | 66.9 ms | 381.0 ms | 0.098 ms | 4.413 ms |
| Harbor guide, 1 diagram | 70.4 ms | 367.3 ms | 0.051 ms | 0.455 ms |

Three separate live runs opened the same dense survey on a Mac mini with an M4 Pro, 64 GiB of memory and macOS 27.2.1. The XG32UCWMG ran at 144 Hz with a 3360 × 1890 point desktop and 2× backing scale. The reader viewport measured 1263 × 960 points inside a 1280 × 960 point panel. Each phase contributed 432 intervals across the runs. A long interval exceeded 10.42 ms (1.5 frame periods).

| Phase | Long display-link intervals | Long main-thread intervals |
| --- | ---: | ---: |
| Idle | 4 | 5 |
| Scroll | 6 | 16 |
| Fast scroll | 1 | 13 |
| Jump to 50% and 85% | 9 | 10 |

The longest display-link interval during jumps was 28.42 ms. Long intervals occurred even at idle, so these counts alone cannot identify the cause of a delay. In separate instrumented runs, the first jump spent about 17 ms preparing previously unseen glyphs and 5 ms scrolling to the new viewport. Switching to line-fragment lookup or `scrollRangeToVisible` did not reduce that first jump. Measure this case separately when evaluating changes to large-document layout.

## Welcome assets

The app bundles Night Desk, a 40-second lo-fi track generated with ElevenLabs for the After Dark study. The project owner confirmed clearance for distribution with the Mac app on December 21, 2026. The still sky and ridge come from the Neon Ink site artwork.

## Empty reader performance

The reader starts in Animated mode at 55% brightness. Animated mode targets 15 fps at 1× speed, with the sky rendered into a fixed 1400 × 480 texture. Only the lights move. The reader slows them after 30 seconds, fades them from 60 to 70 seconds, then pauses the Metal view. Input in that window restores the lights over two seconds. Use Plain as the baseline for comparisons.

On December 21, 2026 an Apple M4 Pro on AC power ran the reader shader offscreen with the release compiler settings. After 20 warmup frames, 300 command buffers took a median 0.234 ms of GPU time per sky frame (95th percentile 0.365 ms). Clearing the same BGRA texture alone took 0.016 ms at the median. An 81-second fully occluded window test recorded zero draws. These measurements exclude visible window composition and do not establish battery cost.

To measure energy use, compare Plain, Still and Animated in Instruments on battery with a visible window. Record CPU, GPU, energy and wakeups through the idle fade, then repeat with the window minimized, fully covered and displaying a document. Check the animation stops in each case. Repeat on Retina and external displays and with Reduce Motion and Low Power Mode.

## Workspace performance

Run the opt-in XCTest on an idle Mac. Use the same note count, build configuration and hardware for comparisons. Start with 1,000 notes, then try 10,000. The test creates a temporary local library and a separate state directory, then removes both. Counts from 10 through 50,000 are supported.

```sh
NEONINK_BENCH_NOTES=1000 swift test -c release -Xswiftc -warnings-as-errors --filter WorkspacePerformanceTests
```

The report shows the median and all five sorted samples after one warmup in the same process. Check the counts and compare repeated runs before attributing a change to the code. The test checks correctness without enforcing machine-specific timing thresholds.

- `quickOpenQueryMs` measures a broad query in the search engine. It excludes view updates and cursor movement.
- `rescanMs` measures the editor’s autosave reconciliation through `reconcileEditorSave` after atomically replacing one existing note. On a local volume, expect one file visit per sample. The watcher is installed with live event delivery disabled to isolate the request. `fileVisits` counts scanner callbacks before opening local documents, separate from content hashing.
- `applySnapshotMs` measures the elapsed time to apply that update to the app store, including review reconciliation. The test waits for search indexing and flushes pending state writes between samples. This metric includes suspension time and cannot by itself establish main-thread latency.
- `findQueryMs` measures matching a common word in roughly 2 MiB of source through publication of all matches. Compare with `findReturnMs`, the synchronous call time. If results arrive later, the test checks for completion at millisecond intervals.
- `findNextHighlightsMs` measures the reader coordinator update in a 780 × 700 point viewport after advancing one result, excluding scrolling and display presentation.

### Library updates and relaunch

Run the [library benchmarks](../Tests/NeonInkAppTests/LibraryPerformanceTests.swift) separately on an idle Mac. Each test removes its temporary notes and private profiles. Fixture creation and external edits are outside the timers.

```sh
NEONINK_LIBRARY_BENCH_NOTES=1000 swift test -c release -Xswiftc -warnings-as-errors --test-product NeonInkAppTests --filter LibraryPerformanceTests
```

Use 120, 1,000, 10,000 or 50,000 notes per library. Set `NEONINK_LIBRARY_BENCH_LIBRARIES=10` for ten libraries (50,000 notes total maximum). The report gives medians and samples in run order after one warmup. Set `NEONINK_LIBRARY_BENCH_SAMPLES` to 1–9 to override the default of five.

- For 1, 2, 20, 21 and 100 replacements, compare scanner visits and hashes, publication including review and the explicit save. Index completion is measured from the start of publication. `indexWaitMs` is the remaining wait after publication returns. Every batch checks all indexed revisions. Compare index reads and hashes with the number of metadata rows visited. The Inbox counters report the last operation before the sample ends.
- Collection timings separate the tagged text query, a repeat using cached membership, filtering and an unread-only collection. The first query displaces the cached answer without clearing SQLite pages. Read timings cover opening through automatic read tracking, manual reads on loaded notes, position saves and direct Inbox writes with and without source, including eviction. The position test measures enqueue and commit separately, then checks the saved anchor through a second connection.
- Launch times start at app store creation for each fresh profile, unchanged reopen and reopen after two edits. The rendered note and search milestones are cumulative and measured in-process. They exclude window presentation.

### Choosing between targeted indexing and a full sync

The [index strategy benchmark](../Tests/NeonInkAppTests/IndexStrategyPerformanceTests.swift) compares the same proportion of edits under both strategies. It changes the files before each sample, alternates run order, checks the number of metadata rows visited and compares every indexed revision to the scanner. Timings cover the index call and exclude fixture setup, edits, scanning and validation. A full sync can reuse matching records, so it does less work than an explicit rebuild.

```sh
NEONINK_INDEX_BENCH_NOTES=1000 swift test -c release -Xswiftc -warnings-as-errors --test-product NeonInkAppTests --filter IndexStrategyPerformanceTests
```

The default inputs are `snapshot` (a fresh, complete scan) and `disk` (no scanner snapshot). On a local APFS volume, add `NEONINK_INDEX_BENCH_INPUTS=snapshot,replacement,disk` to measure the common case where the scanner verified just the changed paths. This `replacement` input can supply revisions, but a full sync still has to discover membership on disk. If the scanner needs full discovery, the benchmark stops to keep the samples distinct. Reduce the batch size or run on a volume that supports targeted scans.

Choose 120 through 50,000 notes. The default run measures 1%, 5%, 10%, 25%, 50%, 75% and 100% changed, with one warmup and three measured samples for each combination. Set `NEONINK_INDEX_BENCH_PERCENTAGES=10,25,50` for a shorter sweep or `NEONINK_INDEX_BENCH_SAMPLES=5` for more samples. Larger runs can take several minutes.
