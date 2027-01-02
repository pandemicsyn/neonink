# Neon Ink

[![Neon Ink — For everything you write. And everything your agents write.](https://neonink.app/neon-ink-aurora.jpg)](https://neonink.app/)

<p align="center">
  Write Markdown on your Mac and review drafts from your agents.
</p>

<p align="center">
  <strong><a href="https://neonink.app/download">Download Neon Ink for Mac</a></strong> ·
  <a href="https://neonink.app/">Website</a> ·
  <a href="https://neonink.app/docs/">Docs</a> ·
  <a href="https://neonink.app/compare/">Compare</a> ·
  <a href="https://neonink.app/install/">Installation guide</a><br>
  <sub>Apple silicon · macOS 27 or later</sub>
</p>

**[▶ See it in action · 25 seconds](https://cdn.jsdelivr.net/gh/pandemicsyn/neonink@main/demo/media/Neon-Ink-Second-Pour.mp4)** — Open a field note, rotate a 3D terrain model (STL), then return to the page and edit it.

![Chasing the aurora in the Neon theme, with an Iceland field notebook, camera settings and a heading outline](https://neonink.app/readers/neon.webp)

## Edit Markdown in Live

Click a paragraph in [Live](docs/guides/editor.md) to edit its Markdown. The rest of the page stays formatted. Switch to **Source** to see every marker or **Read** to highlight a passage.

![A route diagram and checklist stay visible while the camera settings table is open for editing](https://raw.githubusercontent.com/pandemicsyn/neonink/pr-assets/live-preview/live-edit.png)

## Write by voice

In a library note, press **⇧⌘M** to [dictate at the cursor](docs/guides/dictate.md). Apple Speech and the optional Parakeet model transcribe on your Mac. Dictation needs no AI provider.

To ask for a change like “Turn the packing list into checkboxes,” enable [Write by Voice](docs/guides/write-by-voice.md) in **Settings → Writing**. It takes over the dictation shortcut (**⇧⌘M** by default). Press it again to apply. Use **⇧⌘V** for local dictation. Your writing service receives the transcript, full note and cursor position. Audio stays on your Mac. One **⌘Z** undoes the edit.

## Review what your agents write

Ask an agent to [send its plan to your Inbox for review](docs/guides/review.md). In **Read**, select a paragraph, choose **Comment** and ask, “How would we roll this back?” You can keep a separate highlight private.

![A migration plan in the Inbox with a private highlight, a shared question and the agent’s reply beside the new rollback steps](https://raw.githubusercontent.com/pandemicsyn/neonink/pr-assets/m4/m4-review-plan-dark.png)

Ask the agent to update the plan and request another review. Compare the revision and resolve the thread if the new steps answer your question.

[Connect an app](docs/mcp.md#set-up-access) in **Settings → Agents** or [use the command line](docs/developers/command-line.md). Both use the same local MCP server. Libraries start private. Choose **Read Only** for reference notes or **Read & Write** where you’d like help with revisions. You can also ask for a [preview of a move or rename](docs/developers/tools.md#move-or-rename-a-note) and see which links would change. [Check what agents can access](docs/agents/access.md).

## Make it yours

| Choose a theme | Open your own files |
| --- | --- |
| ![Previewing the Aurora reading theme during setup](https://raw.githubusercontent.com/pandemicsyn/neonink/pr-assets/after-dark/palette.png) | ![Obsidian vaults listed by folder so you can choose which one to open](https://raw.githubusercontent.com/pandemicsyn/neonink/pr-assets/m7-operations/vault-locations.png) |
| Pick [themes for day and night](https://neonink.app/themes/). Follow your Mac’s appearance while keeping the same font and reading width. | Open a folder, Git repository or [Obsidian vault](https://neonink.app/guides/obsidian-vault/) in place. You can also [convert a Bear backup](https://neonink.app/guides/import-bear/) to Markdown. |

## Research and save sources

Click the bookmark in the toolbar to [save a web page as Markdown](docs/guides/collect.md). You can collect articles on your Mac without an account.

With your own Exa key, [search from a passage and cite a source](docs/guides/cite.md). Saving a key turns on Exa by default for all current and future libraries. You can [turn it off](docs/guides/collect.md#use-exa-for-previews) for individual libraries. Neon Ink keeps your Exa key and research tools private to the app.

![“Why do auroras glow green” selected in an Iceland field note beside Exa results from the Canadian Space Agency, Natural History Museum and NASA](https://raw.githubusercontent.com/pandemicsyn/neonink/pr-assets/m8/research-live.png)

## Project reference

- **Using Neon Ink** · [Keyboard shortcuts and accessibility](docs/accessibility.md) · [Connect an app](docs/mcp.md) · [MCP tools](docs/developers/tools.md) · [Release notes](docs/releases.md)
- **Product** · [Vision](PRODUCT.md) · [Roadmap](ROADMAP.md) · [Feature ideas](docs/features.md)
- **Development** · [Architecture](docs/architecture.md) · [Scripts and verification](script/README.md) · [Research notes](docs/research.md) · [Interactive study](docs/reader-study.html)

## License

Neon Ink uses the [Neon Ink License](LICENSE), a variant of [Sentry’s Functional Source License (FSL)](https://fsl.software/)—a thoughtful model for sustainable source-available software, adapted here so every release converts to Apache 2.0 in one year instead of two. It permits use, modification and redistribution subject to its terms, including a restriction on competing commercial uses.
