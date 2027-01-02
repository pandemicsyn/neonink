# Ask about your notes

Press **⌘K**, type `? Which ferry did we choose?` and press Return. Check what appears before you send your question.

- **A list of passages** appears in beta 23. [Choose which passages to send](#choose-passages-yourself).
- **Read only** lists the libraries an agent can search. The agent can read whole notes and follow links. It can’t edit notes in Ask, even in a writable library.

## Set up Ask My Notes

In **Settings → Writing → Questions and rewrites**, choose your service, model and libraries. In beta 23, you can use Codex, Claude Code or OpenRouter to ask about selected passages.

If you see **Read only**, choose a service that can search notes.

**OpenRouter** needs an API key and a model that supports tools. Enable the libraries you want it to search in **Questions and rewrites**. You can leave the server in Agents off. A question can take several requests, each with its own cost.

**Claude Code and Codex** need a local connection.

1. Choose Claude Code or Codex (version 0.180.0 or later) in Writing settings.
2. Turn on the server in **Settings → Agents** and [share the same libraries](../agents/access.md). **Read Only** is enough.
3. Under **Command Line**, choose **Save Sign-In**.

## Let the agent search

Check the library list under **Read only**. OpenRouter uses the libraries you enabled in Writing. Claude Code and Codex use libraries enabled in both Writing and Agents.

When you choose **Ask** (⌘Return), your provider receives your question, the library names and IDs, and the notes the agent retrieves. If the open note is in one of those libraries, your provider also receives its relative path and library ID. Your plan’s limits apply.

Choose **Ask a Follow-up** to continue with the same agent. OpenRouter receives the earlier conversation, including retrieved text, with each follow-up. Choose **End Conversation** to start fresh.

## Choose passages yourself

If you see **Read only**, turn on **Choose passages myself** before your first question and choose **Choose Passages**. Neon Ink searches on your Mac.

1. Expand **Full Passage** to see the exact text. Uncheck anything you want to leave out.
2. Check the service and model. Choose **Ask** (⌘Return) to send your question and the checked passages.
3. For a follow-up, find new passages or choose **Use the same passages**. Include the previous answer only if you need it.

## Check an answer

Open a cited passage to read it beside the answer. In a narrow window, choose **Show Conversation** to switch back. **Return** takes you to the note you started from.

## Add an answer to another note

1. Ask about notes from one personal library. Under the answer, choose **Add to Note…** or **Choose Note and Photo…**.
2. Check the destination in that library. You can include source links or a local photo. Photos stay on your Mac.
3. Compare **Preview** and **Markdown**. Choose **Add to Note**. Press **⌘Z** in the editor to undo the addition.

To reuse the steps, choose [Save as Command…](commands.md) before adding the entry. Each run starts a fresh conversation.

<details>
<summary>Resume or close a conversation</summary>

Escape hides Ask and stops a pending request. Stopping a running agent ends its context. Press **⌘K** and choose **Resume Ask** to return to your draft.

Ask keeps up to 12 earlier answers in memory and clears the conversation after 30 minutes of inactivity. The close button ends it immediately.

**Ask My Notes by Voice…** in the microphone menu starts a fresh question. Review the transcript, then choose **Open Ask** or **Choose Passages**. **Previous Draft** returns to an unfinished question.

</details>

[Work with an agent across shared libraries](ask-agent.md)
