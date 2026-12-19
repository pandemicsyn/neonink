# Neon Ink

**For everything you write. And everything your agents write.**

A native Markdown workspace for your Mac. Beautiful to read, effortless to navigate, and built for working alongside AI agents.

**Available today** — Build the native reader from source on macOS 26 or later with Swift 6.2 using `swift run NeonInk`. You can read Markdown and preview HTML reports with scripts disabled. Editing, the review inbox, annotations and MCP access are planned.

[neonink.app](https://neonink.app) · [Product vision](PRODUCT.md) · [Roadmap](ROADMAP.md)

## The review workflow we’re building

Your agent sends a Markdown migration plan and an HTML benchmark report to your review inbox. Halfway through the plan, you highlight a paragraph and ask, “How do we roll back if the migration fails?”

Share that comment with the agent. When it revises the plan, see exactly what changed, check the rollback steps and approve that version. Your private notes stay private.

The plan is to support agents through the Model Context Protocol (MCP). You’ll choose which libraries they can read or update. The files will stay in your project folder.

## Start with your own notes today

Choose **Add Library** and pick a folder. Add a personal notebook, an entire Git repository or just one project’s docs. Keep using Finder, Git and your favorite editor. Removing a library leaves every file in place.

- **Find the right document.** Quick Open searches filenames across libraries and shows paths to distinguish copies of the same name.
- **Settle in for a long read.** Jump between headings, follow relative links, select text across paragraphs and return to your place in each library.
- **Make it yours.** Pair light and dark themes, customize a palette and keep your preferred type and reading width.

No agent setup is required.

## Explore the project

- [Feature catalog](docs/features.md) — the full set of ideas for reading, writing, libraries and agent workflows
- [Roadmap](ROADMAP.md) — the proposed path to a usable first release
- [Themes](docs/themes.md) — appearance settings and custom themes for the first reader build
- [Research notes](docs/research.md) — Swift renderer comparisons, prototypes and large-file tests
- [Proposed architecture](docs/architecture.md) — how the Mac app and MCP server share a library
- [Interactive study](docs/reader-study.html) — download the HTML and open it locally to explore the benchmarks and rotate the sample model

## License

The [Neon Ink License](LICENSE) permits use, modification and redistribution subject to its terms, including a restriction on competing commercial uses. Each covered version also becomes available under Apache 2.0 one year after it is first shared under the Neon Ink License.
