# Neon Ink

**For everything you write. And everything your agents write.**

A native Markdown workspace for your Mac. Beautiful to read, effortless to navigate, and built for working alongside AI agents.

**Available from source** — You can run Neon Ink on macOS 27 or later with Xcode 27 or later. There is no published installer yet. See the [roadmap](ROADMAP.md) for release progress.

[neonink.app](https://neonink.app) · [Product vision](PRODUCT.md) · [Roadmap](ROADMAP.md)

## The review workflow

Your agent sends a Markdown migration plan and an HTML benchmark report to your **Inbox**. Halfway through the plan, you highlight a paragraph and ask, “How do we roll back if the migration fails?”

Share that comment with the agent and keep separate notes or highlights private on your Mac. The agent reads shared threads, replies in context and revises the plan or regenerates the HTML report. When the revision arrives, compare it against the version under review, check the rollback steps, resolve the thread and approve that revision. Opening a document, marking an **Inbox** submission reviewed, resolving a thread and approving a revision are four separate decisions. Only the reviewer can approve a revision, and any later change clears it.

## Install and try Neon Ink

Open Xcode once to finish setup. Then run these commands in Terminal.

```sh
git clone https://github.com/pandemicsyn/neonink.git
cd neonink
swift run NeonInk
```

To install a local app instead, use the [local build instructions](RELEASING.md#local-build) from the same checkout. Open the disk image, drag **Neon Ink** to **Applications**, eject the image and open **Neon Ink** from Applications. The app includes its own MCP server.

For a first review, duplicate the [sample library](demo/README.md) at `demo/Field Notes` in Finder and choose **Add Library** on that copy. If you have the [beta test samples](RELEASING.md#check-a-downloaded-beta-on-a-second-mac), use **Field Notes** from the unzipped folder. Open **Iceland → Shoot-Plan.md** and select a sentence under **Scout the shore**. In **Review** (⌥⌘R), choose **Share…**, ask “Where should I stand for the midnight shot?” and choose **Share Comment**. You can do this with agent access off.

To try an agent revision, follow [Set up access](docs/mcp.md#set-up-access) and grant **Read & Write** only to the copy. Ask your agent to read the shared question, reply and revise the relevant section through Neon Ink. Open the submission in **Inbox**, compare the change in **Review**, resolve the thread and approve the revision if it looks right.

## Start with your own notes

Choose **Add Library** and pick a folder. Add a personal notebook, an entire Git repository or just one project’s docs. Edit Markdown in Neon Ink or keep using Finder, Git and your favorite editor. Removing a library leaves your source files intact and deletes its local review data and drafts.

- **Find the right document.** Search the text of one library or all of them, use Quick Open for filenames or follow backlinks to related notes.
- **Edit Markdown safely.** Use the native source editor with undo, Markdown shortcuts and a jump back to the rendered paragraph. Untouched source and line endings stay intact, unsaved edits remain recoverable and external changes open side by side so you can compare and merge them. HTML reports stay read-only.
- **Explore interactive reports.** Use self-contained charts and filters in isolated HTML previews. JavaScript runs by default, including when a report changes. Turn it off in **Settings → Appearance → Run JavaScript in HTML Previews**.
- **Read Mermaid diagrams in place.** Keep reading while a diagram loads, zoom in to trace a connection or switch to the original source.
- **Annotate in context.** Keep private notes and highlights on Markdown passages and HTML report selections, stored outside your library folders.
- **Catch up on changes.** Use **Recently Changed** to browse edits from any source across your libraries and compare changes since your last read. Your own edits stay out of your **Inbox**.
- **Settle in for a long read.** Jump between headings, follow relative links, select text across paragraphs and return to your place in each library.
- **Inspect a 3D model.** Open a relative STL link in Markdown or choose **File → Open STL Model…**. Orbit and zoom, then close the preview to return to your place.
- **Make it yours.** Pair light and dark themes, customize a palette and keep your preferred type and reading width.

No agent setup is required.

## Connect an agent

Agent access is optional and starts off. In **Settings → Agents**, enable the [local MCP server](docs/mcp.md). Copy the endpoint and use the token stored in Keychain. Neon Ink supports Streamable HTTP with MCP revision `2026-07-28`.

Every library starts with agent access **Off**. In the sidebar, right-click a library and choose **Agent Access**. Choose **Read Only** for search, outlines, section reads, backlinks and reading shared comment threads with `get_comments`. Choose **Read & Write** to let agents create documents, revise Markdown sections, replace HTML reports, request review and answer shared threads with `reply_to_comment`. Private notes, highlights and local drafts stay inaccessible over MCP even with write access.

Try asking your agent to find the rollout section of a plan and preview a change. If the file changes before the agent saves its edit, it needs to read the new revision first. If an agent saves a file during an unsaved Markdown edit, your draft stays recoverable and opens beside the saved file. When an agent saves a new or revised document through Neon Ink, it appears in your **Inbox**. An agent that edits a file directly on disk can request review for that revision too. Opening a submission marks it read. Marking it reviewed, resolving threads and approving a revision stay separate decisions for the reviewer.

Close the reader window and the server stays available in the menu bar. Pause access there whenever you like. Quitting Neon Ink stops the server and disconnects agents.

All clients using the same token share these permissions. They govern access through Neon Ink. An agent with separate filesystem access can still use its own tools.

## Remove Neon Ink

1. Save any drafts you want to keep. In **Settings → Agents**, turn off **Launch at Login** if it’s on.
2. If you ever turned on **MCP Server**, choose **Revoke… → Revoke & Turn Off** if available. Turning on the server creates a Keychain token even if no agent connects. Wait for **Copy Token** and **Revoke…** to disappear. If you see a Keychain error, restore Keychain access and retry revocation even if the server says **Off**. Remove the connection and any copied token from your agent’s configuration.
3. Choose **Neon Ink → Quit Neon Ink**. Closing the reader alone can leave the server running.
4. Move **Neon Ink.app** from **Applications** to the Trash. If you used only `swift run`, there’s no installed app to remove. Keep your library folders, including any notes you saved inside the source checkout.

To keep local notes, shared discussions, approvals, drafts and reading positions for a reinstall, leave the app’s data in place. To remove that data from the default setup, use **Finder → Go → Go to Folder…** and open `~/Library/Application Support/`. Back up the **NeonInk** folder, check that it contains no library you want to keep, then move just that folder to the Trash. This removes local review history for **all** libraries.

macOS stores preferences separately, including whether the server starts on launch. To reset the installed app’s preferences too, quit the app and run `defaults delete app.neonink.NeonInk` in Terminal. This does not revoke tokens. If you removed the app before turning off **Launch at Login**, check **System Settings → General → Login Items & Extensions**.

## Explore the project

- [Feature catalog](docs/features.md) — the full set of ideas for reading, writing, libraries and agent workflows
- [Roadmap](ROADMAP.md) — the proposed path to a usable first release
- [Themes](docs/themes.md) — appearance settings and custom themes for the first reader build
- [Keyboard navigation and accessibility](docs/accessibility.md) — reader shortcuts, Review controls and release checks
- [Research notes](docs/research.md) — Swift renderer comparisons, prototypes and large-file tests
- [Architecture](docs/architecture.md) — how the reader, local editor, review workflow and embedded MCP server share a library
- [Development scripts](script/README.md) — local commands for targeted checks, full test runs, pre-PR verification and renderer benchmarks
- [Interactive study](docs/reader-study.html) — download the HTML and open it locally to explore the benchmarks and rotate the sample model

## License

The [Neon Ink License](LICENSE) permits use, modification and redistribution subject to its terms, including a restriction on competing commercial uses. Each covered version also becomes available under Apache 2.0 one year after it is first shared under the Neon Ink License.
