# Connect Claude Desktop

Install the extension only if you started setup in a copy of Neon Ink you trust. The extension runs with your Mac account’s permissions. Claude can send notes it reads to its service.

1. Open Neon Ink from Applications. In **Settings → Agents**, choose **Set Up…** beside **Claude Desktop**.
2. Review [library access](access.md) and choose **Connect**. If the server is off or paused, **Start Server and Connect** restores access for all connected apps.
3. Review the extension in Claude. If you trust the source, choose **Install**. **Paired** means Neon Ink has prepared the connection. Only Claude can confirm installation.
4. Ask Claude, “Which libraries can you see through Neon Ink?” Compare the answer with **Library access**.

If your organization [restricts extensions](https://support.claude.com/en/articles/10949351-getting-started-with-local-mcp-servers-on-claude-desktop#h_17d0fb22f8), check with your administrator. You can choose **Disconnect** in Neon Ink while you wait. For the **Code** tab, use [Claude Code setup](other-apps.md#claude-code).

## Why does Claude show a warning?

Neon Ink prepares a [custom extension](https://support.claude.com/en/articles/10949351-getting-started-with-local-mcp-servers-on-claude-desktop#h_398d7e5a26) on your Mac. Claude may tell you that Anthropic hasn’t verified the developer. Anthropic reviews extensions in its [directory](https://support.claude.com/en/articles/10949351-getting-started-with-local-mcp-servers-on-claude-desktop#h_df27ba7397). This copy comes directly from Neon Ink.

Anthropic’s [safety guide](https://support.claude.com/en/articles/13364135-use-claude-cowork-safely) explains what a local extension can do. If you didn’t start setup, cancel the installation.

## Why does Claude ask before reading a note?

Claude can start with **Needs approval** even for read-only tools. You choose when Claude asks. Neon Ink still checks which libraries you’ve shared and where you allow edits.

For fewer prompts in **Manual** mode, open the Neon Ink extension in Claude and find **Tool permissions**. Choose **Always allow** beside **Read-only tools** to let Claude search and read shared notes and comments without asking each time. You can also allow individual tools and leave edits on **Needs approval**.

In **Auto** mode, **Needs approval** can still let a tool run without asking you. If you want to review each edit first, use **Manual** mode or choose **Always ask** for that tool if available. See [how Claude checks with you](https://support.claude.com/en/articles/13345190-get-started-with-claude-cowork#h_c274f6c9b5).

## If Claude stops connecting

Make sure the server is running. The extension follows port changes automatically. Claude keeps its own copy of the helper, so after a Neon Ink update you may need to choose **Manage… → Reconnect** beside Claude Desktop to install the latest copy.

[Disconnect Claude or revoke access](../guides/agent-connection.md#control-or-stop-access)
