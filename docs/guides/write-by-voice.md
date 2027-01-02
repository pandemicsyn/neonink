# Write by Voice

Ask for an edit out loud. For example, “Move the train booking to Done and check it off.”

When you finish speaking, Neon Ink sends the transcript, full note, selection, cursor position and instructions to your service. Audio stays on your Mac. For local transcription, [dictate on your Mac](dictate.md) instead.

## Make a voice edit

> With agent tools on, Claude Code or Codex can change other notes in writable libraries without asking. Undo in this note won’t undo those changes.

1. In **Settings → Writing**, choose **Set Up…** beside **Write by Voice**. Pick a [service and model](writing-tools.md).
2. To keep the request to this note, turn off **Use agent tools while writing**. New setups with a compatible model start with tools on. Check [which notes your service can use](#use-other-notes).
3. Choose **Enable Write by Voice**. In Live or Source, put the cursor near the passage or select text. Press your dictation shortcut (⇧⌘M by default) and speak.
4. Press the shortcut again or click **Apply**. If you hold the keys to talk, release them to send. Press Escape while recording to cancel.

Neon Ink applies the change and saves it. **⌘Z** undoes the edit in the current note. With Write by Voice on, **⇧⌘V** still starts local dictation. Use local dictation for standalone files, excluded notes and the built-in Field Notes sample.

## Use other notes

With OpenRouter, choose a model with tool support. To let it look up related notes, enable the open note’s library for OpenRouter in **Questions and rewrites**. Your provider receives the library name and ID, the open note’s path and any notes it retrieves. Each request can cost extra. Only the open note can change. In other libraries, voice edits use only the open note.

With Codex or Claude Code, [connect an agent](ask-agent.md) and share the current library before using agent tools. Your service also receives the note’s relative path and library ID.

Codex and Claude Code can consult shared notes and use other tools and services you’ve configured. If another tool asks for your permission during a voice edit, Neon Ink declines the request.

<details>
<summary>The note changed while I was speaking</summary>

Neon Ink keeps your edits and sets the response aside. For a single-note edit, **Retry** sends the request with the updated note. If an agent request already went out, copy your transcript and look in **Changes** before trying again. Leaving the note discards the request.

</details>

To set a writing style, choose **Edit…** beside **Write by Voice** and expand **Writing style**. These instructions go with every edit.
