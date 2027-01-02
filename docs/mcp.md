# Connect an agent to Neon Ink

Ask your agent to find the notes from your last trip, turn a few ideas into a weekend plan and send it to your **Inbox**. You can leave a comment beside Saturday’s walk and ask the agent to move it to Sunday. You choose which libraries it can read and where it can make changes.

If you’re new to Neon Ink, [try a review with the Field Notes sample library](install.md#try-your-first-review).

## Set up access

Open **Settings → Agents**. Under **Apps**, choose **Set Up…** beside your app. Turn on the server if prompted. You can start with nothing shared, then [choose a library](#choose-what-to-share) when you’re ready.

Keep Neon Ink running while your agent works. Every connection uses the same server on this Mac, including the [command line](#use-the-command-line). You can close the reader window and click the Neon Ink drop in the menu bar to reopen your **Inbox** or pause access.

The drop dims when access is paused. A dot means an update is available. If you see an exclamation mark, click the drop to see what needs attention.

> If your version shows **Connect an agent app** instead of **Apps**, follow the setup steps in that panel. Versions with **Recently Changed** in the sidebar send every agent edit to **Inbox** automatically.

### Codex

One [plugin](https://developers.openai.com/plugins/build/plugins) works for the Mac app and the command line when they use the same Codex profile. Choose the way you’d like to install it.

- **In the app**, choose **Open in Codex**. Review the plugin and choose **Connect**. If ChatGPT handles Codex links on your Mac, the plugin opens there.
- **In a local Codex chat**, paste the text from **Copy Prompt**. You can read it first under **Options → View Prompt**. It includes the install command and leaves out your token and library names.
- **In Terminal**, choose **Options → Terminal Command → Copy Command** and run it on this Mac.

After connecting, try asking “What all can you do with Neon Ink?” You can also ask Codex to show which libraries you’ve shared or preview a weekend packing list without saving it. You don’t need a project to get started.

Codex keeps a copy of the plugin. Repeat setup if you change the port, still see old prompts or have trouble connecting after a Neon Ink update.

If you already have a working Neon Ink connection in Codex, you can keep it. A manual entry can take precedence over the plugin. If your version of Codex doesn’t support plugins, choose [Manual Setup](#manual-setup).

### Claude Desktop

1. Open Neon Ink from Applications. In **Settings → Agents**, choose **Set Up…** beside **Claude Desktop**.
2. Review the libraries and choose **Connect**. If the server is off or paused, **Start Server and Connect** restores access for all connected apps.
3. Review the extension in Claude. If you trust the source, choose **Install**. **Paired** means Neon Ink has prepared the connection. Only Claude can confirm installation.
4. Ask Claude, “Which libraries can you see through Neon Ink?” Compare the answer with **Library access**.

If your organization [restricts extensions](https://support.claude.com/en/articles/10949351-getting-started-with-local-mcp-servers-on-claude-desktop#h_17d0fb22f8), check with your administrator. You can choose **Disconnect** in Neon Ink while you wait. For the **Code** tab, use [Claude Code setup](#claude-code-cursor-and-other-apps).

#### Why does Claude show a warning?

Neon Ink prepares a [custom extension](https://support.claude.com/en/articles/10949351-getting-started-with-local-mcp-servers-on-claude-desktop#h_398d7e5a26) on your Mac. Claude may tell you that Anthropic hasn’t verified the developer. Anthropic reviews extensions in its [directory](https://support.claude.com/en/articles/10949351-getting-started-with-local-mcp-servers-on-claude-desktop#h_df27ba7397). This copy comes directly from Neon Ink.

The warning is about running software on your Mac. As [item 7 in Anthropic’s safety guide](https://support.claude.com/en/articles/13364135-use-claude-cowork-safely#h_c8a5213df8:~:text=Local%20MCP%20servers%20bundled%20with%20plugins%20and%20desktop%20extensions) explains, a local extension runs with your Mac account’s permissions. Only install it if you started setup in a copy of Neon Ink you trust.

Neon Ink checks your library permissions for each request. Installing the extension leaves private libraries off. Notes Claude reads through the extension can be sent to Claude’s service.

#### Why does Claude ask before reading a note?

Claude can start with **Needs approval** even for read-only tools. You choose when Claude asks. Neon Ink still checks which libraries you’ve shared and where you allow edits.

For fewer prompts in **Manual** mode, open the Neon Ink extension in Claude and find **Tool permissions**. Choose **Always allow** beside **Read-only tools** to let Claude search and read shared notes and comments without asking each time. You can also allow individual tools and leave edits on **Needs approval**.

In **Auto** mode, **Needs approval** can still let a tool run without asking you. If you want to review each edit first, use **Manual** mode or choose **Always ask** for that tool if available. See [how Claude checks with you](https://support.claude.com/en/articles/13345190-get-started-with-claude-cowork#h_c274f6c9b5).

#### If Claude stops connecting

Make sure the server is running. The extension follows port changes automatically. Claude keeps its own copy of the helper, so after a Neon Ink update you may need to choose **Manage… → Reconnect** beside Claude Desktop to install the latest copy.

### Claude Code, Cursor and other apps

- For [Claude Code](https://code.claude.com/docs/en/mcp), choose **Copy Command** and run it in Terminal from your project. If Claude Code says `neonink` already exists, choose **Options → Replace Existing Connection**. Copy and run that command from the same project. It replaces only that project’s local `neonink` entry, including any custom settings you added to it.
- For [Cursor](https://cursor.com/docs/context/mcp), choose **Copy Configuration**. Add the `neonink` entry under `mcpServers` in `.cursor/mcp.json` in your project. Keep your other servers.
- For another app that can run a local command, choose **Other MCP app → Set Up… → Copy Configuration**. Paste the entry into the app’s MCP settings. If it asks for a server URL instead, see [Connect over HTTP](#connect-over-http).

These options use a [saved sign-in](#why-neon-ink-uses-keychain). The command or configuration contains no token. Restart your app if needed. If you move Neon Ink or change the port, repeat setup.

### Grok Bot

In **Settings → Agents**, choose **Set Up…** beside **Grok Bot**, then **Copy Command**. In [Grok Bot](https://docs.grok.com/grok-bot/computer-and-apps) on your Mac, open **Connect apps → Add a custom connector**.

1. Name it **Neon Ink**. Set **Type** to **Command** and **Run on** to **This computer** so it can reach Neon Ink on your Mac.
2. Paste the path into **Command**. In **Arguments**, enter `mcp`. If you use a different port, enter all the arguments shown in Neon Ink.
3. Choose **Add plugin**.

The command gives Grok Bot the same note and review tools as HTTP and uses your saved sign-in. You can leave the URL and header fields alone. If **This computer** is unavailable, check [Grok Bot’s settings for your Mac](https://docs.grok.com/grok-bot/troubleshooting) under **Settings → Computer → Your computer**.

### Connect over HTTP

For an app on this Mac that accepts [MCP over HTTP](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/streamable-http), choose **Other MCP app → Set Up… → Options → HTTP Setup**. Choose **Copy Configuration** once and paste it into the app’s private MCP settings. The preview hides the token. The [private copy](#manual-setup) includes the URL and the full `Authorization` header, ready to use.

A URL alone won’t work. If the app can’t send a header, try the local command. A connector running in the cloud can’t reach Neon Ink on your Mac.

### Manual setup

If you prefer to manage the connection yourself, choose **Options → Manual Setup → Copy Configuration**. Keep your other entries.

- **Codex** uses your personal `~/.codex/config.toml`.
- **Cursor** uses your personal `~/.cursor/mcp.json`.
- **Claude Code** can use the connection in [all your projects](https://code.claude.com/docs/en/mcp#user-scope) when you add `neonink` under the top-level `mcpServers` in your personal `~/.claude.json`. Keep the token out of your project’s `.mcp.json`. To connect just one project, use [Copy Command](#claude-code-cursor-and-other-apps).

Both **Manual Setup** and **HTTP Setup** include the token in a single copy. Anyone with that copy on this Mac can use your shared libraries. Keep it out of chats, shared project files and version control. Neon Ink clears its copy from the clipboard after one minute. The token you pasted stays valid until you [replace or revoke it](#control-or-stop-access).

### Sign-in and connection checks

Ask your app, “Use Neon Ink to list my shared libraries.” This checks the connection without opening a note. If you haven’t shared a library yet, the list will be empty.

Where available, choose **Options → Check Connection** before asking. This shows whether a request reached Neon Ink. **Activity** shows the name the app supplied. Some apps leave it out or use a generic name. You don’t need to install a skill to see requests.

#### Why Neon Ink uses Keychain

Other apps on your Mac can reach the server’s address. Neon Ink checks a private code called a token before it shares anything. It keeps the token in your Mac’s Keychain so you can quit and reopen the app without setting up every connection again.

For the Codex plugin and local commands, Neon Ink signs in a small program called a helper. It saves a copy of the token in Keychain for this port. That keeps the token out of the setup prompt. You don’t need to install the command-line tool. **Any app that can run a signed-in helper can use the libraries you share.** The Claude Desktop extension has its own helper and a separate sign-in. It uses the same library permissions.

#### If macOS asks for your password

A [Keychain prompt](https://support.apple.com/guide/keychain-access/if-youre-asked-for-access-to-your-keychain-kyca1243/mac) means an app is asking macOS to use a saved sign-in. Check which app is asking. If you don’t recognize the request, choose **Deny**. Never paste your Mac password into a chat or an agent’s settings.

You usually won’t need to enter a password each time. If you allowed access just once, macOS can ask again. If prompts keep coming back, make sure your login keychain is unlocked and reopen Neon Ink from Applications. If an app still can’t connect, repeat its setup from that copy. For Claude Desktop, use **Reconnect**.

### Choose what to share

New libraries start **Off**. All connected apps, including Claude Desktop, share the same permissions. These controls apply to [what agents can do through Neon Ink](#what-agents-can-access).

1. Choose **Manage…** beside a library or **Agent Access…** in its sidebar menu.
2. Choose **Preview files and comments** to see example paths and a count of shared threads before you grant access. **Exclusions…** lets you leave files out. Changes to exclusions take effect as soon as you save them.
3. Choose **Read Only** to let agents consult documents or **Read & Write** to also allow edits, moves, renames, replies and review requests. Check the proposed change, then save.

With **Read & Write**, turn on **Send every agent edit to Inbox** if you want a review request for every changed save through Neon Ink. Only you can resolve threads or approve revisions.

If a different folder takes the shared folder’s place, Neon Ink blocks agent access. Check **Settings → Agents** or the library’s sidebar menu to see why.

## Use the command line

An agent with shell access can use the same tools without configuring an MCP client. Keep Neon Ink running and enable the server and library permissions as described above.

1. Open **Settings → Agents → Command Line** and choose **Install neonink**. This adds a link in `~/.local/bin` or repairs a link to a previous Neon Ink installation. It leaves unrelated files alone. Add that folder to your shell’s PATH with `export PATH="$HOME/.local/bin:$PATH"`. If you changed the server port, set `NEON_INK_MCP_PORT` to the same number.
2. Choose **Save Sign-In**. Neon Ink checks the connection and saves the sign-in in Keychain for this port. If you already set up the Codex plugin or a local command on this port, you can skip this step.
3. Run `neonink doctor` to check the connection and `neonink libraries --json` to see the shared libraries. Use an unambiguous library name or its UUID followed by a colon and a relative path.

For automation, `NEON_INK_MCP_TOKEN` takes precedence over the saved token. Keep it out of shell history and version control. Run `neonink auth logout` to forget the helper’s sign-in for this port. Choose **Save Sign-In** once to reconnect apps that rely on it. Existing copies of the token still work until you [replace or revoke it](#control-or-stop-access). To remove the command, remove the link at `~/.local/bin/neonink`.

### Give an agent the skill

Run `neonink skill` to print a complete Markdown skill with YAML front matter. It works offline. Save it as `SKILL.md` in your agent’s neonink skill folder, or have a short skill tell the agent to run `neonink skill` each time so the instructions stay current.

### Check Markdown support

In 1.0 beta 23 or later, run `neonink markdown` offline or call `get_markdown_guide` with no arguments through MCP. Both return the [Markdown authoring guide](../Sources/NeonInkDesktop/MarkdownGuide.md) built into that version. Use the MCP result if the app and helper differ. With `neonink markdown --json`, the guide is in the `markdown` field.

### Try a revision

Use `neonink --help` for the command list or `neonink update --help` for one command. For example, replace the sample library and path below with a shared plan.

```sh
neonink search "migration" --json
DOC="Work:plans/migration.md"
neonink outline "$DOC" --json
```

Set `ID` to the section ID from the outline. It already includes the document revision. Prepare `section.md` with the replacement heading and its entire contents, including any nested sections.

```sh
neonink section "$DOC" --id "$ID" --json
neonink update "$DOC" --section "$ID" --stdin < section.md
```

Review the preview. To save, repeat the update with `--apply`. The same rule applies to `create` and `replace`. The update and replace commands reject blank input to protect against an empty pipe. Only when you need a person’s attention, use `neonink review "$DOC" --revision "$REV"` with the saved `resulting_revision` as `REV`. Replies and review requests take effect immediately. On conflict, read the new outline and prepare a new preview.

| Task | Commands |
| --- | --- |
| Find documents | `libraries`, `list`, `tags`, `search` |
| Read and navigate | `metadata`, `outline`, `read`, `section`, `backlinks` |
| [Move or rename a note](#move-or-rename-a-note) | `move` |
| Revise and review | `create`, `update`, `replace`, `comments`, `reply`, `review` |

For `read_section` and `update_section`, pass the `section_id` from the current outline. The ID identifies the section and the exact version of the file. If the file changes, get a fresh outline before trying again.

For exact MCP arguments, run `neonink tools`, `neonink schema update_section` or `neonink call search --json '{"query":"rollback"}'`. The generic `call` also accepts `--stdin` for one JSON object. It forwards arguments directly, including `"preview": false` for a save.

Use `--message=--help` to pass text starting with two hyphens. Without `--json`, `read` and `section` print the saved text.

With `--json`, tools print the structured MCP payload to stdout and errors go to stderr as JSON. If the server lacks expected tools, `neonink doctor --json` prints a report listing `missing_tools` to stdout, writes a JSON `service_unavailable` error to stderr and exits with code 69. Exit codes are 64 for invalid input, 66 for missing items, 69 for unavailable services, 75 for conflicts, 77 for access errors and 1 for other failures. Check [`review_queued` and `review_warning`](#did-the-save-reach-inbox) after saving. If the file changed again before it reached Inbox, read it again before asking for review. Don’t repeat a successful save. If you see `outcome_unknown`, check what changed before retrying.

## Try a review

Use [Field Notes for your first review](install.md#try-your-first-review) or start with a scratch library containing a Markdown plan. Ask your agent to find the rollout heading, read its section and preview a change. Review the diff before asking the agent to save with `preview` set to `false`. A section replacement includes the heading. If the file changes in the meantime, read the new revision and prepare a fresh preview.

By default, agent saves stay out of your **Inbox**, including in previously shared libraries. Ask the agent to call `request_review` when a revision needs your attention. Turning off automatic requests leaves existing requests in place. Previews, unchanged or failed writes and your own edits stay out of your **Inbox**.

Open **Changes** (⇧⌘R) to see the latest changes on disk alongside up to 1,000 recent agent saves through Neon Ink. Edits with the same agent name and session reference appear together, even across libraries. Expand a session to see its files. Saves without a session appear separately. The client supplies names and session details, and Neon Ink can’t verify them. Changes made directly on disk have no author label.

Neon Ink keeps a record of each agent save without keeping a copy of the file for each edit. **Compare with Last Read Version** compares the current file with the earlier version you read, when available. Opening or comparing a file leaves review and approval decisions to you.

If an agent writes a Markdown file or standalone HTML file directly to disk inside a `read_write` library, it can call `request_review` with the current `expected_revision` to submit that revision. Neon Ink keeps one pending entry per document in your **Inbox**. Calling `request_review` after saving can add optional `meta` details without creating a duplicate item. Once the request appears in your **Inbox**, editing the file without requesting review again leaves the entry labeled **Modified since submission**.

Open your **Inbox** with the [keyboard shortcut](accessibility.md#reader-shortcuts) `⇧⌘I` or from the menu bar. The sidebar shows **Inbox** while a request is pending or the pane is open. Choose **Reviewed** there to revisit past requests. HTML files saved with `create_document` or `replace_report` follow the same loop. Keep HTML files self-contained because previews block network access. JavaScript runs by default when a person opens the file or a revised version. Only the person using Neon Ink can change the setting or approve a revision.

1. **Annotate a passage.** Choose **Read** in `plans/migration.md`. Select a passage there or in an HTML preview such as `reports/benchmark.html`. In **Review** (`⌥⌘R`), choose **Note** to keep a note on this Mac or **Comment** to ask for rollback steps or a latency breakdown. The shortcut `⌥⌘N` starts a private note. Check the quote and audience before choosing **Share with Agents**. When access is off, **Save for future sharing** makes the comment available once access is enabled. Agents see the shared quote and thread messages through `get_comments`.
2. **Let the agent reply.** The agent calls `get_comments` to read shared threads on the document and answers with `reply_to_comment` using the current `expected_revision`.
3. **Revise safely.** When edits are needed, the agent reads the current revision, updates the Markdown section with `update_section` or replaces the entire HTML file with `replace_report`, and can reply against the new `resulting_revision` to note what changed. If you are editing that Markdown file in **Live** or **Source** when an agent saves, Neon Ink keeps your unsaved changes on this Mac and shows them beside the saved file in **Diff**. Choose **Edit Text** to revise your text so neither edit is lost.
4. **Compare, resolve and approve.** Ask the agent to request review of the saved revision to return it to your **Inbox**. In **Review**, choose **Compare with Review Version** to inspect the changes since your pinned revision, inspect replies, resolve or reopen the thread and approve that exact revision in Neon Ink. Opening a document, marking it reviewed, resolving a thread and approving a revision are separate decisions. Approval is human-only and bound to the exact revision (content hash and generation), so any later edit clears only approval while resolved threads stay resolved.

## Control or stop access

- **Close the reader** to keep working in the background. **Pause** stops access until you resume or reopen Neon Ink. Your permissions stay saved. To keep the server off across launches, choose **Server Settings…** and turn off **Run the MCP server**.
- **Turn off a library** to remove it for every client. Removing or reconnecting a library also clears its grant. A folder whose identity changes needs a new grant.
- **Disconnect** under **Claude Desktop → Manage…** ends the extension’s pairing. You can also remove the extension in Claude. A separate manual connection still works with the general token.
- **Replace Token…** in **Server Settings…** cuts off every copy of the general token. Claude Desktop stays paired. Choose **Command Line… → Save Sign-In** to reconnect apps using the helper. For manual connections, copy a fresh configuration into each app you want to keep.
- **Revoke & Turn Off…** stops everyone, disconnects the extension and removes the server token from Keychain. If removal fails, unlock your keychain and choose **Revoke Again**. Copies saved in other apps will no longer work once revocation succeeds.
- **Launch at Login** is optional in the installed app. Check System Settings if macOS requires approval.
- **Activity** shows recent requests and active subscriptions in this app session. Entries distinguish previews from saved edits, new review requests from duplicates and tool errors from successful HTTP exchanges. Client names are self-reported. The log keeps up to 100 entries in memory and omits arguments, file contents, comment bodies and tokens.

## What agents can access

Each library starts **Off**. While the server is running, every connected client gets the same library grants. That includes the paired Claude Desktop extension and any client with the current bearer token. Replacing the token doesn’t change library grants. Pausing the server, turning it off or quitting Neon Ink stops new connections.

| Library setting | What an agent can do through Neon Ink |
| --- | --- |
| **Off** | The library is hidden from the catalog and search. Knowing its ID or a file’s path gives no access. |
| **Read Only** | List and search Markdown and HTML documents, read saved source, see revisions and backlinks, read Markdown sections and read shared comments, including resolved threads. |
| **Read & Write** | All of the above, plus preview or save new documents, move and rename Markdown notes, update a Markdown section, replace an HTML file, reply to a shared thread and request review of a saved revision. |

With **Read Only**, an agent can find notes by tag. With **Read & Write**, it can also add a tag such as `#Travel/Iceland` while editing a Markdown section. Ask for a [preview](#move-or-rename-a-note) before moving or renaming a Markdown note. For folders and deletions, use Neon Ink or Finder.

**What you share.** The catalog includes the library name, ID and grant. Document results can include relative paths, titles, sizes, modification dates, revisions, tags, aliases, links and excerpts. A [shared thread](#shared-comments) includes the quoted text, messages and resolution status. Its quote may still contain text removed from the current file. Archived threads stay hidden until you restore them.

**What stays private.** MCP skips hidden files and folders, including items hidden in Finder, as well as excluded paths, packages and symbolic links. It does not expose library root paths, private notes, favorites, unsaved changes, reading history, saved comparisons, approval records, Inbox status, caches or credentials. Neon Ink saves Markdown files automatically. Clients with access to that library can read saved changes and shared comments. Private recovery copies stay on this Mac.

**What you decide.** Only a person can start, reattach, resolve, reopen or restore a thread, mark a submission reviewed, approve a revision or change a library’s grant. Each writable library has its own automatic review setting. Switching to **Read Only** or turning off access clears it. A preview, an unchanged save or a reply leaves the Inbox alone. Even a preview requires **Read & Write**.

These settings govern Neon Ink’s MCP server. A client with separate filesystem access can still read or change files directly, even with MCP off. Direct edits stay out of your Inbox unless a client with **Read & Write** submits the saved revision with `request_review`.

## HTTP and notifications

In **Settings → Agents → Server Settings…**, you can check the URL and port. The default is `http://127.0.0.1:7483/mcp`. If the port is busy, choose another from 1024 to 65535. HTTP clients send `Authorization: Bearer <token>`.

Neon Ink serves one endpoint on IPv4 loopback. It checks the host, origin and bearer token. Each POST contains one JSON-RPC request with protocol metadata and returns either a JSON response or a request-scoped server-sent event stream. It needs no session bootstrap. Clients that start with the older `initialize` handshake can run `neonink mcp` over stdio. The command forwards the same tool calls to this endpoint. Live change notifications require HTTP. See [how connections work](architecture.md#agent-connections) for the sign-in and transport details.

To verify the endpoint directly, run the following command in a shell where the token is already available. Adjust the port if you changed it.

```sh
printf 'Authorization: Bearer %s\n' "$NEON_INK_MCP_TOKEN" | \
  curl --fail-with-body --silent --show-error --noproxy '*' http://127.0.0.1:7483/mcp \
    --header @- \
    --header 'Content-Type: application/json' \
    --header 'Accept: application/json, text/event-stream' \
    --header 'MCP-Protocol-Version: 2026-07-28' \
    --header 'Mcp-Method: server/discover' \
    --data '{"jsonrpc":"2.0","id":1,"method":"server/discover","params":{"_meta":{"io.modelcontextprotocol/protocolVersion":"2026-07-28","io.modelcontextprotocol/clientCapabilities":{}}}}'
```

Set `Mcp-Method` to match the JSON-RPC method. For `tools/call`, set `Mcp-Name` to the tool name. For `resources/read`, use the resource URI. Keep the protocol version in the header and body identical.

The `neonink://libraries` resource lists the currently shared libraries. Subscribe by sending a `subscriptions/listen` POST with the following body and matching headers.

```json
{
  "jsonrpc": "2.0",
  "id": 2,
  "method": "subscriptions/listen",
  "params": {
    "_meta": {
      "io.modelcontextprotocol/protocolVersion": "2026-07-28",
      "io.modelcontextprotocol/clientCapabilities": {}
    },
    "notifications": { "resourceSubscriptions": ["neonink://libraries"] }
  }
}
```

After `notifications/subscriptions/acknowledged`, keep the stream open. On `notifications/resources/updated`, read the catalog again. Closing the stream cancels that subscription. Reconnect and read the current catalog after a restart. This feed covers library sharing changes. Shared comment activity and revision approvals do not emit subscription events.

The HTTP request limit is 4 MiB. Tool input limits include 2 MiB of UTF-8 content, 16 KiB (16,384 bytes) for a comment reply body, 1,024 bytes for a path or path prefix and 512 bytes each for a query or section ID. Returned comment quotes cap at 4 KiB and returned comment message bodies cap at 32 KiB. Each file write defaults to preview, and committing a file edit requires setting `preview` to `false`.

## Tools

Ask your agent to run `tools/list` to see which tools and arguments your app supports. Saving changes, replying to comments and requesting review require a `read_write` grant. For web research, connect a separate research tool to your agent. Neon Ink keeps [Exa searches and previews](features.md#use-exa-for-previews) in the app.

Starting a thread, resolving or reopening it, reattaching an anchor and approving a revision remain human decisions in Neon Ink.

All wire names and fields use `snake_case`. Omit unused optional fields. A client that checks the schema may reject `null`. The server treats `library_id: null` in `search` and `list_tags` as an omitted filter, so both tools can return results from all shared libraries. To limit results to one library, supply its UUID. For writes, `preview: null` defaults to `true`.

Unknown fields, missing or null required arguments and malformed UUIDs return `invalid_arguments`. `library_id` and `thread_id` are UUID strings, `path` is a forward-slash relative path inside the library (no leading `/`, `~`, `\`, `.`, `..` or control characters), and `revision` and `expected_revision` are lowercase 64-character SHA-256 hex digests of the actual file bytes.

### Read and discovery tools

| Tool | Required arguments | Optional arguments | Purpose |
| --- | --- | --- | --- |
| `get_markdown_guide` | None | None | Returns the installed Markdown reference in `markdown` without reading library files. |
| `list_libraries` | None | None | Lists explicitly shared libraries (`library_id`, `display_name` and `access_level` set to `read_only` or `read_write`). |
| `list_documents` | `library_id` | `path_prefix`, `format`, `limit`, `offset` | Lists Markdown and HTML documents in one shared library. Files in iCloud can appear without a revision. `incomplete: true` means some entries were unavailable. `truncated` only describes pagination. |
| `list_tags` | None | `library_id`, `prefix`, `limit`, `offset` | Lists nested Markdown tags and document counts in one shared library or all shared libraries. |
| `search` | `query` | `library_id`, `path_prefix`, `format`, `limit` | Searches local documents by text and tags. Use a relative folder such as `Trips/` to narrow the search. |
| `get_metadata` | `library_id`, `path` | None | Checks availability and returns details about the saved document without sending its body. |
| `get_outline` | `library_id`, `path` | None | Returns the document format and current `revision`. Markdown outlines include headings, occurrence counts, byte ranges and revision-bound `section_id` values. HTML has an empty section list. |
| `read_document` | `library_id`, `path` | `max_bytes` | Reads document text and returns its current `revision`, `byte_count` and `truncated` flag. |
| `read_section` | `library_id`, `path`, `section_id` | None | Reads one Markdown section (heading through nested content up to the next same-or-higher heading). |
| `get_backlinks` | `library_id`, `path` | `limit` | Lists locally available documents in the shared library that link to the target document. |
| `get_comments` | `library_id`, `path` | `include_resolved` (default `true`), `limit` (default `50`), `offset` (default `0`), `max_messages_per_thread` (default `50`) | Lists explicitly shared comment threads anchored to a Markdown or HTML document with current `revision` and bounded messages. |

**Find notes by tag.** Try `tag:travel -tag:archived blue hour` to find travel notes about blue hour and skip archived ones. A parent matches descendants, so `tag:travel` finds `#Travel/Iceland`. Combine `tag:travel tag:photo` to require both. Use `is:untagged` for documents without tags, including HTML. Search for `"tag:travel"` in double quotes to find those literal words. Tag-only matches have an empty snippet and no line or section target.

Search also accepts [task, attachment and date filters](features.md#tags-and-smart-collections) such as `has:task -has:attachment modified:7d` within the same shared libraries and paths.

`list_tags` reads inline tags and YAML `tags` from saved Markdown. Each row in `tags` has a normalized `path` and a `document_count`. A file tagged with both `#Travel/Iceland` and `#Travel/Norway` counts once under `travel`. Results sort by path. Use a case-insensitive `prefix` such as `tra` or `travel/` (up to 512 UTF-8 bytes). The response includes `total_count` before pagination. Set `limit` from 1 to 500 (default 100) and `offset` from 0 to 100,000 (default 0).

For both tools, `incomplete: true` means some files could not be checked. `truncated: true` means more results matched than the page could show. Both can be true at once.

**Backlinks.** `get_backlinks` checks Markdown and HTML links, wiki links, aliases and note embeds. It skips ambiguous targets. A Markdown link without an extension can match `.md`, `.markdown`, `.mdown` or `.mkd`. The response includes `target_revision` and each source’s `source_revision`. The first match still supplies `link_text` and `context`. Each source lists up to 16 occurrences in `references`, with `raw_href`, a one-based `line` (zero if unknown), nearby text and any `fragment`. Check `references_truncated` for shortened details and `truncated` for omitted documents. Either limit or a skipped, unavailable source sets `incomplete`. Aliases are available only from readable notes.

**Check one file.** Pass the `library_id` and relative `path` from a search result to `get_metadata`. For a local file it returns the saved revision, title, size in bytes, modification date, tags and aliases. The response omits the body, arbitrary YAML fields and private app data. A Markdown result can include a `note_url` to share with the reader, such as a link to a plan that needs their attention. The link works on a Mac with that library connected. The tool never opens a window.

Metadata uses the same 2 MiB input limit as a document read. A title can take up to 1,024 UTF-8 bytes. Results include up to 256 tags and 64 aliases. Check `truncated` for shortened results. HTML files have empty tag and alias lists.

**iCloud Drive.** Agent tools never request a download. `list_documents` and `get_metadata` report `availability` as `local`, `cloud_only` or `downloading`. Only local files have a revision. Trust the size and modification date in a listing only for local files. Otherwise macOS may report details of a placeholder. For files still in iCloud, `get_metadata` omits content details, including tags and aliases. Reading a cloud-only note, checking or replying to its comments, moving it, updating it or requesting a review returns `service_unavailable`. Open it in Neon Ink, let it download and retry. If the file is already known to exceed the tool’s size limit, the call returns `payload_too_large` instead. Creating a new file at the same path returns `conflict` without a revision. Tag discovery, search and backlinks skip unavailable sources. Sharing a library never gives an agent permission to overwrite an offloaded file.

### Write and review tools (`read_write` grant required)

| Tool | Required arguments | Optional arguments | Format scope |
| --- | --- | --- | --- |
| `create_document` | `library_id`, `path`, `content` | `preview` (default `true`), `meta` | Markdown or HTML (create only, conflicts if file exists). |
| `move_document` | `library_id`, `path`, `destination_path`, `expected_revision` | `preview` (default `true`), `preview_id` (required to commit), `allow_unrepaired_links` (default `false`), `meta` | [Move or rename one Markdown note](#move-or-rename-a-note) in the same library. |
| `update_section` | `library_id`, `path`, `section_id`, `content` | `preview` (default `true`), `meta` | Markdown only. Replaces the section including its heading line. |
| `replace_report` | `library_id`, `path`, `expected_revision`, `content` | `preview` (default `true`), `meta` | HTML only (`.html`, `.htm`). Replaces the complete file atomically. |
| `request_review` | `library_id`, `path`, `expected_revision` | `meta` | Markdown or HTML. Checks the current bytes. A new request or added details can return `created: true`. Repeated requests for the same revision leave at most one pending entry and never reopen a reviewed revision. |
| `reply_to_comment` | `library_id`, `path`, `expected_revision`, `thread_id`, `body` | None | Markdown or HTML. Appends an `agent` reply to an existing shared thread after verifying `expected_revision`. Leaves document bytes and **Inbox** unchanged. |

### Move or rename a note

Ask your agent to “Preview moving `Inbox/Day one.md` to `Trips/Arrival.md` and show me which links would change.” To rename a note in place, keep the folder and change just the filename. Use the same extension and an existing folder in the same writable library. Neon Ink won’t overwrite another file, move folders, delete notes or move notes between libraries through MCP.

1. Get the current `revision` from `get_metadata`. Pass it as `expected_revision` to `move_document` with the original `path` and the new `destination_path`. Both paths start at the library folder. Leave `preview` on.
2. Check `link_changes`. Each row shows the referring note, the link and whether it would break or point somewhere else. Neon Ink will apply each listed `replacement` to the referring note. Links without a replacement need attention. For instance, a relative link inside the moving note may stop working in its new folder. `skipped_count` reports items Neon Ink couldn’t check. An incomplete scan turns off automatic repairs.
3. If `requires_link_consent` is true, review the risk with the person who requested the move. Only include `allow_unrepaired_links: true` if they agree to leave those links unchecked or unrepaired.
4. To save, repeat the request with `preview: false` and the returned `preview_id`. If the files or permissions changed, start with a fresh read and preview. If Neon Ink reports a conflict, check for unfinished edits, pending review requests or an occupied destination.

For the command line, set `DOC` to the library and path. Run `metadata` first and set `REV` to the `revision` it returns before running `move`.

```sh
DOC="Work:Inbox/Day one.md"
neonink metadata "$DOC" --json
neonink move "$DOC" --to "Trips/Arrival.md" --revision "$REV" --json
```

After reviewing the preview, set `PREVIEW_ID` to its `preview_id` and save the approved move.

```sh
neonink move "$DOC" --to "Trips/Arrival.md" --revision "$REV" --apply --preview-id "$PREVIEW_ID" --json
```

When `applied` is true, use `destination_path` from now on. The note’s contents, `resulting_revision` and approval stay the same. Its comments and reading position follow it. The move appears in **Changes**. Only saved link repairs create new revisions and can trigger automatic review. Look in `repairs` for their revisions and review status. If `remaining_repairs` lists files, the note already moved. Check those files individually and leave the move alone.

### Did the save reach Inbox?

A successful save and a review request have separate results. Previews leave out both `review_queued` and `review_warning`.

- **Queued.** `review_queued` is `true`. Neon Ink accepted the request. If the file changes before delivery, Neon Ink can drop the stale request. Reread the file and call `request_review` only if you want the current revision reviewed. Don’t repeat the save.
- **Quiet or unchanged.** `review_queued` is `false` with no warning. The save didn’t queue a request.
- **Saved with a warning.** `applied` is `true` and `review_queued` is `false`. Read `review_warning`. If the file changed again, reread it before requesting review. For other delivery failures, call `request_review` with the returned `path` and use `resulting_revision` as `expected_revision`. Don’t write the file again.

Tool annotations set `destructiveHint` to `true` on `move_document`, `update_section` and `replace_report` because they can change existing paths or content. Additive tools (`create_document`, `request_review` and `reply_to_comment`) and all read-only tools set `destructiveHint` to `false`.

### Submission metadata (`meta`)

`create_document`, `move_document`, `update_section`, `replace_report` and `request_review` accept an optional `meta` tool argument inside `params.arguments`. This is separate from the JSON-RPC protocol `params._meta` object.

| Field | Type | UTF-8 byte limit | Purpose |
| --- | --- | --- | --- |
| `meta.title` | string (optional) | 160 | Short summary shown on the Inbox submission. |
| `meta.message` | string (optional) | 1,000 | Note explaining what changed or what to review. |
| `meta.agent` | string (optional) | 80 | Self-reported agent name. |
| `meta.session` | object (optional) | None | Originating agent chat reference. |
| `meta.session.provider` | string (required in session) | 64 | Provider identifier (for example `codex` or `claude-code`). |
| `meta.session.id` | string (required in session) | 256 | Originating chat identifier or UUID from the agent app or CLI. |

Include `meta.session` only when you know both the provider and the original chat ID. In the CLI, use `--session-provider` and `--session-id` together or omit both. Keep transcripts and secrets out of these details.

For the same revision, you can update the title, message or agent independently. Omitting the session keeps the previous one. A new session replaces both values together. An automatic submission can fill in missing details but can’t replace a session you supplied in an explicit review request.

When `request_review` returns `created: false`, Neon Ink already has the submission. The `status: "pending"` field is kept for compatibility. It doesn’t tell you whether the person has reviewed the revision. Repeating the same request leaves a reviewed revision out of the pending **Inbox**.

Neon Ink stores `meta` in local app storage outside your library folders and treats every field as self-reported context. It never automatically launches external applications or executes shell commands from `meta`. For an existing request, a follow-up `request_review` call for that revision can add `meta` fields to the existing pending entry without creating a duplicate item.

- **`codex`.** Neon Ink builds a `codex://threads/<uuid>` link from the thread UUID in `session.id` ([Codex app commands](https://developers.openai.com/codex/app/commands/)).
- **`claude-code` or `claude`.** A UUID in `session.id` enables a copy-only `claude --resume <uuid>` command ([Claude Code CLI reference](https://code.claude.com/docs/en/cli-reference)).
- **Other providers.** Neon Ink offers copying `session.id` only.

`meta.session.id` accepts up to 256 UTF-8 bytes as a UUID or an ASCII identifier starting with a letter or digit and using only letters, digits, `-`, `.` and `_`. `meta.session.provider` uses the same ASCII identifier shape up to 64 UTF-8 bytes. A partial session, invalid identifier or extra field such as `url` returns `invalid_arguments`. Values over the byte limits return `payload_too_large`.

The following `request_review` arguments use synthetic IDs to show a Codex submission with a title, note and thread link.

```json
{
  "library_id": "11111111-1111-4111-8111-111111111111",
  "path": "plans/migration.md",
  "expected_revision": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
  "meta": {
    "title": "Add rollback steps to migration plan",
    "message": "Added staged rollback steps and verification checks after the rollout section.",
    "agent": "Codex",
    "session": {
      "provider": "codex",
      "id": "22222222-2222-4222-8222-222222222222"
    }
  }
}
```

For a Claude Code session, you can leave out the title, message and agent.

```json
{
  "meta": {
    "session": {
      "provider": "claude-code",
      "id": "33333333-3333-4333-8333-333333333333"
    }
  }
}
```

A content preview includes a diff and the proposed `resulting_revision`. For `create_document`, `previous_revision` is `null`. This `update_section` preview shows both revisions with shortened digests.

```json
{
  "library_id": "11111111-1111-4111-8111-111111111111",
  "path": "plans/migration.md",
  "format": "markdown",
  "applied": false,
  "preview": true,
  "previous_revision": "aaaa...aaaa",
  "resulting_revision": "bbbb...bbbb",
  "diff": "--- plans/migration.md\n+++ plans/migration.md\n...",
  "byte_count": 1024
}
```

### Shared comments

`get_comments` and `reply_to_comment` operate on explicitly shared comment threads attached to Markdown or HTML documents. Every call verifies library access, root folder identity, exclusions, symlink containment and the canonical relative path before reading stored comments and again before returning results.

#### Access and write versus reply

- **Off.** Keeps a library hidden from MCP and returns `access_denied` for all document and comment calls.
- **Read Only (`read_only`).** Allows `get_comments` alongside read and discovery tools. Calling `reply_to_comment` returns `write_access_required`.
- **Read & Write (`read_write`).** Allows `get_comments`, `reply_to_comment`, file writes and `request_review`.
- **Replying versus writing.** `reply_to_comment` appends one `agent` message to an existing shared thread in local app storage. It commits immediately with no `preview` flag or `meta` argument, leaves file bytes untouched and creates no **Inbox** entry. Content edits (`create_document`, `update_section` and `replace_report`) default to preview mode, accept optional `meta`, update files atomically when `preview` is `false` and request review automatically only if you turn on **Send every agent edit to Inbox**.

#### What stays local and human-only

Shared comment threads live in local app storage outside your library folders, separated from private notes. Private notes, unshared highlights, unsaved edits, revision approval state, thread resolution timestamps, surrounding anchor context (`prefix`, `suffix`, UTF-16 ranges and anchor surface kind), host paths, excluded paths and unshared libraries stay local and never appear in MCP responses, even with a `read_write` grant.

When Neon Ink observes a deletion, it archives the document’s shared threads. An agent cannot read or reply to them, even if the original file returns to the same path. A reviewer can restore them from **Review** after Neon Ink verifies the restored revision.

Starting a comment thread, choosing which quotes and notes to share, resolving or reopening a thread, reattaching a missing or ambiguous quote and granting or revoking exact-version approval stay human-only actions in Neon Ink. Every reply posted through `reply_to_comment` records `author` as `agent` and preserves the thread’s current `is_resolved` state.

#### Reading threads and pagination (`get_comments`)

Pass `include_resolved` as `false` to list only unresolved threads (default `true`). Matching threads are sorted by earliest message timestamp ascending, with lowercase `thread_id` as tie-breaker, and paged with `limit` (1 to 100, default 50) and `offset` (0 to 100,000, default 0). Use `max_messages_per_thread` (1 to 100, default 50) to cap how many recent messages each thread includes.

The response returns `library_id`, canonical `path`, `format` (`markdown` or `html`), current `revision`, `threads`, `total_count`, `limit`, `offset`, `has_more` and `truncated`. `truncated` is `true` when `has_more` is `true` or when any returned quote, message list or message body was capped. Each thread includes `thread_id`, `anchor` (containing only `quote`, capped at 4 KiB UTF-8, and `anchored_revision`), `is_resolved`, `messages` (up to `max_messages_per_thread` most recent messages in chronological order), `message_count` and `messages_truncated`. Each message includes `message_id`, `author` (`human` or `agent`), `body` (capped at 32 KiB UTF-8) and an ISO-8601 `created_at` timestamp.

The following `get_comments` arguments fetch open threads on a Markdown plan with synthetic IDs.

```json
{
  "library_id": "11111111-1111-4111-8111-111111111111",
  "path": "plans/migration.md",
  "include_resolved": false,
  "limit": 20,
  "offset": 0,
  "max_messages_per_thread": 10
}
```

A `get_comments` response returns the live file revision, bounded thread context and pagination fields.

```json
{
  "library_id": "11111111-1111-4111-8111-111111111111",
  "path": "plans/migration.md",
  "format": "markdown",
  "revision": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
  "threads": [
    {
      "thread_id": "44444444-4444-4444-8444-444444444444",
      "anchor": {
        "quote": "Rollout uses staged blue-green cutover.",
        "anchored_revision": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
      },
      "is_resolved": false,
      "messages": [
        {
          "message_id": "55555555-5555-4555-8555-555555555555",
          "author": "human",
          "body": "How do we roll back if the cutover fails?",
          "created_at": "2026-07-28T14:20:00Z"
        }
      ],
      "message_count": 1,
      "messages_truncated": false
    }
  ],
  "total_count": 1,
  "limit": 20,
  "offset": 0,
  "has_more": false,
  "truncated": false
}
```

#### Replying and conflicts (`reply_to_comment`)

`reply_to_comment` requires `library_id`, `path`, `expected_revision`, `thread_id` and a non-blank `body` without NUL bytes up to 16 KiB (16,384 UTF-8 bytes). Leading and trailing whitespace is trimmed on save. Each thread holds up to 200 messages, including the original comment. Once the thread is full, a reply returns `payload_too_large` and leaves the thread unchanged.

Neon Ink checks `expected_revision` against the live file and rechecks server state, write access, root identity, exclusions, canonical path and live file bytes inside the store lock right before saving. If the document changed on disk, the call returns `conflict` with `current_revision` so the agent can reread the document and threads before retrying. Omitting `thread_id` or supplying a malformed UUID returns `invalid_arguments`. A valid UUID that doesn’t identify a shared thread on this document returns `not_found` without disclosing whether the thread exists elsewhere.

A successful call returns `library_id`, canonical `path`, `format`, the verified `revision`, the updated `thread` (with up to 50 recent messages) and the appended `reply` message. As with `get_comments`, `truncated` is `true` if Neon Ink shortened a quote or message body or omitted older messages. The following `reply_to_comment` arguments answer a question on an HTML benchmark report using synthetic IDs.

```json
{
  "library_id": "11111111-1111-4111-8111-111111111111",
  "path": "reports/benchmark.html",
  "expected_revision": "cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc",
  "thread_id": "66666666-6666-4666-8666-666666666666",
  "body": "The p99 spike came from single-threaded WAL checkpointing during write bursts. I can regenerate the report with a per-phase breakdown."
}
```

## Errors

If an app can’t connect, first check that the server is running in **Settings → Agents**. Try [listing your shared libraries](#sign-in-and-connection-checks) before repeating an edit. If you’re seeing a prompt, see [Claude’s extension warning](#why-does-claude-show-a-warning) or [macOS Keychain access](#if-macos-asks-for-your-password).

For a direct HTTP connection, check the port, authorization header and [protocol version](#http-and-notifications). If you’ve replaced the token, copy a fresh configuration into the client’s private settings.

A failed tool call sets `isError` to `true` and returns a structured error. A revision conflict includes the current revision so the agent can reread the file. When the file is unavailable or another write is in progress, a conflict can omit `current_revision`.

```json
{
  "error": {
    "code": "conflict",
    "message": "Document revision does not match expected_revision.",
    "current_revision": "cccc...cccc"
  }
}
```

Tool errors include `invalid_arguments`, `access_denied`, `write_access_required`, `not_found`, `conflict`, `unsupported_format`, `invalid_path`, `payload_too_large`, `service_unavailable` and `internal_error`. Unexpected errors use a generic message.

See the [architecture](architecture.md) for how reads, atomic writes and durable review requests fit alongside the Mac reader, and the [roadmap](../ROADMAP.md) for the broader project plan.
