# Live Preview experiment

Run from the repository root on macOS with the project’s Swift toolchain. The launcher builds a separate Swift package under `.build/live-preview`. It runs the same TextKit 2 display code as the app, including local asset resolution and isolated Mermaid rendering. The first build resolves the repository’s pinned dependencies.

```sh
experiments/live-preview/run                 # Try the sample
experiments/live-preview/run README.md       # Edit an in-memory copy
experiments/live-preview/run --check         # Exercise TextKit and compare rendered output
experiments/live-preview/run --bench         # Compare plain and live on synthetic Markdown
```

**Edits disappear when you close the window.** In the aurora sample, click a task box, the picture or the route diagram. Edit a stop in the diagram, then click the opening paragraph to see the new route. Switch to Source in the title bar to inspect the Markdown.

- Checkboxes toggle between `- [ ]` and `- [x]` with native undo. This experiment also accepts `- []` as shorthand for an unchecked task. Use the spaced form for compatibility with the Neon Ink reader.
- An image on its own line, like `![Aurora](sky.png)`, loads from the document directory or a subdirectory. Remote images and paths outside that directory stay as source.
- A standalone Mermaid block starts with three backticks followed by `mermaid` and ends with three backticks. Source stays visible during rendering and when rendering fails. The in-memory cache limits previews to 16 items and a 64 MiB cost budget.

TextKit 2 requests display paragraphs on demand. Hidden delimiters use zero-width characters in display copies so UTF-16 offsets still match the original Markdown. Live recognizes simple headings, bullets, tasks, bold, italics, strikethrough, inline code and links. Ordinary code fences stay literal. Nested or escaped inline syntax may display imperfectly. Tables remain Markdown. Revealing syntax can reflow a line.

## Reading the benchmark

Both modes use the same editable text view. Plain disables the display delegate. Each file gets a warmup per mode followed by five pairs of fresh processes with alternating order. The default Python 3 runner creates temporary mixed Markdown around 50 KiB, 500 KiB and 2 MiB. To reuse the generated Neon Ink survey, pass `--bench .build/reader-corpus/Harbor/archive/2097152.md` after [generating the corpus](../../script/README.md#reader-corpus). Custom fixtures need enough content to scroll 2,400 points beyond the 85% mark.

- **open** measures file read through first nonblank offscreen draw, excluding process launch.
- **edit**, **move** and **scroll** are median run p95s in milliseconds. Each run measures 120 single-character insertions and deletions, 60 down-arrow moves and 30 scroll steps of 240 points near 0%, 50% and 85%. Seeking is excluded. Both modes edit the same source offsets.
- **firstMax** and **laterMax** are the slowest first edit and slowest subsequent edit across measured runs. **peakMiB** is median peak process footprint.

Each operation includes layout and a bitmap redraw in a 780 × 700 point panel. These numbers measure synchronous work. They exclude hardware input, display presentation, Neon Ink’s reader and its editing session services.

## In the app

On the test branch, open an editable Markdown note from Documents or Quick Open. **Live** is the default for a normal open. Click a task box to change its Markdown, or Command-click a link to follow it. Images can resolve elsewhere inside the same library. Use **⌥⌘U** to switch between Live and Source without losing undo history. **⌘F** searches the current text in either mode.

Press **⌘S** to save. Choose **Read** or press **⌘Return** for the full saved rendering, passage selection and review. Unsaved edits remain in a recovery draft. Press **⌥⌘E** in Read to edit with Live Preview. Inbox reviews, search passages, direct heading links and recovery prompts start in Read. HTML and forced source fallbacks retain their existing read-only behavior.

### Measuring the mounted workspace

Run these commands at the repository root. The first workload alternates insertions and deletions, exercising the transition between a clean file and an unsaved draft on each key. The second types 21 characters before deleting them.

```sh
NEONINK_LIVE_BENCH=1 swift test -c release -Xswiftc -warnings-as-errors --filter AppEditorControllerTests.testLiveWorkspaceTypingBenchmark
NEONINK_LIVE_BENCH=burst swift test -c release --skip-build --filter AppEditorControllerTests.testLiveWorkspaceTypingBenchmark
```

Both workloads use temporary files near 50 KiB, 500 KiB and 2 MiB. The test mounts the document workspace in a 940 × 650 point panel, switches from Live to Source and checks that edits round-trip. It reports the interval from the open request through the first Live draw separately. This includes file loading, the draft check and editor setup in an already running test process.

The typing test measures 120 operations per mode across the beginning, middle and last 15% of each note. Each sample includes the AppKit edit, editor session bindings, a forced SwiftUI workspace layout and a TextKit viewport redraw into a bitmap. File open, seeking, delayed draft writes and hardware display presentation fall outside the typing measurement. The individual edit and layout percentiles describe different samples and should not be added.

### Local release measurements

Apple M4 Pro, macOS 27.2.1, Swift 6.4.4. Each column shows the median of five fresh test processes. The first Live draw was measured during the burst runs. Typing columns report the 95th percentile for each run before taking the median. The notes contain repeated Unicode prose, emphasis and links. They have no images or diagrams. The standalone `--check` run exercises those separately.

| File | First Live draw | Live burst | Source burst | Live alternating | Source alternating |
| --- | ---: | ---: | ---: | ---: | ---: |
| 50 KiB | 125 ms | 6.75 ms | 4.25 ms | 7.66 ms | 5.10 ms |
| 500 KiB | 158 ms | 7.18 ms | 5.01 ms | 8.27 ms | 5.79 ms |
| 2 MiB | 470 ms | 9.97 ms | 7.98 ms | 10.96 ms | 8.75 ms |

The 50 KiB note opens first and includes workspace initialization. Background load varied during the runs. The 2 MiB Live burst p95 ranged from 8.73 to 10.17 ms. One 2 MiB alternating run reached 17.13 ms at p95.
