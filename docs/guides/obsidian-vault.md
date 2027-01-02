# Open an Obsidian vault

Neon Ink opens your vault in place. **Edits save to the same files you use in Obsidian.** To try an edit first, open a copy of the folder.

1. Choose **File → Open Obsidian Vault…**.
2. Select the vault and press Return to preview it. If two vaults have the same name, use the parent folder to tell them apart. Choose **Browse…** if yours is missing.
3. Review skipped folders and unavailable files, then choose **Add Library**. Your notes, vault settings and agent permissions stay as they were.

## Follow a wiki link

After indexing, click a [wiki link](links.md) in **Read** or Command-click it in **Live**. Press **⌘[** to return. Dataview and Tasks queries appear as code because Neon Ink doesn’t run Obsidian plugins.

> **Before sharing a vault**, look in Source. Read hides `%% comments %%`, but the saved file still includes them. They appear in search and revision comparisons. Agents with access can read them.

<details>
<summary>A file is unavailable</summary>

Choose **Show in Finder**. Once you can open the file, choose **Check Again**. You can [download files from iCloud Drive](icloud.md) as you open them.

</details>

<details>
<summary>The vault overlaps a library</summary>

Expand **Full paths** to see both locations. If the vault is inside a library, look for its folder in the sidebar. If you can’t see the folder, check the library’s [exclusions](libraries.md#exclude-files). If the vault contains a library, open that library or choose a separate folder.

</details>

<details>
<summary>Line breaks look different</summary>

Read keeps single line breaks in a vault unless you turn on **Strict line breaks** in Obsidian. Reopen the note after changing that setting. In any Markdown library, `<br>` starts a new line, including inside a table cell.

</details>

[Compare Neon Ink and Obsidian](../compare/obsidian.md) · [Choose what agents can access](../agents/access.md)
