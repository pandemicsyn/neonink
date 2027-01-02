# Import notes from Bear

Neon Ink saves Markdown copies in a new folder. Your original backup or export stays untouched. Later edits in Bear won’t update the copies.

Each import can include up to 256 MiB in total and 64 MiB per file. For a larger library, export smaller groups of notes. Each import needs a new folder.

## Preview your notes

1. In Bear on your Mac, choose **File → Backup Notes…**. You can also [export a few notes](https://bear.app/faq/export-your-notes/) to try first. Keep tags during export if you want them in your files.
2. In Neon Ink, choose **File → Import from Bear…**. Click **Choose Export…** and select your `.bear2bk` backup, a TextBundle or a Markdown export. For Markdown with attachments, select the entire export folder.
3. Under **Save in**, choose a location outside the export and your existing libraries. Name a new folder. Archived and trashed notes start out unchecked.
4. Choose **Preview**. Look under **New folder** for the files you expect. Open **Warnings** for duplicate filenames, missing links and [tags that will share a name](../compare/bear.md#two-tags-can-become-one). Review tags with emoji or symbols by hand.

> **Neon Ink skips encrypted notes in a backup.** [Bear keeps them encrypted](https://bear.app/faq/backup-restore/). Keep the originals in Bear. A plain Markdown copy won’t have Bear’s password protection.

## Import the copies

Choose **Back** if you need to change anything, then preview again. Choose **Import** to save the files. The new library opens with agent access off.

Open one note to make sure its photo appears and its links work. Neon Ink leaves links it can’t resolve as they were.

<details>
<summary>My export is too large</summary>

An import can contain up to 20,000 entries. The Markdown text of one note can be up to 4 MiB. A single oversized attachment or note can still prevent a smaller batch from opening.

</details>

<details>
<summary>The files are there, but the library didn’t open</summary>

Look for the new folder in Finder. Choose **Retry Adding Library** to open the existing copies.

</details>

<details>
<summary>Neon Ink couldn’t save the list of imported notes</summary>

Your notes are ready. Choose **Try Again** to save the list that matches each Bear note to its new file. This won’t copy the notes a second time.

</details>

[Compare Neon Ink and Bear](../compare/bear.md) · [Browse tags](tags.md)
