# Writing Markdown for Neon Ink

Use this guide when writing a note for Neon Ink. Starting with 1.0 beta 23, the installed app supplies its own copy through the read-only MCP tool `get_markdown_guide` with no arguments. The matching CLI prints it offline with `neonink markdown`. Prefer the connected app’s guide if versions differ.

Write UTF-8 Markdown. Use `.md` for new notes. Neon Ink also recognizes `.markdown`, `.mdown` and `.mkd`. Keep existing paths, properties, comments and unsupported syntax intact when editing.

## Read, Live and Source

**Read** shows the rendered document. **Live** reveals Markdown around the caret. Move out of a table, diagram or media line to see its preview. **Source** shows the entire file as text. Put each media embed on its own line with blank lines around it so it works in both Read and Live.

## Video, images and attachments

Use an embed to show content in the note. Use a regular link when the reader only needs the file. These examples assume the files already exist in the same library.

```markdown
![Walkthrough](clips/demo.mp4)

![[demo.mp4|480]]

![Sunset over the ridge](photos/ridge.jpg)

![[ridge.jpg|480x320]]

[Download the field guide](files/guide.pdf)
```

- **Video.** Embed a local MP4 with image syntax or `![[demo.mp4]]`. The player starts paused. A width such as `|480` preserves the default 16 by 9 frame. Use `|320x480` for portrait footage. MOV, M4V, audio, streaming URLs and HTML video tags do not create inline players.
- **Images.** Use descriptive alt text. Markdown also accepts reference images like `![Ridge][photo]` with `[photo]: photos/ridge.jpg` on a separate line in Read. For wiki images use PNG, JPG, JPEG, HEIC, WebP, GIF, TIFF or BMP. Use `![[ridge.jpg|Sunset over the ridge]]` for a description, `|480` for width or `|480x320` for both dimensions. A description and dimensions are alternatives.
- **Other files.** Link a local model with `[Bracket](models/bracket.stl)` to open the 3D viewer. A PDF, CSV or other attachment such as `![[guide.pdf]]` offers file actions. Use a regular link for a standalone HTML report. These files do not render as inline documents.
- **Paths.** Resolve Markdown paths relative to the note. Encode spaces as `%20` or use angle brackets around a path with spaces, as in `[Plan](<Trip plan.md>)`. Prefer explicit paths when filenames repeat. Remote images do not load inline. Keep assets downloaded and inside the library. Respect excluded folders and access settings. A file opened outside a library does not grant access to neighboring files.
- **For agents.** The document tools write Markdown and HTML. They cannot upload binary files. Use a known attachment path or ask for one. Never invent an asset or bypass a library grant. Preview the change and check links before saving.

## Headings and paragraphs

Use one clear title and descriptive section headings. Headings and parent list items can fold. Both hash headings (`#` through `######`, followed by a space) and underlined headings (a line of `=` for level one or `-` for level two) work in Read.

```markdown
# Field notes

## Route

A **strong** start, *emphasis*, ~~old wording~~ and `inline code`.

> Bring a spare battery.
>
> Keep it warm.

---

### Next stop

North shore<br>South shore
```

Separate paragraphs and blocks with blank lines. A single newline normally wraps into the paragraph in Read. For a hard break use two trailing spaces or a backslash before the newline. Read also accepts `<br>`, `<br/>` and `<br />`, including in table cells. Leave a blank line before a horizontal rule such as `---`, `***` or `___` to avoid turning a line into a heading.

Use `_emphasis_`, `__strong__` or `***both***` as alternatives. Escape punctuation with a backslash, as in `\*literal\*`. Use longer backtick runs around code that contains backticks. Use code spans or fences to show literal tags, wiki links and syntax examples.

## Lists and tasks

Use `-`, `+` or `*` for bullets and numbers with a period or closing parenthesis for ordered lists. Indent children to align with the parent’s text. Leave a space after a task marker. In Live, clicking the checkbox changes the Markdown.

```markdown
1. Scout the route
   - Check the tide
   - Check the weather
2. Pack

- [x] Charge camera
- [ ] Pack tripod
```

## Tables

Use a header, a delimiter row and one line per row. Colons mark left, center and right alignment. Escape a literal pipe as `\|`, including the separator in a wiki link such as `[[Route\|Map]]`. Keep tables narrow. Read lets you select text and Live reveals the source when you edit a cell.

```markdown
| Stop | Light | Minutes |
| :--- | :---: | ---: |
| Ridge | Dawn | 20 |
| Lake | Dusk | 15 |
```

## Links and backlinks

- Use `[Site](https://example.org)`, `<https://example.org>` or `<name@example.org>`. Prefer explicit links over bare URLs. An optional title follows the target, as in `[Site](https://example.org "Home")`.
- For reference links, write `[Route][map]` and define `[map]: maps/route.md` on its own line. A matching definition also supports `[map][]` and `[map]`.
- Use `[Plan](../Plans/Trip.md)`, `[Route](Trip.md#north-shore)` or `[This section](#north-shore)`. Use the actual heading slug, especially for repeated titles. Prefer unique headings. Keep existing Neon Ink deep links intact.
- In a library, use `[[Trip]]`, `[[Trip.md]]`, `[[Trip|Itinerary]]`, `[[Trips/Trip#North shore|Route]]` or `[[#North shore]]`. A wiki name can match a YAML alias. Use a library path to disambiguate, or start with `./` or `../` for a note-relative path.
- `![[Trip#North shore]]` links to the section. It does not copy the section into this note. Backlinks work best with a single clear target. Follow links in Live with Command-click.

```markdown
[Itinerary](Trip.md#north-shore) and [[Trips/Trip#North shore|Route]]

[Site][home]

[home]: https://example.org
```

## Properties and tags

Put YAML front matter at the very beginning of the file. Open with `---` and close with `---` or `...` on its own line. Use a scalar or list for `tags` and `aliases`. Quote values beginning with `#`. Keep the header simple and under 64 KiB. Malformed or deeply nested YAML and YAML anchors or alias references can cause the header to appear as Markdown.

```markdown
---
aliases: [Northern route, Winter itinerary]
tags:
  - travel/iceland
  - photography
---

# Winter trip

Check the forecast. #travel/iceland #field-notes
```

Use letters, numbers, underscores and hyphens. Separate up to 16 nonempty levels with slashes. Keep the tag at most 256 UTF-8 bytes and include a letter, underscore or hyphen. Keep inline tags outside code, links and images. Escape a literal hash as `\#`. A space after the initial hash at the start of a line makes a heading. YAML properties stay out of the reading outline.

## Code and diagrams

Fence code with at least three backticks or tildes. Close with the same character and at least as many marks. Add a language name such as `swift`, `python` or `json` for syntax coloring. Live colors one line at a time. Read also accepts indented code blocks with four leading spaces after a blank line.

````markdown
```swift
let stop = "Ridge"
```
````

Live recognizes JavaScript, JSX, TypeScript, TSX, Swift, Python, Ruby, shell, SQL, JSON, YAML, TOML, R, Perl, C, C++, Objective-C, C#, Java, Kotlin, Scala, PHP, Go, Rust, Lua, HTML and CSS. Use short labels such as `js`, `ts`, `sh`, `cpp`, `objc` and `cs`. Unknown language labels still give you a code block.

Use a top-level `mermaid` fence for a diagram. Leave a brief explanation nearby so readers can follow the note while the diagram loads or if rendering fails.

````markdown
```mermaid
flowchart LR
    Draft --> Review --> Publish
```
````

## Vaults and rendering limits

In an Obsidian vault, Read keeps single line breaks unless **Strict line breaks** is enabled. Read hides paired `%% comments %%` in vaults. Live and Source show them. Hidden comments are still part of the file and can appear in searches, revisions and agent reads. Never use them for secrets.

Use ordinary quotes for callouts and bold for emphasis. Do not rely on special rendering for `> [!NOTE]`, `==highlights==`, footnotes, block references, LaTeX equations, raw HTML widgets or plugin queries. Use a numbered list with links for notes, fenced text for formulas and a separate HTML report when a richer layout is needed. Dataview and Tasks query blocks display as code. Neon Ink does not run Obsidian plugins.
