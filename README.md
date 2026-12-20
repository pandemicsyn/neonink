# Neon Ink

**For everything you write. And everything your agents write.**

A native Markdown workspace for your Mac. Beautiful to read, effortless to navigate, and built for working alongside AI agents.

**Available today** — Build the native reader from source on macOS 27 or later with Xcode 27 or later using `swift run NeonInk`. You can read Markdown and preview HTML reports with scripts disabled, browse recent edits in **Recently Changed** and review agent submissions in your **Inbox**. You can share individual libraries with an agent through the [local MCP server](docs/mcp.md). In-app editing, annotations and revision approval are planned.

[neonink.app](https://neonink.app) · [Product vision](PRODUCT.md) · [Roadmap](ROADMAP.md)

## The review workflow we’re building

Your agent sends a Markdown migration plan and an HTML benchmark report to your **Inbox**. Halfway through the plan, you highlight a paragraph and ask, “How do we roll back if the migration fails?”

Share that comment with the agent. When it revises the plan, see exactly what changed, check the rollback steps and approve that version. Your private notes stay private.

## Start with your own notes today

Choose **Add Library** and pick a folder. Add a personal notebook, an entire Git repository or just one project’s docs. Keep using Finder, Git and your favorite editor. Removing a library leaves every file in place.

- **Find the right document.** Search the text of one library or all of them, use Quick Open for filenames or follow backlinks to related notes.
- **Catch up on changes.** Use **Recently Changed** to browse edits from any source across your libraries and compare changes since your last read, while keeping your own edits out of your **Inbox**.
- **Settle in for a long read.** Jump between headings, follow relative links, select text across paragraphs and return to your place in each library.
- **Make it yours.** Pair light and dark themes, customize a palette and keep your preferred type and reading width.

No agent setup is required.

## Connect an agent

In **Settings → Agents**, enable the [local MCP server](docs/mcp.md). Copy the endpoint and use the token stored in Keychain. Neon Ink supports Streamable HTTP with MCP revision `2026-07-28`.

Every library starts with agent access **Off**. In the sidebar, right-click a library and choose **Agent Access**. Choose **Read Only** for search, outlines, section reads and backlinks. Choose **Read & Write** to let agents create documents, revise Markdown sections, replace HTML reports and request review.

Try asking your agent to find the rollout section of a plan and preview a change. If the file changes before the agent saves its edit, it needs to read the new revision first. When an agent saves a new or revised document through Neon Ink, it appears in your **Inbox**. An agent that edits a file directly on disk can request review for that revision too. Opening a submission marks it read, and marking a revision reviewed is a separate step.

Close the reader window and the server stays available in the menu bar. Pause access there whenever you like. Quitting Neon Ink stops the server and disconnects agents.

All clients using the same token share these permissions. They govern access through Neon Ink. An agent with separate filesystem access can still use its own tools.

## Explore the project

- [Feature catalog](docs/features.md) — the full set of ideas for reading, writing, libraries and agent workflows
- [Roadmap](ROADMAP.md) — the proposed path to a usable first release
- [Themes](docs/themes.md) — appearance settings and custom themes for the first reader build
- [Research notes](docs/research.md) — Swift renderer comparisons, prototypes and large-file tests
- [Proposed architecture](docs/architecture.md) — how the reader and embedded MCP server share a library
- [Interactive study](docs/reader-study.html) — download the HTML and open it locally to explore the benchmarks and rotate the sample model

## License

The [Neon Ink License](LICENSE) permits use, modification and redistribution subject to its terms, including a restriction on competing commercial uses. Each covered version also becomes available under Apache 2.0 one year after it is first shared under the Neon Ink License.
