# Neon Ink

[![Neon Ink — For everything you write. And everything your agents write.](https://neonink.app/neon-ink-aurora.jpg)](https://neonink.app/)

<p align="center">
  A native Markdown editor for Mac. Write in your own folders and review what your AI agents send you.
</p>

<p align="center">
  <strong><a href="https://neonink.app/download">Download Neon Ink for Mac</a></strong> ·
  <a href="https://neonink.app/">Website</a> ·
  <a href="https://neonink.app/features/">Docs</a> ·
  <a href="https://neonink.app/install/">Installation guide</a><br>
  <sub>1.0 beta 7 · Apple silicon · macOS 27 or later</sub>
</p>

**[▶ Watch Second Pour · 25 seconds](https://cdn.jsdelivr.net/gh/pandemicsyn/neonink@main/demo/media/Neon-Ink-Second-Pour.mp4)** — Open a field note, rotate a 3D terrain model (STL), then return to the page and edit it.

![Chasing the aurora in the Neon theme, with an Iceland field notebook, camera settings and a heading outline](https://neonink.app/readers/neon.webp)

## Write in Live Preview

Click into a paragraph to see its Markdown while the rest of the page stays formatted. Check off a task, edit a table or trace a route through a Mermaid diagram. Switch to **Source** to see every marker, or **Read** to highlight a passage.

![A route diagram and checklist stay visible while the camera settings table is open for editing](https://raw.githubusercontent.com/pandemicsyn/neonink/pr-assets/live-preview/live-edit.png)

## Review what your agents write

Your **Inbox** collects agent submissions and leaves out your own edits. Select a line in a migration plan and ask, “How do we roll back if the migration fails?” Share the question with your agent and keep a separate highlight private.

![A migration plan in the Inbox with a private highlight, a shared question and the agent’s reply beside the new rollback steps](https://raw.githubusercontent.com/pandemicsyn/neonink/pr-assets/m4/m4-review-plan-dark.png)

Compare the revision, check the new steps and resolve the thread. Only you can approve the revision. Any later edit clears that approval.

[Connect an agent](https://neonink.app/mcp/) through the optional local MCP server. Access starts off. Choose **Read Only** or **Read & Write** for each library. Agents can’t read private notes or drafts through MCP. An agent with separate filesystem access can still use its own tools.

## Make it yours

| Choose a theme | Open your own files |
| --- | --- |
| ![Previewing the Aurora reading theme during setup](https://raw.githubusercontent.com/pandemicsyn/neonink/pr-assets/after-dark/palette.png) | ![Obsidian vaults listed by folder so you can choose which one to open](https://raw.githubusercontent.com/pandemicsyn/neonink/pr-assets/m7-operations/vault-locations.png) |
| Pick [themes for day and night](https://neonink.app/themes/). Follow your Mac’s appearance while keeping the same font and reading width. | Open a folder, Git repository or [Obsidian vault](https://neonink.app/features/#import-obsidian-vaults) in place. You can also [convert a Bear backup](https://neonink.app/features/#import-from-bear) to Markdown. |

## Research and save sources

**Available in the [source build](#run-from-source) after beta 7.** Click the bookmark in the toolbar to [save a web page as Markdown](docs/features.md#collect-a-web-page). You can collect articles on your Mac without an account.

With your own Exa key, [search from a passage and cite a source](docs/features.md#find-sources-for-a-passage). You choose which libraries can use Exa and whether [agents can spend credits](docs/mcp.md#on-demand-web-research).

## Run from source

On macOS 27 or later, open Xcode 27 or later once to finish setup. Then run these commands in Terminal.

```sh
git clone https://github.com/pandemicsyn/neonink.git
cd neonink
swift run NeonInk
```

## Project reference

- **Using Neon Ink** · [Keyboard shortcuts and accessibility](docs/accessibility.md) · [Agent setup and MCP tools](docs/mcp.md) · [Release notes](docs/releases.md)
- **Product** · [Vision](PRODUCT.md) · [Roadmap](ROADMAP.md) · [Feature catalog](docs/features.md)
- **Development** · [Architecture](docs/architecture.md) · [Scripts and verification](script/README.md) · [Research notes](docs/research.md) · [Interactive study](docs/reader-study.html)

## Remove Neon Ink

Removing a library leaves its files on disk and deletes its local drafts and review data. Save any drafts you need first.

Follow the [removal guide](docs/install.md#remove-neon-ink) to revoke agent access, uninstall the app and choose whether to keep your local review history. If you used only `swift run`, skip moving the app to the Trash. Keep any library folders inside your checkout.

## License

The [Neon Ink License](LICENSE) permits use, modification and redistribution subject to its terms, including a restriction on competing commercial uses. Each covered version also becomes available under Apache 2.0 one year after it is first shared under the Neon Ink License.
