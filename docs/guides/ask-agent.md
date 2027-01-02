# Work with an agent

Use Codex or Claude Code to make changes across shared libraries. For read-only questions, open [Ask My Notes](ask.md).

> **An agent can save changes without asking first** in any library you’ve shared with **Read & Write**. It can also use its own tools and file access outside Neon Ink. If a tool asks for permission, check the request before allowing it.

When the open note is available and shared, the agent receives its relative path and library ID. Your provider’s usage limits and charges apply.

## Start a conversation

1. In **Settings → Agents**, turn on the server and [choose which libraries to share](../agents/access.md). Give **Read & Write** access only where you want the agent to save changes. Under **Command Line**, choose **Save Sign-In**.
2. Press **⌘K**. In beta 23, choose **Ask My Notes** and then **Use Agent…**. If your version has a separate **Work with an Agent** command, type `>Work with an Agent`. Check the service, model and shared libraries.
3. Type or dictate a request, such as “Find the notes from Iceland and move the shoot plans into my existing Photography folder.” Choose **Send**.

Back ends the session. Stopping work won’t undo a change that has already been saved. Check **Changes** before repeating a request.

## Customize agent instructions

Open **Settings → Writing → Agent Instructions…**. You can edit the instructions before connecting a service. Keep private details and keys out of them. Your chosen service receives the relevant instructions with your request.

- **General Agent** guides **Work with an Agent** and voice edits with Claude Code or Codex when agent tools are on.
- **Ask My Notes** guides read-only agent search. **Work with an Agent** receives both sets of instructions. When you choose passages yourself, these instructions don’t apply.
- **Write by Voice** guides every voice edit. For example, ask it to turn spoken lists into Markdown checkboxes. **Dictate on This Mac** stays local and literal.

Expand **View Full Instructions** to check the text Neon Ink will send with your changes. General Agent shows the combined Ask instructions. Write by Voice includes your saved writing style, the current tool setting and the fixed response format the editor needs. Your provider may add instructions of its own.

Choose **Save Changes** to apply all three sections to new conversations and voice edits. **Restore Default** resets only the selected section. Choose **Cancel** to discard unsaved changes.
