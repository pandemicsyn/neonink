# Use the command line

Use `neonink` from Terminal or an agent with shell access. Keep Neon Ink running. [Start the server](../mcp.md) and [choose a library](../agents/access.md) for commands that use MCP.

1. Open **Settings → Agents → Command Line** and choose **Install neonink**. This adds a link in `~/.local/bin` or repairs a link to a previous Neon Ink installation. It leaves unrelated files alone. Add that folder to your shell’s PATH with `export PATH="$HOME/.local/bin:$PATH"`. If you changed the server port, set `NEON_INK_MCP_PORT` to the same number.
2. Choose **Save Sign-In**. Neon Ink checks the connection and saves the sign-in in Keychain for this port. If you already set up the Codex plugin or a local command on this port, you can skip this step.
3. Run `neonink doctor` to check the connection and `neonink libraries --json` to see the shared libraries. Use an unambiguous library name or its UUID followed by a colon and a relative path.

For automation, `NEON_INK_MCP_TOKEN` takes precedence over the saved token. Keep it out of shell history and version control. Run `neonink auth logout` to forget the helper’s sign-in for this port. Choose **Save Sign-In** once to reconnect apps that rely on it. Existing copies of the token still work until you [replace or revoke it](../guides/agent-connection.md#control-or-stop-access). To remove the command, remove the link at `~/.local/bin/neonink`.

## Give an agent the skill

Run `neonink skill` to print a complete Markdown skill with YAML front matter. It works offline. Save it as `SKILL.md` in your agent’s neonink skill folder, or have a short skill tell the agent to run `neonink skill` each time so the instructions stay current.

## Check Markdown support

In 1.0 beta 23 or later, run `neonink markdown` offline to read the [Markdown guide](../../Sources/NeonInkDesktop/MarkdownGuide.md) bundled with the command. With `neonink markdown --json`, look in the `markdown` field.

If your app and helper are different versions, use the app’s guide. Call [`get_markdown_guide`](tools.md#read-and-discovery-tools) with no arguments through MCP.

## Try a revision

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
| [Move or rename a note](tools.md#move-or-rename-a-note) | `move` |
| Revise and review | `create`, `update`, `replace`, `comments`, `reply`, `review` |

For `read_section` and `update_section`, pass the `section_id` from the current outline. The ID identifies the section and the exact version of the file. If the file changes, get a fresh outline before trying again.

For exact MCP arguments, run `neonink tools`, `neonink schema update_section` or `neonink call search --json '{"query":"rollback"}'`. The generic `call` also accepts `--stdin` for one JSON object. It forwards arguments directly, including `"preview": false` for a save.

Use `--message=--help` to pass text starting with two hyphens. Without `--json`, `read` and `section` print the saved text.

With `--json`, tools print the structured MCP payload to stdout and errors go to stderr as JSON. If the server lacks expected tools, `neonink doctor --json` prints a report listing `missing_tools` to stdout, writes a JSON `service_unavailable` error to stderr and exits with code 69. Exit codes are 64 for invalid input, 66 for missing items, 69 for unavailable services, 75 for conflicts, 77 for access errors and 1 for other failures. Check [`review_queued` and `review_warning`](tools.md#did-the-save-reach-inbox) after saving. If the file changed again before it reached Inbox, read it again before asking for review. Don’t repeat a successful save. If you see `outcome_unknown`, check what changed before retrying.

## Open a file or heading

Opening a file works without agent access. Use the exact heading title.

A link like `neonink://open?library=935EA984-6B45-4105-984B-1A129A95BBF5&path=Trips/Plan.md&heading=Day%20one` opens Read. Copy a fresh link after moving the file. For repeated headings, copied links include the occurrence and total in reading order. Recopy after reordering sections. If the title is missing or ambiguous, choose a section in the outline.

```sh
neonink open ./plan.md --heading "Implementation"
neonink open "Field Notes/Day one.md"
```

The helper sends an absolute path such as `neonink://open?file=/…/plan.md&heading=Implementation`. A successful exit means macOS accepted the request. Check Neon Ink for a missing note or an ambiguous heading.

- **Outside your libraries**, check the path and choose **Open File** to open just that file. Neon Ink asks before reading it. While that prompt is open, Neon Ink ignores additional links. If the path redirects to another file, open the original in Finder.
- **Inside a library**, links respect exclusions and offline folders. Reconnect an offline library to follow its links. To open an excluded file privately, choose it directly in Finder.

Opening a link never adds a folder or grants agent access. If an import is open, finish or cancel it first. Neon Ink will then handle the request.
