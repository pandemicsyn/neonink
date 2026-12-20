# Accessibility, Keyboard & Display Acceptance Guide

Use this checklist to verify Neon Ink’s reader-to-Review workflow with VoiceOver, keyboard-only navigation, light and dark themes, window resizing and high-refresh-rate displays. Automated tests cover layout calculations, AppKit accessibility attributes and state transitions, but they cannot substitute for a real display, real keyboard traversal or live VoiceOver speech.

## Before you start

1. Create a temporary synthetic folder (for example `/tmp/neonink-a11y-fixture`) containing:
   - One Markdown document with multiple heading levels, prose paragraphs, a code block and a Mermaid diagram (`plans/rollout.md`).
   - A second Markdown document that links to the first (`notes/checklist.md`) so **Backlinks** has entries.
   - One self-contained HTML report (`reports/benchmark.html`) with headings, selectable prose and a simple inline script.
   - Optional: one small ASCII or binary `.stl` file (`models/bracket.stl`) for the 3D sheet checks.
2. Launch Neon Ink with an isolated state path so personal libraries and preferences stay untouched:
   ```sh
   open -n /path/to/NeonInk.app --args --state-path /tmp/neonink-a11y-state.json --add-library /tmp/neonink-a11y-fixture
   ```
3. Keep macOS **System Settings → Keyboard → Keyboard navigation** enabled when verifying Tab focus traversal.

## 1. Keyboard-only Reader → Review pass

Complete this sequence without using the trackpad or mouse:

1. **Open and navigate documents**
   - Press `⌘K` to open **Quick Open**. Type part of `rollout`, move with `↑` / `↓`, press `⏎` to open `plans/rollout.md`, and verify `Esc` closes Quick Open without changing selection.
   - Press `⇧⌘L` for **Documents**, `⇧⌘I` for **Inbox**, `⇧⌘R` for **Recently Changed** and `⌥⌘F` for **Search Libraries**. Confirm `↑` / `↓` and `⏎` navigate and open entries in each middle pane, and `Esc` clears active filter or search queries.
   - Press `⌥⌘↑` and `⌥⌘↓` to step between documents, and `⌘[` / `⌘]` to move back and forward in history.
2. **Read, search and inspect**
   - Press `⌘F` to open **Find in Document**, type a word, move matches with `⏎` and `⇧⏎` (or `⌘G` / `⇧⌘G`), toggle `Aa`, and press `Esc` to close Find.
   - Press `⌥⌘U` to toggle between rendered Markdown and source view.
   - Press `⇧⌘F` to enter **Distraction-Free Mode**, then confirm `⌥⌘O` (Inspector), `⌥⌘B` (Backlinks) and `⌥⌘R` (Review) each exit Distraction-Free Mode cleanly and show the requested pane.
3. **Annotate, compare and approve in Review**
   - Select a passage in `plans/rollout.md` (with `Shift+Arrow` in the reader) and press `⌥⌘N` (**Annotate Selection in Review**).
   - Confirm the Review composer opens **Private** by default and never shares automatically. Save a private highlight or note (`⇧⌘⏎`), then create a **Shared** comment explicitly.
   - Open an inline reply or private note edit, leave it unchanged, and press `Esc` to verify it closes. Type unsent text and press `Esc` to verify unsent text is preserved.
   - Modify `plans/rollout.md` externally on disk to create a newer revision, open **Compare** (`⇧⌘D` or the Review header button), switch between **Unified** and **Split** with the segmented control, and verify `Esc` closes the Compare sheet.
   - Approve the revision in **Review** and confirm approval stays distinct from reading and Inbox reviewed status.
4. **Diagram, HTML report and STL controls**
   - Open the Mermaid zoom window from a diagram card. Verify `+` / `-` / `0` / `1` zoom, `↑` / `↓` / `←` / `→` pan, `S` toggles source view, `F` toggles full screen and `Esc` exits full screen or closes the window.
   - Open `reports/benchmark.html`, confirm JavaScript runs when enabled in **Settings → Appearance**, toggle it off and verify the preview reloads with scripts blocked.
   - Open an `.stl` model sheet, switch between **Thumbnail** and **3D View**, verify arrow keys orbit, `+` / `-` zoom, `0` / `R` reset and `Esc` closes the sheet.

## 2. VoiceOver acceptance pass

Turn on VoiceOver (`⌘F5`) manually in the test session and confirm:

- **Sidebar & Document List**: Moving across **All Libraries**, **Search**, **Inbox**, **Recently Changed**, libraries, folders and document rows announces selection state (`selected`) and disclosure state (`Expanded` / `Collapsed`).
- **Document reader & Mermaid overlays**: Entering the reader announces `"Document reader: <filename>"` (or `"Source view: <filename>"`). When a Mermaid diagram is visible, navigate inside the reader area or open the VoiceOver Actions menu (`VO-Command-Space`) and confirm:
  - The diagram group (`"Mermaid diagram 1"`) and its `Source`/`Diagram`, `Copy`, `Zoom` (and `Retry` on failure) buttons are reachable rather than hidden behind an unlabeled `AXUnknown` element.
  - The reader text area’s custom actions include showing source, copying source and opening Zoom for visible Mermaid diagrams.
- **Mermaid zoom canvas**: Focus the zoomed diagram canvas and verify VoiceOver announces its title, `"<N>% zoom"` value, increment/decrement zoom and custom actions (Pan, Zoom, Fit, Actual size, Toggle source, Copy source), with a visible AppKit focus ring.
- **Isolated HTML report**: Focus `reports/benchmark.html` and verify VoiceOver announces `"Isolated HTML report preview: benchmark.html"` with value `"JavaScript On"` or `"JavaScript Off"`.
- **Toolbar & Review inspector**: Verify toolbar toggle buttons (Find, Source View, Outline, Backlinks, Review, Distraction-Free) announce their on/off and selected state, active outline headings announce `selected`, and Review controls clearly distinguish **Private** vs **Shared**, **Mark Read** vs **Mark Reviewed** and **Approve**.
- **Compare Changes**: Verify diff rows announce change kind, line number and text (`"Added, line 4: ..."`, `"Removed, line 4: ..."`) rather than fragmented gutter numbers.

## 3. Light, Dark and System appearance

1. Open **Settings → Appearance** (`⌘,`) and switch between **System**, **Light** and **Dark**, plus **Live Preview** on an opposite-appearance theme.
2. Confirm every surface updates immediately without stale chrome or mismatched scrollbars:
   - Main window sidebar, document list and toolbar.
   - Markdown reader (`NSScrollView` / `NSTextView` scrollbars and context menu).
   - Markdown source editor (`⌥⌘E`).
   - Isolated HTML preview container and fallback error screen.
   - Inline Mermaid cards and the Mermaid zoom window.
   - **Review** inspector, **Quick Open**, **Compare Changes** and **STL Preview** sheets.
3. On light themes (such as **Paper** and **Porcelain**), verify warning banners, `"No matches"` in Find and Review attention badges remain legible with clear contrast.

## 4. Window resizing

1. Resize the main window down to its minimum (`920×600`) with the **Review** inspector open alongside the reader:
   - Verify the toolbar collapses cleanly to compact controls without overlapping breadcrumbs or buttons.
   - Open Find (`⌘F`) and trigger the **Changed since last read** or source-fallback banner; verify text fields and buttons wrap cleanly rather than clipping.
   - Verify the reader narrows its horizontal margins gracefully without horizontal overflow, inline Mermaid headers switch to icon-only controls without truncated text, and the Review header’s **Mark Read** / **Mark Reviewed** row stays legible.
2. Resize the Mermaid zoom window down to its minimum (`480×340`) and verify all zoom, source, copy and full-screen buttons stay visible and clickable.
3. Resize the **Compare Changes** sheet across narrow and wide widths and confirm the header badges and Unified/Split segmented control wrap without crushing the title.

## 5. High-refresh-rate and 4K/HiDPI display checks

Run these checks on a 100–120 Hz or ProMotion display (including scaled 4K/HiDPI modes):

1. Open a long Markdown document with prose, code blocks, tables and multiple Mermaid diagrams.
2. Perform continuous two-finger trackpad scrolling from top to bottom and back while the **Review** inspector is open:
   - Watch for frame drops, rubber-band stutters or reading-position jumps when diagrams mount or resize above the viewport.
   - Confirm Mermaid overlays track text positions tightly without visible lag or trailing frames.
3. Open a large `.stl` mesh in **3D View**, orbit continuously and resize the sheet live; verify smooth interactive updates without blocking the main thread.
4. Drag the window between a high-refresh HiDPI display and a 60 Hz display (if attached) and verify crisp diagram/thumbnail re-rendering at the new backing scale factor.

## Automated vs. manual coverage

| Area | Automated in `AccessibilityAndKeyboardTests` | Requires real human verification |
| --- | --- | --- |
| Reader & editor `NSAppearance` (`.aqua` / `.darkAqua`) | Tested on `SelectableReaderView` and hosted `ReaderContainerView` | Visual scrollbar/context-menu check across System switching and Live Preview |
| `AXTextArea` Mermaid overlay exposure & custom actions | Tested via `accessibilityChildren()`, `accessibilityChildrenInNavigationOrder()`, `accessibilityCustomActions()` | Live VoiceOver navigation, speech phrasing and macOS AX tree inspection on a running app |
| Mermaid zoom canvas accessibility, focus ring & resizing | Tested via `NSImageView` role/label/value/increment/decrement/custom actions and `480×340` / `1040×720` resizes | Visual focus ring clarity, live trackpad pinch/pan feel and full-screen transition |
| Isolated HTML preview appearance & AX metadata | Tested via hosted `WKWebView` `appearance`, `accessibilityLabel()` and `accessibilityValue()` | Live VoiceOver reading inside WebKit DOM and passage selection in an active report |
| Keyboard commands & Review Escape dismissal | Tested via `NeonInkCommands` handlers, `EditorShortcutMatcher` non-clash and `ReviewInspectorDraftStore.dismissOnEscape` | End-to-end Tab/Shift-Tab focus order under macOS Keyboard Navigation and real keystrokes in every sheet |
| Narrow/wide layout & Compare Changes | Tested via `columnMetrics`, hosted `ReaderContainerView` (`490pt` / `1120pt`) and hosted `DocumentChangesView` (`520pt` / `960pt`) | Visual screenshot inspection for subtle clipping, truncation and light/dark contrast |
| High-refresh-rate (100–120 Hz) scrolling & 4K HiDPI scaling | Not testable headlessly | On-display scrolling smoothness, hitch measurement and cross-display scale transitions |
