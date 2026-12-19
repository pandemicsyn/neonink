# Neon Ink

**A home for the Markdown you already have.**

Neon Ink is a personal knowledge base for macOS. Bring your notes, project docs and HTML reports together in one reader while keeping every file where it is. If you use AI agents, you can give them access to individual libraries through the Model Context Protocol (MCP).

**Status — Research and prototyping.** The reader, diagram and 3D experiments are complete enough to guide the first build. There’s no installable app or MCP server yet.

Project domain — [neonink.app](https://neonink.app)

## Start with your folders

Choose **Add Library** and pick a directory. Add as many as you like. Your personal notes, a whole Git repository and a single project’s docs folder can sit side by side in the sidebar. Each library keeps its folder structure. Browse one at a time or search **All Libraries**.

There’s no import step. Keep using Finder, Git and your favorite editor. Removing a library from Neon Ink leaves the files on disk. You can use the entire reading and writing workflow without connecting an agent.

## When you work with agents

You ask an agent to revise a migration plan and benchmark two alternatives. It sends the Markdown plan and an interactive HTML report to your Neon Ink inbox for review. When you come back, the plan opens where you left off. You can see which sections changed, follow the new sequence diagram and open the report alongside it to compare the results. You correct one assumption in Markdown. The next time the agent tries to edit that section, it has to account for your change.

## What we’re building

- **A reader first.** Comfortable typography, selectable text, fast navigation and smooth scrolling through long technical documents.
- **Make it yours.** Pair a light theme with a dark one, preview colors on your own notes and create or share custom themes. Keep your preferred type and reading width across themes.
- **A Markdown editor.** Switch from a paragraph to its source, make a change and return to the same place.
- **Multiple libraries.** Give folders friendly names, choose what to exclude and jump between projects without losing your place.
- **A review inbox.** See new and updated Markdown documents and HTML reports, jump to pending requests and track which versions you’ve reviewed.
- **Tools for agents.** A standalone MCP server for searching, reading and updating sections, even when the app is closed.
- **Rich previews.** Mermaid diagrams, local HTML reports and STL models alongside the notes that explain them.

## Explore the project

- [Feature catalog](docs/features.md) — the full set of ideas for reading, writing, libraries and agent workflows
- [Roadmap](ROADMAP.md) — the proposed path to a usable first release
- [Themes](docs/themes.md) — appearance settings and custom themes for the first reader build
- [Research notes](docs/research.md) — Swift renderer comparisons, prototypes and large-file tests
- [Proposed architecture](docs/architecture.md) — how the Mac app and MCP server share a library
- [Interactive study](docs/reader-study.html) — download the HTML and open it locally to explore the benchmarks and rotate the sample model

## License

The [Neon Ink License](LICENSE) permits use, modification and redistribution subject to its terms, including a restriction on competing commercial uses. Each covered version also becomes available under Apache 2.0 one year after it is first shared under the Neon Ink License.
