# Neon Ink

**For everything you write. And everything your agents write.**

A native Markdown editor for your Mac. Beautiful to read, effortless to navigate, and built for working alongside AI agents.

## Why Neon Ink exists

The exceptional Markdown reader is what makes people enjoy using Neon Ink. The agent review workflow is what makes them seek it out in the first place.

An agent can write a plan, compare three approaches and generate a report while you’re in a meeting. When you get back, you need to know what deserves your attention, where the evidence is and whether the revision addressed your concern. The document should carry that conversation forward, even if you close the chat or switch agents.

The same reader should feel right on a quiet Sunday with ten years of personal notes. Someone who never connects an agent should still have a reason to open Neon Ink every day.

## Two ways in

### Open a folder you already use

Add a notes folder and a project repository. Find the right README by its path, follow a relative link and jump to a heading. Switch libraries, then return to the paragraph you were reading. Keep editing in your preferred tools. Removing a library leaves the folder untouched.

This is the starting experience in the current reader. A first scan should never turn years of existing notes into a backlog of review requests, and personal edits stay out of your **Inbox**.

### Review a document an agent wrote

On macOS 27 or later, connect an agent through the optional local Model Context Protocol (MCP) server. You can edit Markdown right in Neon Ink and preview HTML files in read-only mode. The JavaScript setting applies to every HTML file, including revisions.

1. In **Settings → Agents**, you give connected agents **Read & Write** access to one project library. Your personal notes stay in a separate library with access off.
2. Your agent saves a Markdown migration plan and an HTML benchmark report through Neon Ink. Both appear in **Changes**. You can check on the work whenever you like.
3. The agent asks you to review the plan. Only the plan goes to your **Inbox**. You open it and follow its link to the report.
4. You select the rollout paragraph and ask, “How do we roll back if the migration fails?” You share that comment and keep a separate highlight private.
5. The agent reads the shared feedback, replies in the thread and revises the plan. If you edited the plan in the meantime, the agent must reread the current revision before writing, and you can compare your unsaved changes with the saved file without losing either edit.
6. You compare the revision with the one you commented on, check the rollback steps and resolve the thread.
7. You approve that revision. A later edit clears that approval. The agent can request another review when the next draft is ready.

By default, routine saves stay out of your **Inbox**. If you want a request for every edit an agent saves through Neon Ink, turn on **Send every agent edit to Inbox** for that library.

Opening a file, marking an **Inbox** submission reviewed, resolving a comment and approving a revision are four separate decisions. Only the reviewer can approve a revision.

## When an agent is working

You decide when Neon Ink is available to agents. The server starts off, and adding a folder keeps it private. Turn on agent access and choose what to share. Allow reading in a reference library and editing in a project folder. All connected agents share those permissions. Web research stays in the app. Agents can use their own research tools.

An agent with write access can organize existing Markdown notes within a shared library. Show the proposed path and link changes before moving anything. Keep the note’s identity, reading position, comments and approval with it. Leave unsaved work alone.

Close the reader window and leave Neon Ink in the menu bar while the agent works. You can check what came in, reopen your **Inbox** or pause access there. Quitting the app ends the connection. An agent with its own filesystem tools can still edit files independently.

## Product principles

1. **Reading is sacred.** Keep text selectable and navigation responsive. When a diagram takes time to render, let the reader keep reading without losing their place.
2. **Humans stay in control.** Make changes inspectable. Preserve conflicting edits. Give the reviewer the final say.
3. **Files are the source of truth.** Organize each library around its folders on disk. Tags and saved views help people find the same files without moving or duplicating them. Keep indexes, reading history and private notes outside the library. Losing an index must never cost someone a document.
4. **A note is always a note.** Create the Markdown file immediately and save edits automatically. People never have to decide whether a note is a draft or ready to publish. Keep recovery copies private and out of the way. If saving fails or the file changes elsewhere, explain what happened and help people compare **Your changes** with the **Saved file**.
5. **Agent-native, agent-optional.** Open a folder without setup. Start with no libraries shared over MCP. Give people separate choices about reading, writing and sharing feedback.
6. **Feedback belongs in context.** Keep a comment attached to its passage across revisions. If the passage disappears or has two plausible matches, ask the reader where it belongs.
7. **Use progressive disclosure.** Keep the document and the current task in focus. Show the current state, reveal relevant actions as people work and give less frequent tools a predictable home.

## Progressive disclosure

Before adding a permanent control, ask when someone needs it. A first-time reader should be able to find an action at that moment without knowing a shortcut. Keep keyboard and VoiceOver access, preserve the reading position and leave important warnings visible. Show costs and sharing choices before anyone commits.

### Sidebar navigation

**Help people recognize where they’re going first.** Give names priority over counts and management controls. “Field Notes” should still read “Field Notes” when you select it, hover over it or move keyboard focus to it.

- **Keep rows steady.** Show counts when they fit. On hover or keyboard focus, let the menu take the count’s place without shifting or shortening the name. Put actions like New Folder and Rename in that menu.
- **Manage sharing in Settings → Agents.** Avoid repeating routine permissions on every row. Describe current access in plain language in the library menu and for VoiceOver, including when access is paused or off. Keep **Agent Access…** in the menu as a shortcut. Keep warnings visible when someone needs to act.

### Reader toolbar

- **Mode.** Show the current mode in one compact menu. List Read, Live and Source as plain names with a checkmark beside the active mode. Any menu indicator belongs on the closed control only.
- **Review.** Use a speech bubble with a tooltip and an accessible name. Signal pending work and keep the full Review label in the inspector.
- **Research.** When someone selects text, offer Research in the existing action row. Keep the inspector where it is until they choose Research. Let them edit the query and explicitly start a search before sending text or spending credits.
- **Small windows.** Leave a visible gap between toolbar groups. Move lower-priority actions into an overflow menu before controls touch. Check with the inspector open and closed, with a long title and with text selected.

## Copy and tone

Write the way you’d help someone sitting beside you. Keep the app and website calm, friendly and precise. Use familiar words, short sentences and natural contractions. Explain technical terms only when they help someone make a choice. Developer docs and logs can stay technical.

- **Name the action.** “Choose Folder” tells people what happens when they click. “Continue” leaves them guessing.
- **Give empty states a purpose.** “No notes here yet” fits an empty folder. “You’re all caught up” fits a cleared Inbox. If one pane explains the situation, let the other stay quiet.
- **Help people recover.** Say what happened and offer a next step. “We can’t find this folder. If you moved it, choose its new location.”
- **Be exact about consequences.** Say what gets deleted, what stays private and which files an agent can read or change. “Removing this library permanently deletes its unsaved changes, private notes, shared comments and approvals in Neon Ink. Your files and folders stay unchanged.”

Read the copy in context. Can someone tell what to do next without knowing how Neon Ink works? Cut repeated instructions and forced cheer. See the [copy audit decisions](docs/after-dark/copy-decisions.md) for examples.

## How we talk about it

Write for the person reading the plan. Lead with what they can do, then explain the technology when it matters. “Select a paragraph and ask for the missing rollback steps” tells a clearer story than a list of MCP tools.

Use concrete examples from personal notes and technical work. Show the real reader in demos. Label planned workflows clearly wherever they appear.

Use the [roadmap](ROADMAP.md) to check delivery status and the [feature catalog](docs/features.md) to explore ideas. When deciding what to build, ask whether it makes a document easier to read, a change easier to judge or the next revision easier to direct.
