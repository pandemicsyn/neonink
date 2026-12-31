# Reading performance on macOS

## Editor and reader

In our [reader benchmark](library-performance-results.md#editor-and-reader), Neon Ink rendered the first screen of a 2 MiB plain Markdown note in 85 ms. The test drew into memory. It excludes app startup, opening the window and display latency.

We also measured 120 edits per run in a different 2 MiB note. In Live Preview, the 95th percentile was 9.69 ms per edit, including layout and drawing. That figure is the median of three runs.

## Original reader study

**Recommendation** — Start with selectable MarkdownKit, defer expensive previews and keep the Markdown source available at all times. The strongest evidence for that choice came from scrolling a long reference and opening a short document with two diagrams.

[Download the interactive study](reader-study.html) and open it in a browser for all seven documents, individual timings, the selection control and a rotatable STL preview. The report uses anonymized document names and contains no source documents. The parser boundary and 2 MiB tests below came later.

## What the library looks like

Across three local collections, 257 Markdown files had a median size of 6.7 KiB and a 95th percentile of 39.6 KiB. Of those, 222 fit in 20 KiB and 256 fit in 71 KiB. The largest was 425 KiB. Only three contained Mermaid. The benchmark deliberately included larger files and a diagram-heavy plan.

This suggests two priorities. Switching between short notes should feel immediate, and the occasional very long document should remain comfortable to scroll. Byte count alone is a poor predictor of how quickly a diagram-heavy note will open.

## Swift reader comparison

Each cell gives **median open time / median scroll step**, both in milliseconds. Lower is better.

| Document | KiB | MK selectable | MK raster | SwiftMarkdownView | Textual |
|---|---:|---:|---:|---:|---:|
| Short essay | 6.8 | 45.0 / 5.9 | 46.8 / 5.5 | 28.3 / 4.2 | 79.7 / 5.9 |
| Diagram plan | 16.7 | 493.9 / 3.7 | 423.6 / 4.1 | 44.5 / 4.1 | 225.0 / 11.3 |
| Technical plan | 40.2 | 83.5 / 4.2 | 81.4 / 4.0 | 85.7 / 4.8 | 432.2 / 19.5 |
| CLI reference | 45.7 | 73.2 / 4.2 | 70.2 / 4.6 | 73.3 / 4.2 | 627.7 / 38.5 |
| Mixed plan | 68.0 | 208.6 / 4.2 | 207.7 / 3.4 | 96.8 / 3.8 | 661.7 / 32.0 |
| Table study | 70.2 | 104.4 / 5.1 | 103.2 / 4.3 | 117.2 / 4.1 | 1,212.4 / 71.2 |
| Long reference | 425.0 | 382.0 / 5.3 | 377.8 / 5.8 | 523.4 / 105.3 | 6,495.8 / 250.0 |

SwiftMarkdownView opened several everyday documents quickly. MarkdownKit’s virtualized reader kept the median scroll step under 6 ms throughout this sample, even with native selection. Before committing to it, test cross-block copying, Find and VoiceOver in a real window.

### How we measured

Apple M3, 16 GB, macOS 26.7.3, Swift 6.4.4, optimized builds. Each primary configuration ran in three fresh processes per document with a short warm-up. The offscreen window measured 780 × 700 points. Open timing ran from an in-memory string to scrollable layout and a display flush request. Scroll timing used 24 programmatic offsets per run, dropping the first step near the top, middle and end. This yielded 63 ordinary steps per cell. These measurements exclude app launch and physical frame presentation.

The 84 primary runs used [MarkdownKit](https://github.com/AnYuan/MarkdownKit/tree/8f6d49f961d748b714085ccf014ef7955f88d040) in two modes, [SwiftMarkdownView](https://github.com/no-problem-dev/swift-markdown-view/tree/16c3fd6b292d4ef011f120fa55db38d2af8b9b27) and [Textual](https://github.com/gonzalezreal/textual/tree/01b51875a5406eefc95f52a058cb059e7bc94dc4) with selection enabled. Styling and wrapping differed. Nine additional Textual runs showed that removing explicit selection did little for open time. The original private corpus and benchmark harness are outside this repository.

## Why Mermaid changed the design

The diagram row measures different work. MarkdownKit waited for both snapshots, SwiftMarkdownView reserved space for live web views and Textual displayed code. In 12 follow-up runs we changed only the two fence labels to padded plain text. Selectable MarkdownKit dropped from 493.9 to 52.7 ms. Raster mode dropped from 423.6 to 55.5 ms.

A second experiment kept both diagrams intact. A custom adapter returned fixed-size placeholders and installed snapshots after layout. Seven runs per mode produced these medians.

| Mode | Scrollable text | Both images attached and layout ready |
|---|---:|---:|
| Stock | 407.9 ms | 407.9 ms |
| Deferred | 53.6 ms | 408.2 ms |
| Reopen with in-memory snapshots | 20.0 ms | 20.0 ms |

Deferring the work made text available about 354 ms earlier. A separate test scrolled to a placeholder and verified that the image appeared without changing document height or scroll offset. The prototype reserved 660 × 480 points per image. Adaptive sizing, disk caching and edits during rendering still need testing. The reopen also benefits from other warmed state.

## Large files and the parser boundary

With the tested [parser](https://github.com/AnYuan/MarkdownKit/blob/8f6d49f961d748b714085ccf014ef7955f88d040/Sources/MarkdownKit/Parsing/MarkdownParser.swift#L123-L138), exactly 1,048,576 UTF-8 bytes rendered. One byte more produced an inputTooLarge diagnostic through parseOutcome and an empty view through the default reader. Raising maximumInputBytes to 2 MiB restored both test headings.

We then repeated and varied the long reference to produce **one synthetic 2 MiB document**. All three fresh runs reached its final heading. Median layout took 1.11 s. Ordinary scroll steps measured 7.6 ms at the median and 10.0 ms at p95. Median peak process footprint was about 189 MiB. The repeated structure may favor reuse. This single test supports raising the limit with an explicit fallback. It does not establish a universal size threshold.

## Other formats

**HTML.** Two local interactive decks advanced and returned to the first slide with external fonts blocked. First load plus interaction took 158 ms, then 8–20 ms with a reused web view. This tested navigation. Network isolation and script permissions need separate tests.

**STL.** Model I/O loaded both ASCII and binary test meshes. A 97.2 KiB gutter hook with 1,988 triangles took a median 76.8 ms to produce a 512 × 512 PNG across ten processes. A loaded redraw took 2.7 ms and decoding a recently cached PNG took 2.1 ms. Across 1,800 offscreen 1024 × 1024 rotations, the median was 0.36 ms and p95 was 0.69 ms through GPU completion. The HTML report uses 36 exported angles. Live input latency, display presentation and larger meshes remain open questions.

See the [architecture](architecture.md) and [roadmap](../ROADMAP.md) for how these findings shape the first release.
