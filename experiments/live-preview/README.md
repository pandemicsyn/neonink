# Live Preview experiment

Run from the repository root on macOS with the project’s Swift toolchain. The launcher builds a separate Swift package under `.build/live-preview`. It runs the same TextKit 2 display code as the app, including local asset resolution and isolated Mermaid rendering. The first build resolves the repository’s pinned dependencies.

```sh
experiments/live-preview/run                 # Try the sample
experiments/live-preview/run README.md       # Edit an in-memory copy
experiments/live-preview/run --check         # Exercise TextKit and compare rendered output
experiments/live-preview/run --bench         # Compare plain and live on synthetic Markdown
```

**Edits disappear when you close the window.** In the aurora sample, click a task box, a table cell, the picture or the route diagram. Edit a stop in the diagram, then click the opening paragraph to see the new route. Switch to Source in the title bar to inspect the Markdown.

- Checkboxes toggle between `- [ ]` and `- [x]` with native undo. This experiment also accepts `- []` as shorthand for an unchecked task. Use the spaced form for compatibility with the Neon Ink reader.
- Click a cell to place the caret at its Markdown and reveal every row. Move outside the table to render it again. You can edit pipes and alignment markers without a preview refresh on each keystroke. Wrapped cells can change the height of the block. Use **Read** in the app to select individual values from a rendered table.
- An image on its own line, like `![Aurora](sky.png)`, loads from the document directory or a subdirectory. Remote images and paths outside that directory stay as source.
- A standalone Mermaid block starts with three backticks followed by `mermaid` and ends with three backticks. Source stays visible during rendering and when rendering fails. The in-memory cache limits previews to 16 items and a 64 MiB cost budget.

TextKit 2 requests display paragraphs on demand. Hidden delimiters use zero-width characters in display copies so UTF-16 offsets still match the original Markdown. Live recognizes simple headings, bullets, tasks, bold, italics, strikethrough, inline code and links. Ordinary code fences stay literal. Nested or escaped inline syntax may display imperfectly. Revealing syntax can reflow a line.

Live previews standalone GitHub-style pipe tables with an explicit header and delimiter row. Outer pipes are optional. Escape a literal pipe as `\|`. Each row needs at least one pipe. The preview respects column alignment, wraps long values and displays link labels and image descriptions as text. Clicking those cells opens their Markdown.

Malformed blocks and rows with extra cells stay as text. Live has no separate size limits for tables. The normal document limits still apply. Large tables can take longer to open or redraw after an edit.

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

Run these commands at the repository root. The first workload alternates insertions and deletions, exercising the transition between a clean file and an unsaved draft on each key. The second types 21 characters before deleting them. The third repeats that burst inside a table and measures moving the caret into and out of it. The fourth tests a single table in a note close to 2 MiB.

```sh
NEONINK_LIVE_BENCH=1 swift test -c release -Xswiftc -warnings-as-errors --filter AppEditorControllerTests.testLiveWorkspaceTypingBenchmark
NEONINK_LIVE_BENCH=burst swift test -c release --skip-build --filter AppEditorControllerTests.testLiveWorkspaceTypingBenchmark
NEONINK_LIVE_BENCH=tables swift test -c release --skip-build --filter AppEditorControllerTests.testLiveWorkspaceTypingBenchmark
NEONINK_LIVE_BENCH=scale NEONINK_LIVE_TABLE_ROWS=512 swift test -c release --skip-build --filter AppEditorControllerTests.testLiveWorkspaceTypingBenchmark
```

The first three workloads use temporary files near 50 KiB, 500 KiB and 2 MiB. The test mounts the document workspace in a 940 × 650 point panel, switches from Live to Source and checks that edits round-trip. It reports the interval from the open request through the first Live draw separately. This includes file loading, the draft check and editor setup in an already running test process.

The first three workloads measure 120 typing operations per mode across the beginning, middle and last 15% of each note. Each sample includes the AppKit edit, editor session bindings, a forced SwiftUI workspace layout and a TextKit viewport redraw into a bitmap. File open, seeking, delayed draft writes and hardware display presentation fall outside the typing measurement. The individual edit and layout percentiles describe different samples and should not be added.

The table workload replaces some prose at each position with a three-column table. It defaults to four body rows. Set `NEONINK_LIVE_TABLE_ROWS` (at least 4) or `NEONINK_LIVE_TABLE_COLUMNS` (at least 3) to change the shape. The benchmark skips note sizes that cannot fit the three tables. In Live, each file also gets 60 samples of each transition. The test moves the caret to the first data row, changes an ISO value, moves to the paragraph above the table, then enters and leaves again without editing. These measurements include the workspace layout and redraw. They exclude mouse hit testing and scrolling to the table. Add `NEONINK_LIVE_OPEN_ONLY=1` to any workload to measure opening all three notes with no intervening edits.

The `scale` workload holds the note near 2 MiB while a single table at the top grows into the surrounding prose. It numbers the later rows to avoid measuring a table of duplicate strings. The test requires a rendered first data row before every transition. It measures 40 entries, 40 returns to the paragraph above after changing a value, 40 returns without a change and 120 keystrokes in each mode. Where the table is taller than the viewport, it also measures 40 vertical scroll steps of 240 points. These are synchronous offscreen timings. They exclude the OS event queue, draft writes and display presentation.

### Local release measurements

Apple M4 Pro, macOS 27.2.1, Swift 6.4.4. Each column shows the median of five fresh test processes. The first Live draw was measured during the burst runs. Typing columns report the 95th percentile for each run before taking the median. The notes contain repeated Unicode prose, emphasis and links. They have no images or diagrams. The standalone `--check` run exercises those separately.

| File | First Live draw | Live burst | Source burst | Live alternating | Source alternating |
| --- | ---: | ---: | ---: | ---: | ---: |
| 50 KiB | 125 ms | 6.75 ms | 4.25 ms | 7.66 ms | 5.10 ms |
| 500 KiB | 158 ms | 7.18 ms | 5.01 ms | 8.27 ms | 5.79 ms |
| 2 MiB | 470 ms | 9.97 ms | 7.98 ms | 10.96 ms | 8.75 ms |

The 50 KiB note opens first and includes workspace initialization. Background load varied during the runs. The 2 MiB Live burst p95 ranged from 8.73 to 10.17 ms. One 2 MiB alternating run reached 17.13 ms at p95.

### Earlier table measurements with size limits

The same Mac ran five fresh processes per table size, rotating the order and including a prose-only run in each round. Each 2 MiB note contained three tables of the indicated height. Values are median run p95s in milliseconds.

| Body rows per table | Reveal Markdown | Type in Live | Type in Source | Render after an edit | Reuse preview |
| ---: | ---: | ---: | ---: | ---: | ---: |
| 4 | 3.67 | 5.88 | 5.59 | 5.12 | 4.05 |
| 24 | 3.89 | 5.66 | 5.57 | 9.40 | 6.29 |
| 96 | 3.96 | 5.62 | 5.64 | 11.06 | 6.02 |

Table height had little effect on typing inside a row. Restoring the grid after an edit cost more as the number of rows increased. The 96-row runs ranged from 10.89 to 11.28 ms at p95 for that transition. Narrower windows, long wrapping values and other hardware can change the result.

With `NEONINK_LIVE_OPEN_ONLY=1`, median time to the first Live draw of a 2 MiB note was 477 ms for prose alone and 482, 483 and 484 ms for the 4-, 24- and 96-row cases. These are five runs per case. The ranges overlapped, and one four-row run took 637 ms. Opening after the previous note’s editing workload showed a larger spread, from a 444 ms median for prose to 508 ms for the 96-row case. That measurement also includes switching away from the edited note.

### Uncapped tables with a full rebuild

The `scale` workload ran five times per shape in fresh release test processes on the same M4 Pro. The order varied by round. Values are median run p95s in milliseconds. Each note was close to 2 MiB. These runs rebuilt every cell after an edit and reused the whole preview when the Markdown was unchanged.

| Body rows × columns | Reveal Markdown | Type in Live | Type in Source | Scroll | Render after an edit | Reuse preview |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| 96 × 3 | 5.13 | 6.63 | 7.06 | 5.44 | 9.66 | 4.32 |
| 192 × 3 | 5.21 | 7.41 | 7.10 | 6.53 | 13.12 | 4.84 |
| 240 × 3 | 5.19 | 5.94 | 6.16 | 5.64 | 13.74 | 4.19 |
| 256 × 3 | 5.75 | 7.02 | 7.19 | 6.42 | 16.72 | 5.02 |
| 320 × 3 | 6.25 | 7.18 | 6.93 | 6.57 | 18.27 | 5.10 |
| 512 × 3 | 5.49 | 6.84 | 6.98 | 5.94 | 22.69 | 4.88 |
| 1,024 × 3 | 5.67 | 6.03 | 5.83 | 6.09 | 38.13 | 4.92 |
| 1,536 × 3 | 5.54 | 6.52 | 6.91 | 5.48 | 49.69 | 4.51 |
| 2,048 × 3 | 5.87 | 7.66 | 7.35 | 6.32 | 71.11 | 5.10 |
| 4,096 × 3 | 5.71 | 6.85 | 6.98 | 5.59 | 126.86 | 4.56 |
| 96 × 6 | 6.12 | 7.19 | 6.95 | 5.91 | 13.29 | 4.94 |
| 96 × 12 | 5.25 | 7.69 | 7.20 | 6.15 | 17.41 | 3.96 |
| 96 × 16 | 4.76 | 6.77 | 6.78 | 6.08 | 20.58 | 4.06 |

A full rebuild used about one 60 Hz frame (16.7 ms) around 256 three-column rows or 96 twelve-column rows. With three columns it approached 50 ms near 1,536 rows. The median first draw grew from 516 ms at 96 rows to 667 ms at 4,096 rows. These are reference points for this workload. Cell content, window width and the direction the caret leaves the table can all change the cost.
