# Connect an agent to Neon Ink

Neon Ink uses a local server on your Mac to connect agents to your notes. You can set up an app before sharing a library.

## Set up access

1. Open **Settings → Agents**. Under **Apps**, choose **Set Up…** beside the app you use.
2. [Review library access](agents/access.md). Agent access starts off for each new library. Starting the server restores access to shared libraries for **all connected apps**. An app can send what it reads to its service.
3. Follow the instructions for your app. Keep Neon Ink running while you work.

## Choose your app

- [Connect Codex](agents/codex.md) with the Neon Ink plugin.
- [Connect Claude Desktop](agents/claude-desktop.md) with the extension prepared on your Mac.
- [Connect Claude Code, Cursor, Grok Bot or another app](agents/other-apps.md) with a command or configuration.

## Try the connection

Ask, “Which libraries can you see through Neon Ink?” Compare the answer with **Settings → Agents → Library access**. An empty list is the right result if you haven’t shared a library.

Close the reader window to keep working in the background. Click the Neon Ink drop in the menu bar to open **Inbox** or [pause access](agents/access.md#pause-or-stop-access). Quitting Neon Ink ends the connection.

To check the Markdown your copy of Neon Ink supports, ask a connected agent for the [built-in Markdown guide](../Sources/NeonInkDesktop/MarkdownGuide.md) with `get_markdown_guide`. This reads no notes.

[Try a sample review](guides/sample-review.md) · [Fix a connection](guides/agent-connection.md) · [Use the command line](developers/command-line.md)
