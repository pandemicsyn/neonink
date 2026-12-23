# Neon Ink

**For everything you write. And everything your agents write.**

A native Markdown workspace for your Mac. Beautiful to read, effortless to navigate, and built for working alongside AI agents.

[Download Neon Ink 1.0 beta 5](https://neonink.app/download) for Apple silicon Macs running macOS 27 or later. [Installation and first review](https://neonink.app/install/)

[neonink.app](https://neonink.app) · [Product vision](PRODUCT.md) · [Roadmap](ROADMAP.md)

## The review workflow

Your agent sends a Markdown migration plan and an HTML benchmark report to your **Inbox**. Halfway through the plan, you highlight a paragraph and ask, “How do we roll back if the migration fails?”

Share that comment with the agent and keep separate notes or highlights private on your Mac. The agent reads shared threads, replies in context and revises the plan or updates the benchmark results. When the revision arrives, compare it against the version under review, check the rollback steps, resolve the thread and approve that revision. Opening a document, marking an **Inbox** submission reviewed, resolving a thread and approving a revision are four separate decisions. Only the reviewer can approve a revision, and any later change clears it.

## Install and try Neon Ink

Open the disk image, drag **Neon Ink** to **Applications**, eject the image and launch the app from Applications. Follow the [installation guide](docs/install.md) to check the download and try a review with sample documents.

On first launch, choose **Get started** to preview a reading theme, **Skip setup** to go straight to the folder picker screen, or **Explore a sample note** to read without adding a library. Night Desk plays quietly during setup. **Mute music** remembers your choice. **Pause motion** freezes the northern lights. The landscape stays still with Reduce Motion or Low Power Mode enabled.

### Run from source

On macOS 27 or later, open Xcode 27 or later once to finish setup. Then run these commands in Terminal.

```sh
git clone https://github.com/pandemicsyn/neonink.git
cd neonink
swift run NeonInk
```

## Start with your own notes

Choose **Open…** (⌘O) for one Markdown file. To work with a folder, use **Choose Folder…** during setup or **File → Add Library…**. Add a personal notebook, an entire Git repository or just one project’s docs. Edit Markdown in Neon Ink or keep using Finder, Git and your favorite editor. Removing a library leaves your source files intact and deletes its local review data and drafts.

- **Bring notes from another app.** Open an [Obsidian vault](docs/features.md#import-obsidian-vaults) in place or [convert a Bear backup](docs/features.md#import-from-bear) into a new Markdown folder.
- **Write and organize.** Press **⌘N** for a note or **⇧⌘N** for a folder. Review affected links before moving or renaming a file.
- **Find the right document.** Browse nested tags, search the text of one library or all of them, use Quick Open for filenames or follow backlinks to related notes.
- **Edit in Live Preview.** Editable Markdown normally opens in **Live**. Move the caret into a paragraph to reveal its formatting. Click a task to check it off, or click a table, picture or Mermaid diagram to edit its Markdown. **Source** shows every marker and shares undo with Live. Choose **Read** to review the saved document and annotate passages. Press **⌘S** to save. Drafts remain recoverable, and a conflict opens in Diff. HTML previews stay read-only.
- **Preview HTML files.** Open standalone HTML in an isolated preview that blocks network access. JavaScript runs by default, including after edits. Turn it off in **Settings → Privacy → Run JavaScript in all HTML files**.
- **Read Mermaid diagrams in place.** Keep reading while a diagram loads, zoom in to trace a connection or switch to the original source.
- **Annotate in context.** Keep private notes and highlights on text you select in Markdown or HTML, stored outside your library folders.
- **Catch up on changes.** Use **Recently Changed** to browse edits from any source across your libraries and compare changes since your last read. Your own edits stay out of your **Inbox**.
- **Settle in for a long read.** Jump between headings, follow relative links, select text across paragraphs and return to your place in each library.
- **Inspect a 3D model.** Open a relative STL link in Markdown or choose **File → Open STL Model…**. Orbit and zoom, then close the preview to return to your place.
- **Make it yours.** Pair light and dark themes, customize a palette and keep your preferred type and reading width. Adjust the northern lights in the empty reader or choose **Still** or **Plain** in [Appearance](docs/themes.md#empty-reader).

No agent setup is required.

## Connect an agent

Agent access is optional and starts off. In **Settings → Agents**, enable the [local MCP server](docs/mcp.md). Open **Connect an agent app** to copy the configuration example and the access token separately. Neon Ink supports Streamable HTTP with MCP revision `2026-07-28`.

Every library starts with agent access **Off**. In the sidebar, right-click a library and choose **Agent Access…**. Choose **Read Only** for search, outlines, section reads, backlinks and reading shared comment threads with `get_comments`. Choose **Read & Write** to let agents create documents, revise Markdown sections, replace HTML files, request review and answer shared threads with `reply_to_comment`. Private notes, highlights and local drafts stay inaccessible over MCP even with write access.

Try asking your agent to find the rollout section of a plan and preview a change. If the file changes before the agent saves its edit, it needs to read the new revision first. If an agent saves a file during an unsaved Markdown edit, your draft stays recoverable and opens beside the saved file. When an agent saves a new or revised document through Neon Ink, it appears in your **Inbox**. An agent that edits a file directly on disk can request review for that revision too. Opening a submission marks it read. Marking it reviewed, resolving threads and approving a revision stay separate decisions for the reviewer.

Close the reader window and the server stays available in the menu bar. Pause access there whenever you like. Quitting Neon Ink stops the server and disconnects agents.

All clients using the same token share these permissions. They govern access through Neon Ink. An agent with separate filesystem access can still use its own tools.

## Remove Neon Ink

Follow the [removal guide](docs/install.md#remove-neon-ink) to revoke agent access, uninstall the app and choose whether to keep your local review history. If you used only `swift run`, skip moving the app to the Trash. Keep any library folders inside your checkout.

## Explore the project

- [Feature catalog](docs/features.md) — the full set of ideas for reading, writing, libraries and agent workflows
- [Roadmap](ROADMAP.md) — what’s in the beta and what’s planned for milestone 7
- [Themes](docs/themes.md) — appearance settings and custom themes for the first reader build
- [Keyboard navigation and accessibility](docs/accessibility.md) — reader shortcuts, Review controls and release checks
- [Research notes](docs/research.md) — Swift renderer comparisons, prototypes and large-file tests
- [Architecture](docs/architecture.md) — how the reader, local editor, review workflow and embedded MCP server share a library
- [Development scripts](script/README.md) — local commands for targeted checks, full test runs, pre-PR verification and renderer benchmarks
- [Interactive study](docs/reader-study.html) — download the HTML and open it locally to explore the benchmarks and rotate the sample model

## License

The [Neon Ink License](LICENSE) permits use, modification and redistribution subject to its terms, including a restriction on competing commercial uses. Each covered version also becomes available under Apache 2.0 one year after it is first shared under the Neon Ink License.
