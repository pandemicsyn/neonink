# Author and verify an interface report

`uv run "$SKILL/scripts/audit.py" init "$RUN/source"` creates a private workspace. Its scripts declare their Python dependencies for uv. Edit `audit.json` and use only the files named by this run. Keep the sources out of personal libraries and the app repository.

## Evidence and coordinates

Save original JPEG or PNG files in `captures/`. Use lowercase slugs beginning with a letter, followed by letters, digits or hyphens, up to 63 characters. Refer to a capture by stem, such as `quick-empty`. Reserve `logo` for the bundled Neon Ink icon. Run `uv run "$SKILL/scripts/audit.py" inventory "$RUN/source"` to see dimensions and hashes. Preserve the originals. Draw annotations in the viewer.

Each `box` is `[left, top, width, height]` from the upper left of the **whole screenshot**. Use original pixels or set the screen's `basis` to the width at which you inspected it. If a 3340 × 1744 image is displayed at 670 wide, use `"basis": 670` and a height of 349.84. Coordinates are neither percentages nor screen-global positions. Use `witness` for a related box on the same screenshot. Move a pin away from text or another mark with `"pin": [x, y]`. Inspect at small widths.

## Minimal example

This is a past UX finding from a real empty profile. Replace the facts and measurements with those from the requested run. `captures/quick-empty.jpg` in this example measures 1280 × 940. The related image can have a different size.

```json
{
  "title": "Neon Ink · First launch",
  "version": "1.0.0-beta.1",
  "build": "289",
  "date": "2026-12-21",
  "environment": "Mac mini · macOS 27.2.1 · dark appearance",
  "method": "Opened the signed beta with a fresh state file. Pressed ⌘K, inspected the sheet and pressed Esc.",
  "limits": "One empty state. No folders were added. The blank area under the sheet is a capture artifact.",
  "headline": "Give the empty state a way forward.",
  "summary": "The shortcut opens a sheet that asks for a library without offering a way to add one.",
  "screens": [
    {
      "key": "quick-open",
      "group": "First launch",
      "short": "Quick Open",
      "title": "Quick Open asks for a folder it cannot add.",
      "shot": "quick-empty",
      "trial": "With zero libraries, press ⌘K. The sheet asks for a local folder. Its only other action is Close.",
      "more": [
        {"shot": "launch", "label": "Before ⌘K", "caption": "The main window offers Add Library and shows a disabled Quick Open button."}
      ],
      "findings": [
        {
          "kind": "UX",
          "level": 2,
          "title": "A detour before the first note",
          "problem": "Adding a folder requires leaving Quick Open to find Add Library behind it.",
          "change": "Offer Add Library in the empty sheet. Keep agent access off.",
          "check": "Press ⌘K on a clean profile. Choose a folder from the sheet or cancel back to the same state.",
          "box": [508, 315, 265, 84],
          "pin": [506, 326]
        }
      ]
    }
  ]
}
```

Use one screen per distinct task state. Put alternate appearances or transitions in `more`. Give an alternate its own screen when it needs independent annotations. `kind` is `Design` or `UX`. `level` is 1 for First, 2 for Next or 3 for Polish. Use plain text. Keep keys and finding order stable when revising a shared report.

## Proposals

A screen with a Design finding needs an `idea` explaining the design intent and a hand-authored `proposals/<screen-key>.svg`. Add these for UX findings when an illustration helps. Omit both for workflow-only advice. Match the actual interface's content, scale, light or dark appearance and typography. Show how the proposed control, spacing or default resolves the problem. Check every label at display size. A proposed interaction remains a hypothesis.

Use an SVG root with `xmlns="http://www.w3.org/2000/svg"` and a positive `viewBox`. Draw using groups, text, paths, basic shapes and solid hex colors. Use inline presentation attributes. No scripts, CSS, external files or embedded HTML. An `image` may use `href="@@sky@@"` for an original `art/sky.png`, `@@logo@@` for the icon, or the stem of an already declared capture. Imported evidence remains unchanged. Only the proposal may recombine sample content.

## Optional fields

- **Evidence links.** Add `sources` per screen or `references` at the top level. Both are arrays of objects with `label`, absolute HTTPS `url` and optional `note`. Prefer revision-pinned links verified against the tested source.
- **Priorities.** Add `priorities` as an ordered array of `{"title": "…", "text": "…", "refs": ["quick-open#1"]}`. Each reference uses a screen key and a one-based finding number. Without groups the report lists the highest-priority findings. `keep` and `tests` are arrays of strings. `principles` is an array of `{"title": "…", "text": "…"}`.
- **Contrast.** Optional `swatches` entries take `label`, `sample`, `foreground` and `background`. Use opaque #RRGGBB colors. The viewer calculates the sRGB contrast ratio. Supply `contrast_note` explaining how the values were measured or estimated and what still needs checking on the Mac.
- **Future work.** `plan` takes `label`, `title`, `intro`, `steps` (title/text pairs), optional `test` and optional `concepts`. A concept has a unique `key`, `title` and `idea` plus its own `proposals/<key>.svg`. Keep future work distinct from observations. Omit the section unless relevant.

See [the model](../scripts/model.py) for the exact accepted fields.

## Build and test

Use a new output directory per build. Drop either optional flag when unnecessary. `--site-url` only stages files. `--inline` takes a comma-separated selection of screen keys for an inline T3 preview.

```sh
uv run "$SKILL/scripts/audit.py" check "$RUN/source"
uv run "$SKILL/scripts/audit.py" build "$RUN/source" \
  --out "$RUN/result" --inline quick-open --site-url https://neonink.app/audit/quick-open/
```

The standalone `report.html` contains all original images. The optional `web/` directory loads them separately. The optional `inline.html` contains selected screens and their assets. In T3 use `html_preview` on this selection and `html_render` when presenting inline. Link the full file separately.

For automated interaction checks, use Node 26 and an isolated jsdom install. Reuse an existing compatible installation if available.

```sh
npm install --prefix "$RUN/qa" --ignore-scripts --no-audit --no-fund jsdom@31
NODE_PATH="$RUN/qa/node_modules" node "$SKILL/scripts/verify.cjs" "$RUN/source" "$RUN/result"
```

The checks compare original bytes, exercise navigation, pins, zoom, filters, related captures, proposals, links and print preparation. They do not certify the UI, the truth of a finding or the absence of private data. Inspect at desktop and phone widths, in both appearances. Look for overlapping markers, clipped labels, incorrect crops and misleading mockups. Verify a shared link opens the correct finding. The format is `#s/<key>/<finding>/<view>/<capture>` with 0 for actual, 1 for proposed, 2 for compare and capture 0 for the primary image. Other views use `#findings`, `#decisions`, `#method` and optionally `#plan`.
