# Neon Ink vs Bear Notes on Mac

If you start notes on your iPhone and finish them on your Mac, [Bear Pro](https://bear.app/) keeps them in sync. If you want Markdown files you can open in Finder, try bringing a copy of one project into Neon Ink. The originals stay in Bear.

<p class="review-date">By Neon Ink · Checked January 2, 2027 · Neon Ink 1.0 beta 23 requires Apple silicon and macOS 27 or later.</p>

## What changes if I switch?

| Topic | Bear | Neon Ink |
| --- | --- | --- |
| Notes | [Bear database](https://bear.app/faq/where-are-bears-notes-located/) | Markdown copies in Finder |
| Apps | Mac, iPhone, iPad, web | Mac |
| Sync | iCloud with Bear Pro | [iCloud Drive](../guides/icloud.md) for synced folders |
| Cost | Free. [Pro](https://bear.app/) costs $3.99 a month for new plans. | Free during beta. Works with your existing [Claude, Codex or Exa plan](../guides/usage.md). |

After an import, editing a copy in Neon Ink won’t update the original in Bear. To edit those files on your phone, sync the folder with iCloud Drive or another service and open it in a Markdown editor.

<details>
<summary>Can I use Bear Web with my subscription?</summary>

[Bear Web](https://bear.app/faq/bear-web-requirements-and-limitations/) comes with subscriptions started on or after November 24, 2026. Earlier plans need an upgrade. It requires iCloud sync and can’t access notes when Advanced Data Protection is on.

</details>

## Which notes can an agent see?

- **Bear** lets you use tags to limit what its [Claude Connector or MCP server](https://bear.app/faq/command-line-interface/) can see on Mac.
- **Neon Ink** lets you [choose access for each library](../agents/access.md). Every app connected through Neon Ink shares that choice. You can [review a draft](../guides/review.md) in Inbox.

## Try one project first

In Bear, [export a few notes as Markdown](https://bear.app/faq/export-your-notes/) with tags included. This works on the free plan. In Neon Ink, [open the folder](../guides/open-folder.md) to work directly on those files, or choose **File → Import from Bear…** to preview changes and make a separate copy.

Select the whole export folder. If you select one Markdown file, Neon Ink can’t copy a photo stored beside it. If you use a backup, Neon Ink skips [encrypted notes](https://bear.app/faq/backup-restore/).

## Two tags can become one

We imported a sample note with four tags. Here’s what Neon Ink wrote to the new Markdown file.

| Tag in the export | Tag in the new folder |
| --- | --- |
| `#work/projects` | `#work/projects` |
| `#meeting notes#` | `#meeting-notes` |
| `#meeting-notes` | `#meeting-notes` |
| `#2026#` | `#tag-2026` |

The nested tag stayed the same. Neon Ink added a prefix to the year and flagged the two meeting tags in **Warnings**. To keep them distinct, rename one in Bear and export again.

<details>
<summary>What happened to the link and photo?</summary>

The same note linked to `[[Other]]` and included `![](../img.png)`. Neon Ink found `Other.md`, changed the link to `[Other](../Other.md)` and copied `img.png`. The path to the photo still worked.

</details>

[Import notes from Bear](../guides/import-bear.md) · [Browse tags](../guides/tags.md)
