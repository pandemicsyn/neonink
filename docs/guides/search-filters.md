# Search filters

Open **Search text** (⌥⌘F) and choose a library or **All Libraries**. Try `tag:travel -tag:archived "blue hour"`. Every filter must match.

| Filter | What it finds |
| --- | --- |
| `tag:travel` | Notes tagged travel, including branches like `#travel/iceland` |
| `-tag:archived` | Notes outside that tag and its branches |
| `is:untagged` | Notes without tags |
| `has:task` | Unfinished Markdown tasks, including nested and numbered ones |
| `has:attachment` | Local file references, even when the target is missing |
| `modified:today` | Files changed today in your local time |
| `modified:yesterday` | Files changed yesterday |
| `modified:7d` | Today and the previous six days |
| `modified:2026-12-01..2026-12-26` | Dates in an inclusive range |

Type `tag:`, `has:` or `modified:` and choose a suggestion with the arrow keys and Return. A minus sign excludes matches. Quote a filter like `"has:task"` to find those exact words. You can leave either end of a date range open.

## Tags and text matches

`#travel` searches the text. Choose **Search tag travel** (Control-Return) for nested tags and tags in YAML. Use a single value or list in the `tags` property. Quote values starting with `#`. Neon Ink also reads `aliases`. Very large or malformed headers and YAML anchors can make the header appear as ordinary text.

## Why a match is missing

Text search skips files stored only in iCloud. A partially indexed file may match a date but miss a task or attachment filter. HTML has no Markdown tasks. Attachment filters recognize local file types such as PNG, PDF, STL and ZIP, and skip web links and note links.

[Find a note](find-notes.md) · [Save a Smart Collection](collections.md)
