# Where the content goes

[Proposal](README.md) · [All guides](index.html#all) · [Comparisons](comparisons.md) · [Search checks](search-study.md)

Use **Docs** for help with the Mac app and **Compare** for choosing an app. Keep installation easy to find from either. Put project history and contributor material in the footer.

## Decisions for the ten current pages

| Today | Decision | Destination and edits |
| --- | --- | --- |
| [Overview](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/README.md) | Retire | Keep the [README](../../../README.md) on GitHub. Give **Neon Ink guides** its own page at `/docs/`. Link to the license from the footer. |
| [Using Neon Ink](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/docs/features.md) | Replace | Create **All guides** at `/guides/`. Split the instructions by task. Remove the beta recap, “Priorities,” future format table and tool wish list. Keep ideas in the project backlog. |
| [Install](https://neonink.app/install/) | Shorten | Keep requirements, download, verification, update and removal. Move first launch, model choices and the sample review into their guides. |
| [Connect an agent](https://neonink.app/mcp/) | Split | Use `/mcp/` for [Connect an app](index.html#connect). The [Claude Desktop extension](../../../Sources/NeonInk/ClaudeDesktop.swift) directs readers there. Explain access first. Put Terminal examples, tokens, request bodies and errors in developer reference. Keep credential warnings in setup. |
| [Keyboard and VoiceOver](https://neonink.app/accessibility/) | Refocus | Lead with shortcuts by action and VoiceOver tips. Move testing instructions to the contributor release checklist. |
| [Themes](https://neonink.app/themes/) | Keep | Keep Reading and Appearance, previews, reset and import. Move Markdown syntax highlighting to the editor guide. |
| [Release notes](https://neonink.app/releases/) | Keep | Keep one source for the site and the app. Add a version picker on the site. |
| [Roadmap](https://neonink.app/roadmap/) | Move | Link from the footer. Keep project plans and checklists here. Use release notes for what shipped. |
| [Architecture](https://neonink.app/architecture/) | Move | Under **Developers**, add a section index and the Bear converter internals. Keep [import size limits](../../../Sources/NeonInkCore/BearImport/BearImport.swift) and recovery in the reader’s guide. |
| [Research notes](https://neonink.app/research/) | Rename and move | Call this **Reader benchmarks** under **Developers**. Keep the [reader study](https://neonink.app/research/reader-study) here. Reserve “Research” in guides for finding and citing sources. |

## How to split the catalog

Give a task one guide. Link to the same answer wherever someone might need it.

| Group | First pages | Next pages |
| --- | --- | --- |
| Start here | [Install](index.html#install) · [Open a folder](index.html#folder) · [Import from Bear](index.html#bear) · [Open an Obsidian vault](index.html#obsidian) | Open one file · Try Field Notes · Choose writing tools |
| Read and write | [Editor modes](index.html#editor) · [Create a note](index.html#new) · [Dictate](index.html#dictate) | Links and attachments · Collect a page · Cite sources · Ask My Notes · Commands · Write by Voice · Autocomplete |
| Find and organize | [Quick Open and search](index.html#find) · [Tags](index.html#tags) · [Smart Collections](index.html#collections) · [iCloud](index.html#icloud) | Move or rename · Repair links · Trash and Undo · Remove a library |
| Review with agents | [Review a draft](index.html#review) · [Choose what agents can access](index.html#access) · [Connect an app](index.html#connect) | Shared comments · Compare revisions · Work with an agent in a note |
| Fix a problem | [Recover edits](index.html#recover) · [Find a missing request](index.html#request) | Reconnect a folder · Missing attachments · Sign-in and Keychain prompts |
| Reference | Keyboard and VoiceOver · Themes | Search syntax · Supported formats · Privacy and costs |

**Keep consequences visible.** For example, removing a library deletes its private notes, unsaved changes, shared comments and approvals. Files on disk stay in place. Say this before the removal steps. Put a short disclosure beside the action for an unusual, recoverable problem.

## Split agent help by audience

- **Connect an app** leads to Codex, Claude Desktop or another app. Show the app’s own setup first. End with a way to check the connection. Zero shared libraries can be the right result.
- **Choose what agents can access** explains shared permissions, exclusions, private annotations, pausing and turning access off. Keep one answer at `/agents/access/`.
- **Developers** links to the CLI, MCP tools and errors, shared comment protocol, architecture and benchmarks. Keep tool names searchable. Link back to the permission guide.

## Publishing checks

1. Use the existing [page registry](../../../site/src/docs-meta.mjs) to generate navigation, guide lists and [llms.txt](../../../site/src/pages/llms.txt.ts) from one Markdown source per article. Support nested paths in the [generator](../../../site/integrations/repo-docs.mjs) and [ignore rules](../../../site/.gitignore). Only clean up generated files.
2. Point current homepage, README and help links directly to the new guides. Check links in new release notes against the [Mac app](../../../Sources/NeonInkCore/WhatsNewReleaseNotes.swift) and [feed builder](../../../script/appcast.py). Keep the [design archive](../../../site/README.md#design-archive) out of search and the sitemap.
3. Try the two starting tasks and both import choices in one click from Docs. Check keyboard focus, VoiceOver, enlarged text, narrow screens and both appearances. Repeat the [search checks](search-study.md) after each group moves.
