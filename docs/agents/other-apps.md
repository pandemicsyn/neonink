# Connect other MCP apps

In **Settings → Agents**, [review library access](access.md), then choose **Set Up…** beside the app. All clients on this Mac share the same permissions. Commands use a [saved sign-in](../guides/agent-connection.md#why-neon-ink-uses-keychain).

## Claude Code

For [Claude Code](https://code.claude.com/docs/en/mcp), choose **Copy Command** and run it in Terminal from your project. If Claude Code says `neonink` already exists, choose **Options → Replace Existing Connection**. Copy and run that command from the same project. It replaces only that project’s local `neonink` entry, including any custom settings you added to it.

## Cursor

For [Cursor](https://cursor.com/docs/context/mcp), choose **Copy Configuration**. Add the `neonink` entry under `mcpServers` in `.cursor/mcp.json` in your project. Keep your other servers.

## Grok Bot

In **Settings → Agents**, choose **Set Up…** beside **Grok Bot**, then **Copy Command**. In [Grok Bot](https://docs.grok.com/grok-bot/computer-and-apps) on your Mac, open **Connect apps → Add a custom connector**.

1. Name it **Neon Ink**. Set **Type** to **Command** and **Run on** to **This computer** so it can reach Neon Ink on your Mac.
2. Paste the path into **Command**. In **Arguments**, enter `mcp`. If you use a different port, enter all the arguments shown in Neon Ink.
3. Choose **Add plugin**.

The command gives Grok Bot the same note and review tools as HTTP and uses your saved sign-in. You can leave the URL and header fields alone. If **This computer** is unavailable, check [Grok Bot’s settings for your Mac](https://docs.grok.com/grok-bot/troubleshooting) under **Settings → Computer → Your computer**.

## Other local apps

For another app that can run a local command, choose **Other MCP app → Set Up… → Copy Configuration**. Paste the entry into the app’s MCP settings. If it asks for a server URL instead, see [Connect over HTTP](#connect-over-http).

Restart the app if needed. If you move Neon Ink or change ports, repeat setup.

> **HTTP Setup and Manual Setup include a private token.** Anyone on this Mac with that copy can use your shared libraries. Keep it out of chats, shared project files and version control. Neon Ink clears the clipboard copy after a minute. The pasted token stays valid until you [replace or revoke it](../guides/agent-connection.md#control-or-stop-access).

## Connect over HTTP

For an app on this Mac that accepts [MCP over HTTP](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http), choose **Other MCP app → Set Up… → Options → HTTP Setup**. Choose **Copy Configuration** once and paste it into the app’s private MCP settings. The preview hides the token. The [private copy](#manual-setup) includes the URL and the full `Authorization` header, ready to use.

A URL alone won’t work. If the app can’t send a header, try the local command. A connector running in the cloud can’t reach Neon Ink on your Mac.

## Manual setup

If you prefer to manage the connection yourself, choose **Options → Manual Setup → Copy Configuration**. Keep your other entries.

- **Codex** uses your personal `~/.codex/config.toml`.
- **Cursor** uses your personal `~/.cursor/mcp.json`.
- **Claude Code** can use the connection in [all your projects](https://code.claude.com/docs/en/mcp#user-scope) when you add `neonink` under the top-level `mcpServers` in your personal `~/.claude.json`. Keep the token out of your project’s `.mcp.json`. To connect just one project, use [Copy Command](#claude-code).
