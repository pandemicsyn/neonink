# Compare Neon Ink with Bear and Obsidian

[Proposal](README.md) · [Try the comparison pages](index.html#compare) · [Screenshots to use](media.md#the-next-shots-to-use) · [Copy checks](voice.md)

At [Compare](index.html#compare) (`/compare/`), let readers start with the app they use. The comparison explains what changes and the guide walks them through it.

## Four pages worth publishing

| Suggested title and address | Reader’s question | Suggested search description |
| --- | --- | --- |
| [Neon Ink vs Bear Notes on Mac](index.html#vs-bear) · `/compare/bear/` | Would I trade Bear’s synced library for Markdown files I can open in Finder? | Compare where your notes live, how sync works and what happens to tags and attachments when you bring a Bear backup into Neon Ink. |
| [Import notes from Bear](index.html#bear) · `/guides/import-bear/` | How do I make a copy and check it? | Preview a Bear backup or export, check for locked notes and save Markdown copies in a new folder. |
| [Neon Ink vs Obsidian on Mac](index.html#vs-obsidian) · `/compare/obsidian/` | Can I use both apps on one vault? | See which files both apps edit, how Neon Ink displays wiki links and comments, and when you’ll still need Obsidian for plugins. |
| [Open an Obsidian vault](index.html#obsidian) · `/guides/obsidian-vault/` | How do I open my folder and check its contents? | Open your existing vault in Neon Ink. Check skipped files, follow a wiki link and see where edits are saved. |

Treat searches like “Bear Notes alternative for Mac” and “Mac Markdown editor for an Obsidian vault” as hypotheses. Use **Bear** in the copy. Give each pair one comparison URL, including for reversed names or “alternative” searches. Don’t create near-identical landing pages or a third-party Bear vs Obsidian ranking.

[Raven’s Bear page](https://ravennotes.app/bear-alternative/) already covers keeping Markdown in Finder. [TypeFire’s Obsidian page](https://typefire.app/obsidian-alternative) covers using two editors on one vault. Make our pages useful to someone who has already read both. Show the tag collision and the saved revision with a hidden comment.

## What to include

**Answer first.** Say who each app suits. Show Mac requirements and current release status. Name the publisher and the review date. Compare only decisions that change what someone would do. A small table works on a wide screen. On a phone, keep the two answers together under each question.

**Show one verifiable example.** Use the same synthetic notes on both sides of a comparison. Include the actual output, a useful screenshot with a caption and the settings that affected the result. Make the result understandable without the image. End with the relevant how-to and a link to the other app’s help.

### Bear · What changes when you import

[Bear stores notes in its own database](https://bear.app/faq/where-are-bears-notes-located/). People who rely on [Bear Pro’s iCloud sync](https://bear.app/) across Mac and iPhone have a reason to stay. Neon Ink converts a [backup](https://bear.app/faq/backup-restore/) or [export](https://bear.app/faq/export-your-notes/) to separate Markdown files. Importing creates no ongoing link to Bear.

- **Show** the [export example](../../../Tests/NeonInkTests/BearImportTests.swift) with `#work/projects`, `#meeting notes#` and `#meeting-notes`. The nested tag stays. The last two names become the same tag. A year like `#2026#` becomes `#tag-2026`. Show the warning and what to check before importing.
- **Test** an image, a link to a second note and an encrypted note in a backup. Show what gets skipped. Compare the originals before and after. Keep size limits and steps in the [guide](index.html#bear).
- **Include** [Bear Web’s plan requirements](https://bear.app/faq/bear-web-requirements-and-limitations/) and [Bear’s agent tools](https://bear.app/faq/command-line-interface/). Compare tag filters with Neon Ink’s permissions for each library. Never suggest removing a password as a routine import step.

### Obsidian · Using the same vault in both apps

[Obsidian stores Markdown in a folder](https://obsidian.md/help/data-storage). Both apps can edit those files. Someone who relies on [community plugins](https://obsidian.md/help/community-plugins) or needs [other desktop and mobile clients](https://obsidian.md/download) may want to keep Obsidian. An agent can also work in a vault through the [Obsidian CLI](https://obsidian.md/cli). Show what happens in Neon Ink after a request arrives, from a comment on a passage to approval of the revision.

- **Show** a note with a heading link, a `%% comment %%` and a fenced Dataview query. Compare Read and Source. The comment remains in the saved file and is readable by agents with access. The query appears as code. [Vault behavior](https://github.com/pandemicsyn/neonink/blob/ebda7149273fe69358b9d069f763a50e51b74a2c/docs/features.md#import-obsidian-vaults) and [reader tests](../../../Tests/NeonInkTests/ObsidianReadingTests.swift) support the example.
- **Check** the link target, then edit one sentence in a disposable copy. Show the file diff and verify the comment, plugin block and vault settings. Keep sync separate from reading a local folder.

The [roadmap](../../../ROADMAP.md#7-navigate-and-organize-your-workspace) records earlier checks with Bear 3.0.7 and Obsidian 1.15.1. The draft examples come from documentation and existing tests. Before publication, rerun both workflows, list the builds and date, and link evidence beside each claim. Recheck on a relevant release or quarterly. Remove claims that can no longer be verified.

## Publishing and discovery

- Use the existing static site. Link **Compare** from the homepage and docs. Link each comparison to its task and back from the task below the instructions. Use [descriptive HTML links](https://developers.google.com/search/docs/crawling-indexing/links-crawlable) and [distinct titles](https://developers.google.com/search/docs/appearance/title-link). Check the final browser title for duplicate branding.
- Give each page its own [path](https://developers.google.com/search/docs/crawling-indexing/url-structure), canonical, description, visible breadcrumb and sitemap entry. Keep the [current site infrastructure](../../../site/README.md#search-indexing-llmstxt-and-zone-redirects). Extend [structured data](../../../site/src/structured-data.mjs) to reflect the actual page and breadcrumb, using Article for editorial comparisons. Keep the markup factual. Omit star ratings.
- Ask whether someone could make a decision without downloading Neon Ink. [Google’s review guidance](https://developers.google.com/search/docs/specialty/ecommerce/write-high-quality-reviews) favors first-hand evidence and tradeoffs. Google has [no preferred word count](https://developers.google.com/search/docs/fundamentals/creating-helpful-content). [Its spam policies](https://developers.google.com/search/docs/essentials/spam-policies) warn against doorway pages and scaled content with little value.

## How we’ll know

Before launch, record the previous 28 days in [Search Console](https://support.google.com/webmasters/answer/7576553?hl=en) for Bear and Obsidian queries, including visits to the old catalog. After indexing, compare equal periods by query and landing page. Separate comparison searches from “import,” “open vault” and other how-to searches. Track impressions, clicks and click-through rate. Check totals across old and new URLs so a move doesn’t look like growth.

Test the task too. Can someone explain copy versus in-place editing, name a limitation and reach the right instructions from either comparison? If existing analytics support it, check aggregate clicks from comparison to guide and download separately. A download click can’t confirm an install. Keep private searches, filenames and note contents out of analytics.
