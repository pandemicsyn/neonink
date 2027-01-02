# Bear import API

For the app’s import steps, see [Import notes from Bear](../guides/import-bear.md).

## Preview and commit

In `NeonInkCore`, run `BearImport.preview(source:destination:includeArchived:includeTrashed:)` off the main actor with a local export folder, single Markdown file, TextBundle or classic stored/deflated ZIP backup. Choose a **new** folder under an existing real parent outside the source. Show `notes`, `paths` and `warnings`, then rebuild the preview if either inclusion option changes. Both default to false. A single Markdown file has no access to sibling attachments, so select the export folder to include them.

Call `preview.commit()` after confirmation. It publishes the preview snapshot without merging into existing folders. A cleanup error names a hidden staging folder for manual inspection. Retry uses a fresh staging folder. Only after success should the caller register the folder privately and store `notePathsByID` in local app state. The converter creates no library, grant or review request.

## Metadata and links

The converter reads Bear’s `net.shinyfrog.bear` metadata in TextBundle `info.json`, including ISO creation and modification dates. It resolves note IDs from both Bear 3 TextBundle exports (`bear-note-unique-identifier`) and backups (`uniqueIdentifier`).

Tag conversion covers letters, numbers, spaces, hyphens, underscores and nested paths. Check tags with emoji or other symbols and indented code blocks manually. Only fenced and inline code are protected during conversion. It handles inline Markdown links, Bear open-note URLs and simple wiki links. For Markdown exports, only attachments found in inline links are copied. Review omitted files and unresolved links in the preview, especially for HTML and reference links.

## Limits

Inputs are bounded to 20,000 entries, 256 MiB total, 64 MiB per file and 4 MiB per Markdown body. ZIP64, encrypted ZIPs and linked filesystem entries are unsupported. ZIP decompression uses Apple’s system zlib on Darwin, with no bundled third-party code or additional package dependency.

The [import tests](../../Tests/NeonInkTests/BearImportTests.swift) cover backups, tag collisions, attachments and links to other notes.
