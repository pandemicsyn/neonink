# Themes

The first reader build should feel personal on the first day. Someone who likes warm paper during the day and a near-black page at night should be able to choose both once and let macOS handle the switch.

## Settings → Appearance

Offer **System**, **Light** and **Dark**. Default to System. Keep both theme rows visible in every mode so people can set up tonight’s theme during the day.

- **Light Mode** and **Dark Mode** each have a horizontally scrolling row, a **New** action and an independent **Use extended palette** switch. Mark the currently displayed row **Active**.
- Group cards by Default, Built-in and Custom. Outline the selected card in each row and add a checkmark. Give every theme a visible name and support keyboard navigation and VoiceOver.
- Each card shows a miniature Markdown page with a heading, body text, link, inline code and color swatches. Use the same colors as the reader so the card predicts what a real note will look like.
- Choosing a theme in the active row applies it immediately. Choosing one in the inactive row updates that preference without changing the current appearance. A dedicated preview can temporarily show either choice on the open note.
- Keep typeface, text size, line spacing and column width in separate reading settings. Switching palettes preserves those choices and the reader’s place.

## App icon

In **Appearance → App Icon**, choose Neon, Aurora, Ember, Porcelain or Silver. The Dock updates immediately and remembers your choice across launches, independently of the reading theme. Finder and the Dock show Neon when the app is closed.

## Proposed launch palette

| Light | Dark | Character |
| --- | --- | --- |
| Paper | Midnight | Neutral defaults with a blue accent |
| Parchment | Ember | Warm sepia and amber for long reading sessions |
| Sea Glass | Deep Water | Cool backgrounds with teal links |
| Daybreak | Neon | Bright accents by day and electric pink on near-black at night |

With the extended palette off, use a restrained accent for headings, links and quotes. With it on, allow distinct colors for heading levels, blockquotes, lists and syntax highlighting. In either mode, keep links underlined and use symbols alongside color for additions, deletions and review status.

## Make and share a theme

**New** starts from the selected palette. Editing a built-in creates a copy. Show changes live on a sample containing prose, code, a table and a review comment. Let the user preview the current document, undo changes, reset individual colors, save a named copy or cancel to restore the previous appearance. Warn about low text contrast.

Use a versioned JSON file for import and export. Include a name, light or dark appearance, base palette and named color overrides. Resolve missing colors from the base palette. Preview imports before saving, explain invalid values and offer to rename a duplicate. Reject unsupported versions without changing the active theme. Accept only data, with no scripts, remote assets or filesystem references.

## Where colors apply

The standard palette covers the window, sidebar, document list, reader, text, muted text, borders, selection, links and code backgrounds. As the editor, review tools and Mermaid support arrive, use the same palette for those surfaces. Preserve the original colors of images and authored HTML. Let users return to the default pair in one action.

See the [roadmap](../ROADMAP.md) for the first milestone and the [architecture](architecture.md) for rendering and caching.
