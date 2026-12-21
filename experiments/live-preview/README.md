# Live Preview experiment

Run from the repository root on macOS with the project’s Swift toolchain. The launcher builds a separate Swift package under `.build/live-preview`. It uses the local NeonInkCore package for asset resolution and isolated Mermaid rendering. The first build resolves the repository’s pinned dependencies.

```sh
experiments/live-preview/run                 # Try the sample
experiments/live-preview/run README.md       # Edit an in-memory copy
experiments/live-preview/run --check         # Exercise TextKit and compare rendered output
experiments/live-preview/run --bench         # Compare plain and live on synthetic Markdown
```

**Edits disappear when you close the window.** In the aurora sample, click a task box, the picture or the route diagram. Edit a stop in the diagram, then click the opening paragraph to see the new route. Switch to Source in the title bar to inspect the Markdown.

- Checkboxes toggle between `- [ ]` and `- [x]` with native undo. This experiment also accepts `- []` as shorthand for an unchecked task. Use the spaced form for compatibility with the Neon Ink reader.
- An image on its own line, like `![Aurora](sky.png)`, loads from the document directory or a subdirectory. Remote images and paths outside that directory stay as source.
- A standalone Mermaid block starts with three backticks followed by `mermaid` and ends with three backticks. Source stays visible during rendering and when rendering fails. The application caches up to 16 images and diagrams in memory.

TextKit 2 requests display paragraphs on demand. Hidden delimiters use zero-width characters in display copies so UTF-16 offsets still match the original Markdown. The prototype recognizes simple headings, bullets, tasks, bold, italics, inline code and links. It has a small line-based parser. Nested, escaped and other fenced content can render incorrectly. Revealing syntax can reflow a line.

## Reading the benchmark

Both modes use the same editable text view. Plain disables the display delegate. Each file gets a warmup per mode followed by five pairs of fresh processes with alternating order. The default Python 3 runner creates temporary mixed Markdown around 50 KiB, 500 KiB and 2 MiB. To reuse the generated Neon Ink survey, pass `--bench .build/reader-corpus/Harbor/archive/2097152.md` after [generating the corpus](../../script/README.md#reader-corpus). Custom fixtures need enough content to scroll 2,400 points beyond the 85% mark.

- **open** measures file read through first nonblank offscreen draw, excluding process launch.
- **edit**, **move** and **scroll** are median run p95s in milliseconds. Each run measures 120 single-character insertions and deletions, 60 down-arrow moves and 30 scroll steps of 240 points near 0%, 50% and 85%. Seeking is excluded. Both modes edit the same source offsets.
- **firstMax** and **laterMax** are the slowest first edit and slowest subsequent edit across measured runs. **peakMiB** is median peak process footprint.

Each operation includes layout and a bitmap redraw in a 780 × 700 point panel. These numbers measure synchronous work. They exclude hardware input, display presentation, Neon Ink’s reader and its editing session services.

## Local results

Measured on an M4 Pro running macOS 27.2.1 and Swift 6.4.4. All timings are in milliseconds.

The built-in sample (`--check`) measures text and media separately. Across five fresh processes after warmup, the median first prose draw took 24.60 ms. Both the aurora and route were visible at 392.02 ms. With both previews visible, the median edit p95 was 2.66 ms across 120 insertions and deletions per run. The check verifies that prose edits reuse the diagram. Changing a stop and leaving the block took a median 33.14 ms to show the updated route, including the asynchronous wait.

The default `--bench` workload measures mixed Markdown without media.

| Size | Mode | Open | Edit p95 | Move p95 | Scroll p95 | Peak MiB |
| --- | --- | ---: | ---: | ---: | ---: | ---: |
| 50 KiB | Plain | 24.88 | 2.07 | 0.89 | 1.71 | 22.61 |
| 50 KiB | Live | 29.93 | 2.60 | 1.88 | 2.20 | 24.99 |
| 500 KiB | Plain | 23.52 | 1.78 | 0.70 | 1.55 | 23.97 |
| 500 KiB | Live | 30.13 | 2.23 | 1.84 | 2.23 | 26.34 |
| 2 MiB | Plain | 26.80 | 1.84 | 0.71 | 1.62 | 28.99 |
| 2 MiB | Live | 39.80 | 2.24 | 1.84 | 1.91 | 31.31 |

The largest recurring difference was the cost of moving the caret between lines. Peak edit latency varied across runs. Both modes occasionally exceeded 6.94 ms, the duration of a 144 Hz frame. This benchmark cannot show whether any particular frame missed presentation.
