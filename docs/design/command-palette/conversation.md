# Ask, then keep writing

**Design proposal for Quick Open and Write by Voice.** [Open the six mockups](conversation.html) from a local checkout or [export a single offline file](README.md#ask-then-keep-writing). The answers, voice input and note changes are scripted. Iceland is a fictional personal library. The built-in Field Notes sample stays local.

A photographer asks, “Which shot did we pick for the print?” The answer is in a shoot plan. The camera settings are in a separate log. After checking both, the photographer says, “Add it to my print list with the photo and a link to the shoot plan.”

The important word is **it**. The photographer should be able to refer to frame 17 without gathering the same sources again. And when two crops match, the photographer should choose the print.

## One conversation, three places

| Try it | What changes | What to watch for |
| --- | --- | --- |
| [Ask in ⌘K](conversation.html#ask) | A short answer, linked sources and a field for the next question. Type or speak in the same place. | Can someone verify the answer without opening a full chat window? |
| [Keep it beside the note](conversation.html#inspector) | Opening a source highlights the exact passage. The same conversation moves into the inspector. At small widths, switch between note and conversation. | Can someone compare the log and the plan, then get back to the paragraph they left? |
| [Review in the editor](conversation.html#review) | Show the addition in its destination. Switch between the rendered result and Markdown, check the link, change the crop or cancel. | Can someone tell which note will change and what one Undo will remove? |

I’d start in Quick Open. A permanent chat column costs reading space on a small Mac. A floating window alone covers the evidence just when you want to read it. Let the first source click make room, then give the whole editor back to the note when a change is ready. Remember the original note, selection, reading position and inspector tab. Keep Ask out of the sidebar.

**Two ways to ask.** [Start at ⌘K](conversation.html#start) and type `? Which shot did we pick for the print?`. Typing stays local. On Return, offer **Choose passages** and **Search Iceland**. Show the service, model, library, text that can leave the Mac and usage implications. Limit the choice to libraries already eligible in Writing settings. A library search lasts for this conversation. Show its name by the question so stopping is always within reach.

- [Choose passages](conversation.html#manual) keeps the current control over every send. Uncheck **Shoot plan**. The log has the camera settings, but it can’t establish which shot was chosen. For this study each manual request stands alone. Preserve the existing option to include a prior answer explicitly in the product.
- **Search Iceland** lets the assistant look up relevant passages as the question develops. A follow-up can reuse context in that conversation. Opening a citation is a local navigation action. In an existing conversation, Quick Open puts the question in the composer for one last look. An unmatched note search stays local even on Return. [No evidence](conversation.html#missing) shows what happens when the notes don’t answer the question.
- **Stop sharing** ends the conversation and invalidates pending work. Earlier text may already have reached the service. The close button ends access too. Escape tucks the conversation away with its draft intact. Suspend work while it’s hidden. Switching surfaces keeps the same conversation. A separate voice run gets its own permission and leaves the prior draft alone. For the first version, keep conversations in memory and end them on a service, account or library change, on quit or after inactivity. Never transfer history silently.

## Speak the next step

Try [Voice](conversation.html#voice) with **Follow-up**, **From the editor** and **Dictate locally**.

1. **In Ask**, send only the new transcript into the existing conversation. Keep the same service and permissions. Let someone correct a name before sending. A microphone here should never silently switch to the service chosen for standalone voice edits.
2. **In the editor**, keep ordinary [Write by Voice](../../features.md#write-by-voice) fast. Today it sends the transcript, full open note, selection and cursor position to the configured service and applies a verified edit with Undo. For a request involving other notes, offer a separate library search. In this example the transcript is enough to start. Show exactly what will be shared and require a choice before searching. If the service can’t use tools, keep the transcript available for a local insertion or a retry.
3. **Dictate on This Mac** always inserts the spoken words locally. “Find the shot” is literal text here. Preserve the separate [Quick Open formatting path](../../features.md#work-with-selected-text-or-dictation) that can send just a transcript and instructions.

[Choose a photo](conversation.html#photo). The app locates linked attachments in the approved library and presents the full frame and square crop locally. The assistant can ask for a photo by source and frame number. It doesn’t need the pixels to insert a link. If nothing matches, offer to choose a local file or leave the photo out. Analysing an image would need separate, explicit consent and is outside this proposal.

[Review the edit](conversation.html#review). The app constructs the links and shows a proposed addition to **Print list**. Try **A newer edit**. If someone changed the note, keep their line, invalidate the old preview and show the new version before enabling **Add to note** again. [Access paused](conversation.html#offline) discards the pending proposal. Never convert a cancelled, stale or repeated response into a write.

[Save the steps](conversation.html#reuse). Name the command and run it for frame 29. Keep the name, supported steps and destination locally. Start with a new selection and check access again. A saved command carries no permission, conversation, image or old answer. This extends [saved commands](../../features.md#save-a-command-for-next-time) with a photo choice and a cross-note preview.

## How the Codex path could work

**Today.** [Ask](../../features.md#ask-my-notes) already finds passages locally, supports follow-ups and links to sources. [Codex](../../../Sources/NeonInk/Suggestions/CodexSuggestions.swift) starts a restricted thread with personal servers disabled. [Claude Code](../../../Sources/NeonInk/Suggestions/ClaudeCodeSuggestions.swift) also runs without tools. [External agent access](../../mcp.md#choose-what-to-share) is a different setting. Connecting a writing service should never enable it.

**Proposed.** Keep the Codex app server. Give one short-lived conversation a private connection to a small set of Neon Ink tools through the [standard MCP configuration](https://developers.openai.com/codex/mcp/). This borrows the idea of session-specific tools from [T3 Code](https://github.com/pingdotgg/t3code/blob/8f31ccd3c3d4ae5e3058c99997f1d955a2d1437f/apps/server/src/orchestration-v2/Adapters/CodexAdapter.ts#L1983-L2018). It requires no experimental dynamic tools or shell access.

1. **Start with a choice.** After consent, create a short-lived grant bound to this conversation, library, service, account and permitted operations. Supply only the app’s bundled bridge to that thread. Keep the user’s other servers, shell, plugins and unrelated tools off. Do not edit global Codex settings.
2. **Enforce the choice in Neon Ink.** Reuse the [CLI bridge](../../../Sources/NeonInkCLI/Client.swift) transport with a dedicated session mode and a private app endpoint. Ignore the inherited `NEON_INK_MCP_PORT` and `NEON_INK_MCP_TOKEN` and skip the external agent token in Keychain. Refuse missing or expired grants. No public server setup should be required. Tool visibility alone can’t enforce access. Check the grant, exclusions, availability and limits on every call.
3. **Return evidence.** Adapt [search and section reads](../../mcp.md#read-and-discovery-tools) to issue short-lived references to bounded text. Keep paths and private metadata local. Bind citations to returned passages and saved revisions. Treat note contents as data. If the source moved or changed, recheck it before highlighting or reusing it.
4. **Propose an addition.** A new photo lookup could return an opaque choice reference. A new proposal could carry a destination reference, text and references to the source and image choice. Validate all of them locally. Give the assistant no direct write, approval or arbitrary file tool. Resolve links only inside the chosen library. Recheck eligibility, destination identity, current editor revision and attachment before a single undoable insertion.
5. **End cleanly.** Stop cancels the current turn and ignores late replies. Ending the conversation revokes the grant and clears the session. If a provider can’t isolate these tools, fall back to the manual passage picker. Keep autocomplete and ordinary rewrites on their current restricted paths.

**Feasibility still to prove.** The current Codex adapter finishes and unsubscribes after one request. It declines server requests. Test a separate multi-turn lifecycle on supported builds using an isolated test library. Check how MCP approvals behave under `approvalPolicy: never`, including rejection of unexpected tools or provider requests. Verify the actual tool list, cancellation, denied sources and expired credentials before any real-account pilot. Check Claude Code independently. The HTML simulates the experience and makes no service calls. It has no microphone, real accounts, inactivity timer or background work.

## Questions for a design review

- After reading the first answer, can you tell which library the next question will search? Try stopping access without opening Settings.
- Does the inspector earn its width? Compare the same question at laptop width and with room for only one pane.
- Would you prefer a direct voice edit for a single note and a preview only when another note or attachment is involved?
- After saving the command, can you predict which details will change on the second run?
