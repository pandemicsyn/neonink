# Supported formats

| Format | What you can do |
| --- | --- |
| Markdown | [Read and edit](editor.md) tables, tasks and code |
| MP4 | [Play a local video](attachments.md#play-a-local-mp4) in **Read** and **Live** |
| HTML | [Isolated previews](#html-previews) for `.html` and `.htm` files |
| Mermaid | [Inline diagrams with zoom and selectable source](#mermaid-diagrams) |
| STL | [Local models with a thumbnail and a 3D viewer](#stl-models) |

See [Writing Markdown for Neon Ink](../../Sources/NeonInkDesktop/MarkdownGuide.md) for examples and differences between Read and Live.

## HTML previews

Open an HTML file to preview it without leaving Neon Ink. JavaScript runs by default, including after edits. Open the lock menu in the preview toolbar to reach the JavaScript setting. You can also choose **Settings → Privacy → Run JavaScript in all HTML files**. The setting applies to open previews and both sides of a comparison.

HTML previews are read-only and block network access. You can select text, add private notes and share comments with either setting. Text inside a web component’s shadow tree can’t be annotated. Choose **Approve** in Review to approve the current revision.

**Local files in HTML previews.** Use relative paths such as `images/plot.png` for pictures, styles, scripts, fonts and media. Keep these files downloaded inside the library, outside hidden or excluded folders such as `vendor` and `build`. The preview blocks symbolic links and absolute `file://` URLs, even when they point inside the library. If a page looks incomplete, check its paths and use Finder to download any needed files from iCloud.

## Mermaid diagrams

Add a fenced `mermaid` block to a Markdown note. The surrounding text appears first, so you can keep reading while the diagram loads.

````markdown
```mermaid
flowchart LR
    Draft --> Review
    Review --> Revise
    Revise --> Review
    Review --> Approve
```
````

Click the diagram or choose **Zoom** to pan, magnify or go full screen. The viewer names the section and file. **Show in Document** returns to that diagram even after switching documents. **Fit** brings the whole diagram back into view. Choose **Source** to inspect the original text or **Copy** to reuse it. If a diagram can’t render, its source stays selectable and **Retry** runs the renderer again.

Diagrams render locally with a bundled copy of Mermaid. Turning off JavaScript in HTML previews leaves Mermaid diagrams available. Neon Ink caches rendered images on your Mac, outside your library.

## STL models

Choose **File → Open STL Model…** or follow a local link such as `[Inspect the hook](models/hook.stl)` in a Markdown document. The sheet opens in **Preview**. Switch to **3D** and drag to orbit, scroll or pinch to zoom, and double-click to reset. With the model focused, the arrow keys rotate, `+` and `−` zoom, and `0` resets the view. **Show in Document** returns to the link. For a standalone file, choose **Done**.

STL files store numbers without units. Choose the units used at export to label the dimensions. The choice does not rescale the model or change the file.

Neon Ink reads binary and ASCII STL files up to 64 MiB and two million triangles. Relative links respect library exclusions. Symbolic links in a model path are blocked. The preview watches the file and its parent folder while open. Remote filesystem edits and moves higher in the folder tree may require reopening the preview.
