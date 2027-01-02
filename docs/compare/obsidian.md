# Neon Ink vs Obsidian on Mac

You can open the same vault in both apps. Keep Obsidian for plugins you use every day or to write on your phone. Try Neon Ink when you want to compare an agent’s revision with the draft you commented on.

<p class="review-date">By Neon Ink · Checked January 2, 2027 · Neon Ink 1.0 beta 23 requires Apple silicon and macOS 27 or later.</p>

## Can I keep using the same vault?

| Topic | Obsidian | Neon Ink |
| --- | --- | --- |
| Notes | [Markdown files in a vault](https://obsidian.md/help/data-storage) | The same files in place |
| Apps | [Mac, Windows, Linux, iOS, Android](https://obsidian.md/download) | Mac |
| Sync | [Obsidian Sync](https://obsidian.md/sync) or a file sync service | [iCloud Drive](../guides/icloud.md) for synced folders |
| Cost | [Free](https://obsidian.md/pricing). Sync from $4 a month, billed annually. | Free during beta. Works with your existing [Claude, Codex or Exa plan](../guides/usage.md). |

Obsidian picks up changes made by other editors. **Live and Source save directly to your vault.** Use a copy of the folder for a trial edit.

## What happens to plugins?

- **Obsidian** runs the [community plugins](https://obsidian.md/help/community-plugins) you install and enable. A plugin like Dataview can build a list from a query in a note.
- **Neon Ink** shows Dataview and Tasks queries as code. To see the results, open the note in Obsidian with the plugin enabled.

Use Obsidian for [Canvas and Bases](https://obsidian.md/help/file-formats), styled callouts, equations and embedded notes. Neon Ink can follow [wiki links](../guides/links.md) and display local images and video.

## How can I work with an agent?

- **Obsidian** has a [command-line tool](https://obsidian.md/cli) that agents can use to find and edit notes while Obsidian is running.
- **Neon Ink** lets you ask for a draft in Inbox, comment on a passage and [compare the revision](../guides/review.md). Approval applies to the saved version you reviewed.

## What a vault note looks like

In *A winter crossing*, we put this reminder between pairs of percent signs.

```markdown
%% Check departure times before sharing the route. %%
```

**Source** shows the reminder. **Read** hides it. The comment stays in the file and can appear in search and revision comparisons. Agents with access to the note can read it. For a private reminder, [add a Note](../guides/comments.md) in Neon Ink.

<details>
<summary>See the same note in Source and Read</summary>

<figure class="guide-figure">
  <a href="/examples/vault-source.png"><img src="/examples/vault-source.png" loading="lazy" width="1438" height="1600" alt="In Source, the reminder appears below the line about the last ferry." /></a>
  <figcaption>Source shows the reminder between the percent signs.</figcaption>
</figure>
<figure class="guide-figure">
  <a href="/examples/vault-read.png"><img src="/examples/vault-read.png" loading="lazy" width="1438" height="1600" alt="In Read, the next heading, On the water, follows the ferry directions." /></a>
  <figcaption>Read hides the reminder. Both views use the same Markdown file.</figcaption>
</figure>

</details>

<details>
<summary>What happens when I edit a paragraph?</summary>

We edited one paragraph in a test note, first in Live and then in a fresh copy in Source. Both edits preserved the properties, comments and line endings. This Dataview query also kept its original text.

````markdown
```dataview
TABLE file.name
```
````

</details>

## Try one note first

Choose **File → Open…** in Neon Ink and select a Markdown file. This opens one note without adding your vault. Edits still save to that file.

[Open an Obsidian vault](../guides/obsidian-vault.md) · [Choose what agents can access](../agents/access.md)
