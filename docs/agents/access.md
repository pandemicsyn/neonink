# Choose what agents can access

Each library starts with access off. In **Settings → Agents**, you choose what **all connected apps** can do in each library. An app can send the notes it reads to its service.

## Share a folder

1. Choose **Manage…** beside the library, or **Agent Access…** in its sidebar menu.
2. Choose **Preview files and comments** for example paths and a count of shared threads. [Exclusions…](../guides/libraries.md#exclude-files) lets you leave files out. Changes to exclusions apply as soon as you save them.
3. Choose a permission and review the change before you save.

## Read Only or Read & Write?

| Permission | What agents can do through Neon Ink |
| --- | --- |
| **Off** | The server hides the library from every connected app. |
| **Read Only** | Search and read saved notes, paths, tags, links and shared comments, including resolved threads and earlier quotes. |
| **Read & Write** | Also preview and save changes, move or rename Markdown notes, reply to comments and request review. |

Ask for a [preview before a move](../guides/move.md). A link repair in another note clears approval on that note. Only a person can approve a revision.

## Can an agent read my private notes?

Keep your journal in its own library with access **Off**. In a shared file, agents can read the saved text. Agents can’t read your private **Note** annotations, unsaved edits, favorites, reading history or approvals through Neon Ink.

Neon Ink also skips hidden files and folders, including items hidden in Finder, [excluded paths](../guides/libraries.md#exclude-files), packages and symbolic links.

> An agent with its own file access can still read or edit files independently. Autocomplete, Ask and Write by Voice have [separate settings](../guides/writing-tools.md) and can send note text to a service.

## Pause or stop access

- **Pause** in the menu bar stops access until you resume or reopen Neon Ink. Your choices stay saved.
- To keep the server off across launches, choose **Server Settings…** and turn off **Run the MCP server**.
- Set one library to **Off** to stop sharing it with every app. Switching to **Off** or **Read Only** clears automatic review requests for future saves.

To start Neon Ink when you sign in to your Mac, enable **Launch at Login** in **Settings → Agents → Server Settings…**. If macOS asks, approve it in System Settings.

For a lost token or an app you no longer use, [disconnect or revoke access](../guides/agent-connection.md#control-or-stop-access).
