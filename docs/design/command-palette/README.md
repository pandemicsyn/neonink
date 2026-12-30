# Beyond Quick Open

This is an interactive design study for Neon Ink, based on [1.0 beta 15](../../releases.md#10-beta-15). It uses sample notes, transcripts and replies. It works offline, leaves your files alone and forgets your changes when you reset or reload.

Open [Beyond Quick Open](index.html) or [Saved commands](saved.html) in a browser from a local checkout. Both studies inform [milestone 13](../../../ROADMAP.md#13-quick-open-and-saved-commands). To share a single HTML file with the images and font included, run the [exporter](export.mjs) from the repository root with Node.js.

```sh
node docs/design/command-palette/export.mjs > ~/Downloads/Neon-Ink-Command-Palette.html
node docs/design/command-palette/export.mjs --saved > ~/Downloads/Neon-Ink-Saved-Commands.html
```

## Ask, then keep writing

The [third study](conversation.html) explores how Ask and Write by Voice could share one conversation. Read the [design notes and Codex example](conversation.md) or try the mockups directly. The six tabs open fresh examples. The controls inside the window carry your choices forward.

- Ask why frame 29 didn’t make the cut. Open **Night watch**, then use the microphone to add the chosen shot to a print list. Pick the square crop, check the Markdown and try Undo.
- Try **Start at ⌘K** and enter `? Which shot did we pick for the print?`. Compare searching Iceland with choosing the passages yourself.
- Try **A newer edit** in Review. Save a command and run it for a different frame. Switch between Neon and Paper with the sun or moon.

Export this study as one offline file with the same [exporter](export.mjs).

```sh
node docs/design/command-palette/export.mjs --conversation > ~/Downloads/Neon-Ink-Ask-and-Voice.html
```

## Things to try in Beyond Quick Open

- Type `Aurora` and compare List, Preview and One line. Press → on a note to see what you can do with it.
- Try `Settings` for the sample note, `>settings` for the command, and `set text to 20 pt` for a preview. Escape cancels the change.
- In **Ask**, uncheck an excerpt and see how the answer changes. Follow a citation back to its source.
- In **Voice**, choose **Make a checklist**, preview the result and choose **Save as command**. Next time, search for `Pack for tomorrow`. The mockup remembers the format and destination. It replays the same fictional recording for every example.

## Try a command twice

The [second study](saved.html) gives each command two different samples. In **Research**, add a tag and choose **Save & try**. Press Return, check the source and append the quote. Run it again to see which parts change. Use **Undo** to take the last one out.

- **Tomorrow** collects open tasks with a link back to the original checkboxes. **Reading** changes the type, theme and sidebar for one session. Press Escape to get your usual view back.
- **Review** asks about a plan before work starts. **Follow-up** compares a revision with your earlier comment. Try **Only the changes** to compare the two passages on your Mac.
- **Bugs**, **Weekly** and **Meeting** turn different inputs into drafts. Look for missing details in the second bug report and tentative proposals in the meeting notes.

The service replies are samples. The demo leaves the microphone, clipboard, settings and real notes alone. A shortcut works only inside the study. The extra menu choices illustrate reusable steps, with no background triggers or automatic approval.

## How a saved command could work

Imagine you’ve just finished a call. You open the project note, dictate a recap and choose **Decisions and action items**. The preview looks right. Choose **Save as command** and name it **Wrap up a meeting**. You can reuse it in another project tomorrow. This is a proposed command for your own recap. Recording an entire call is a [separate roadmap item](../../../ROADMAP.md#phase-3-take-meeting-notes).

Neon Ink could store a small, versioned preset in Application Support, outside your libraries. This example leaves out the recording, transcript, original note and credentials.

```json
{
  "version": 1,
  "id": "4063e250-13cd-4fc3-838d-23945b90c091",
  "name": "Wrap up a meeting",
  "input": "dictation",
  "format": "decisionsAndActions",
  "instructions": "Include owners and deadlines only when I mention them.",
  "destination": "appendToCurrentNote"
}
```

1. **Find it locally.** Search the names of saved commands alongside [Quick Open](../../../Sources/NeonInk/QuickOpenStore.swift) results. Keep the selected command’s ID stable. Searching never calls a writing service.
2. **Capture fresh speech.** Resolve the open, editable note when the command starts. Remember its identity and revision for this run. Use [local transcription](../../../Sources/NeonInk/Dictation/Transcription.swift). Let the person check the words, chosen service and destination before sending.
3. **Format the recap.** Today [VoiceEdit](../../../Sources/NeonInkKit/Suggestions/VoiceEdit.swift) sends the whole note and accepts edits to it. Add a separate request through the [writing service](../../../Sources/NeonInkKit/Suggestions/SuggestionService.swift) that sends just the transcript and formatting instructions. Pass the instructions per request so ordinary voice edits keep their defaults. Treat the transcript as content. Ask for decisions and tasks with optional owners and dates. Reject unexpected fields or invalid output. The model has no file operations.
4. **Preview and append.** Neon Ink renders the returned data as Markdown. Show the destination and the exact text to append. Recheck the service and permissions before sending, then the note and revision before applying. If the note changed, keep the result available for a fresh preview. If it’s still current, use the [editor’s undoable insertion](../../../Sources/NeonInk/Dictation/EditorDictation.swift) and normal autosave. Cancel leaves the note alone.

### Reusing the steps

Each step has a specific input and output. Dictation produces text. The formatter turns text into decisions and tasks. A local renderer turns those into a Markdown preview. Only the editor can append a confirmed preview. A keyboard shortcut and a ⌘K result could both run the same command by ID.

For a second command, swap **Dictate** for **Use selected text**. The remaining steps work unchanged. Neon Ink would show the selected text before sharing it and check that the note allows the request. Start with a few supported combinations, so a saved command can never skip those checks.

For example, “We picked the lake photo. Liv will send the print Friday. We should probably ask about framing” becomes the following preview. The last sentence is a suggestion, so it stays off the task list.

```markdown
## Decisions
- Use the lake photo.

## Action items
- [ ] Liv to send the print Friday.
```

The study uses the [Neon Ink mark](../../../site/src/assets/logo.svg), the [Field Notes sky](../../../demo/Field%20Notes/Iceland/sky.png) and [Instrument Serif under the SIL Open Font License](OFL.txt).
