# Neon Ink feature catalog

The [product vision](../PRODUCT.md) explains who Neon Ink is for. This catalog covers the reader, review and editing workflows, and longer-term ideas. Check the [roadmap](../ROADMAP.md) for delivery and verification status.

Two workflows should feel equally natural. Open years of existing notes and find a paragraph without setting up an agent. Or ask an agent for a draft, review it in Neon Ink and follow the revisions as they arrive.

If your sidebar still says **Recently Changed**, choose **Neon Ink → Check for Updates…** for [smart collections, folding and the new agent setup](releases.md#10-beta-11).

## Reading

Neon Ink shows every [theme](themes.md) in one gallery and marks HTML files with a code icon. Quick opens skip the loading indicator. If a document takes longer than 350 milliseconds, a soft band of color appears under the toolbar. Saving your own Markdown edits keeps the reader quiet. When someone else changes the file, **Mark Read** clears the update banner. You can still compare revisions from Review.

Closing the window keeps Neon Ink open in the Dock. Click its icon to bring the window back, or choose **Neon Ink → Quit Neon Ink** (`⌘Q`) when you’re done.

- Choose a typeface, text size, line spacing and reading width in **Settings → Reading**. **Comfortable** aims for 70 characters per line and leaves extra space for wide blocks. **Custom** remembers an exact point width. You can also switch widths from the document title. Use Focus (`⇧⌘F`) to hide the navigation and inspector panes.
- Pair independent light and dark themes, including the warm sepia Parchment theme. Adjust the lights in the [empty reader](themes.md#empty-reader) or switch to a still or plain background. Preview, customize, import and export [themes](themes.md).
- Jump to a heading from the document title or choose **Navigate → Show Outline**. When you open a search result or follow a heading link, the outline scrolls to the matching section. As you scroll through the note, it follows along. Toggle the inspector with `⌥⌘O`.
- In **Read** or **Live**, click the arrow beside a heading or a list item with a nested list. A filled arrow marks a folded section. Use **View → Fold or Unfold Section** (`⌥⌘K`), **Fold All** or **Unfold All** from the keyboard. Find and links open just enough of the note to show the match or heading. When a link takes you to a folded heading, click **Show Section** to read the rest. Library notes remember folds on this Mac. Files opened from Finder remember them until you close the window.
- In **Read**, copying across a fold includes only visible text. Open the fold before selecting a passage for a comment or highlight.
- Use Back (`⌘[`) and Forward (`⌘]`) to revisit a passage. Press `⌘F` to find a passage in the current document. In Read, the highlight follows the matching text across line breaks as the window narrows. To check the Markdown, press `⌥⌘U`.
- When you reopen the same Markdown note, Neon Ink remembers whether you were in Read, Live Preview or Source. New notes still open in Live Preview. After reading What’s New, choose **Back to Document** to return to the passage you left.
- Restore each library’s last document and reading position across launches and external edits, with native text selection across blocks and VoiceOver support.
- **Open one file.** Choose **File → Open…** (⌘O) or use **Open With → Neon Ink** in Finder. Choose a file ending in `.md`, `.markdown`, `.mdown` or `.mkd`. Your default Markdown app stays the same.
- **Open a file on its own.** A file in one connected library opens there. A file outside your libraries or excluded from a library opens in its own window. Opening it this way keeps nearby images and notes private. Choose **Edit** to start writing. Neon Ink saves changes directly to the file. If another app saved first, compare the two versions before deciding what to keep.
- **If a file can’t be saved**, choose **Keep a Copy** when closing the window to keep your edits privately in Neon Ink. Reopen the file and choose **Review Changes** to recover them. If you add the folder as a library in between, Finder and note links still take you to the window with your unsaved changes.
- **Future ideas.** Split views, one-click code copy, expandable wide tables and image zoom.

## Collect a web page

Click the bookmark in the reader toolbar or choose **File → Collect…** (⌥⌘L). Check the folder and paste a public link. Choose **Keep Link Only** to make a bookmark without opening the site, or **Preview on My Mac** to fetch the page directly. You don’t need an account or an API key.

Check the title and the text before you save. Keep the article where permitted, select a passage for an excerpt, or save the bookmark. Add tags separated by commas. If a site needs JavaScript or a sign-in, the preview may be incomplete. You can still keep the link.

Collect creates a new Markdown note and leaves your open note alone. The note keeps the source link. A preview on your Mac can also include the author, publisher and publication date. Anyone with access to the saved note can read the link, so remove private details from it first.

### Use Exa for previews

Open **Settings → Research** and save your own Exa API key in Keychain. Exa is on by default for every library you already have and any you add later. To exclude a library, turn off **Use Exa** for that library. It stays off even if you remove or replace your key.

Check the monthly limit before your first preview. The $5 default limit covers searches and previews across libraries on this Mac. The estimate includes failed requests and resets on the first of each month (UTC). Your Exa bill may differ.

Collect offers Exa first for public links when Exa is on for the destination library. Choose **On My Mac** before previewing if you’d rather open the page directly. Links with a query or a fragment use your Mac. An Exa preview spends credits and sends the link to Exa. To keep the link, choose **Save Bookmark**. To save an article or excerpt where permitted, switch to **On My Mac** and choose **Preview on My Mac**.

**Remove Key** turns off Exa for all libraries. You can still read saved notes and collect pages directly on your Mac.

### Find sources for a passage

Select a sentence in Read, Live or Source. Choose **Research** or press **⌃⌘R**. Check the words in the search field before you choose **Search with Exa**. Only those words go to Exa. Compare excerpts or follow a link to check the original. Choose **Collect** to preview a result without saving it.

In Live or Source, you can select a whole top-level bullet, including its marker, if it contains one line of plain text. For nested lists and checklists, choose **Copy**. Choose **Cite** to add a Markdown link after the selection in your note. The link saves automatically. The result appears beside the source. To undo, press **⌘Z** in the note. If Research covers the note, press **Escape** first.

If Neon Ink can’t tell where the link belongs, choose **Copy** and paste it yourself. To cite a second passage, widen the window if needed, select the words and choose **Use Selection**, then **Cite**. This reuses the same results without another search.

## Libraries and discovery

- Add folders in place (`⇧⌘O`) to browse a whole repository, a project’s documentation folder or a personal notes collection. Point to a library in the sidebar and click **•••**, or right-click it, to choose **Rename…**, **Move Up**, **Move Down**, **Exclusions…**, **Reconnect Folder…** or **Remove from Neon Ink…**.
- Removal asks for confirmation. The **Remove** button stays disabled while edits or saves are pending in that library. It leaves the source folder and files on disk intact, revokes any agent access grant and permanently clears Neon Ink’s unsaved changes, private notes, shared comments, review baselines, revision approvals, agent activity, queued Inbox submissions and index entries for that library.
- If a library goes offline, a triangle marks it in the sidebar, and its notes and requests drop out of the counts. Select it to see how to get it back. If the original folder is back in the same place, choose **Refresh**. Existing agent access can resume. If the folder moved, choose **Reconnect Folder…** and select its new location. This turns off agent access for that library. When you have pending edits, private notes, shared comments, review history or work in progress, Neon Ink needs the original folder. Add a different folder with **Add Library**.
- Open **Exclusions…** to preview which documents a folder name or pattern would hide from scanning, search, Inbox checks and agents. Paths start at the library folder. Use **Add Rule** or **Update Rule** before saving. Custom rules appear first. Expand **Default rules** to inspect the built-in exclusions. Removing rules can make current and future files visible. Cancel leaves your settings unchanged, and saving never edits source files.
- Watch for external changes and remember each library’s last open document and reading position.
- Use **Filter names and paths** for the current list, **Search text** (`⌥⌘F`) for passages and **Find** (`⌘F`) for the open document.
- In [Quick Open](#quick-open) (`⌘K`), use the arrow keys to select a file. Check the library and folder, then press Return to open it. Libraries with the same name show enough of the parent path to tell them apart.
- **Search text** lets you type just the start of the last word. Try `roll` to find “rollback” and “rollout”, or `release pla` to find “release plan”. Earlier words must match in order with no words in between.
- If a link omits the extension and both the .md and .markdown files exist, choose the intended file before opening it.
- Follow relative Markdown links and inspect references in **Backlinks** (`⌥⌘B`) in the local index. Each reference shows the surrounding passage or its heading. Identical mentions in one note are numbered in reading order. Select a reference to jump to that link, then use Back to return to your paragraph and restore the filter and selected reference in Backlinks. If the source changed or the rendered links don’t match the index, Neon Ink opens the source at the recorded heading when available and skips the highlight.
- **Follow wiki links.** Click `[[Iceland]]` in Read or Command-click in Live. Use `[[Trips/Iceland#Route|Directions]]` to give a section a shorter label or `[[#Route]]` to stay in this note. Use a name from the note’s YAML `aliases` list once indexing finishes, or include `.md` or `.markdown` to specify a filename. For a relative path, start with `./` or `../`. When several paths match, use the arrow keys to choose a folder, then press Return to open or Escape to cancel. Plain links keep Read or Live. A heading in another note opens in Read. Press ⌘[ to return to your previous mode and passage. For an unavailable reference, retry or search the library’s text for the name without its file extension. The Backlinks panel shows the source heading and nearby text for unambiguous wiki references. [Agent tools](#agent-tools) can follow these backlinks too.
- **Play a local MP4.** Put `![Walkthrough](clips/demo.mp4)` or `![[demo.mp4]]` on its own line in a note. Keep the video in the same library. In **Read** or **Live**, click Play to start. In Live, move the caret off the embed line to see the player. Use `![[demo.mp4|480]]` to set the width or `![[demo.mp4|320x480]]` for a portrait frame. In Read, scrolling the video completely out of view stops playback.
- **Use embeds.** Put `![[Blue hour.png|480]]` on its own line for a 480-point preview, or use `480x320` to set both dimensions. Read and Live align the picture with the text and shrink it to fit a narrower column. Use `![[Blue hour.png|Northern lights over the ridge]]` to supply a description instead of a size. Click the image in Read or Command-click it in Live to see the filename, folder and actions. In Live you can also put the caret on the image line and press Option-Command-Return. Press Return to open a supported file like a PNG or PDF, or reveal a CSV in Finder. Escape closes the sheet. A section embed like `![[Iceland#Route]]` links to the original section. Comparisons keep the saved reference.
- [Organize files and folders](#create-and-organize-files-and-folders), [open an Obsidian vault](#import-obsidian-vaults), [import from Bear](#import-from-bear) or [search by tag](#tags-and-smart-collections).
- **Favorites.** Click the star beside the title or press ⌘D to keep a document handy. You can also right-click a document in the list and choose **Add to Favorites**, even before downloading it from iCloud. Choose **Favorites** in the sidebar to filter starred documents across libraries by name or path. Removing a star leaves the document open.
- Stars stay in local app data, outside your folders and private from agents. They follow files and folders you move or rename in Neon Ink. Copies start without a star. Offline and excluded documents stay out of the list. Removing a library clears its stars. If another editor replaces a file when saving, you may need to star it again.
- Save searches as [smart collections](#tags-and-smart-collections).
- **Future ideas.** Recents, YAML frontmatter filters, broken-link and unlinked-mention discovery, templates, daily notes and global quick capture.

### Quick Open

Press `⌘K` to pick up a recent note or type part of a filename or folder. Press Return to open the selected file, or `⌘Return` to show it in Finder. If you want to find a phrase inside your notes, choose **Search text** below the matches.

- **Take a look first.** Choose **Preview** beside the selected note, or press → at the end of your search. Check the preview, copy a link or add a thought. Check the words before adding them. Press `⌘Z` in the editor to undo it.
- **Link two notes.** In Live or Source, select a few words in a paragraph or place the cursor where the link should go. Press `⌘K`, find the other note and open its actions. Choose **Insert Link…** to preview the change. Links within a library use the file’s relative path. Links between libraries open in Neon Ink.
- **Catch up.** When an earlier version is available, **Compare with Last Read Version** shows what changed. You decide whether to approve a change or resolve a comment.
- **Jump to a section.** Type `#` followed by part of a heading in the open note. Select the section and press Return.
- **Find a setting.** Try `>writing` or `>settings`. The `>` shows just the actions, even if you have a note called Settings. Choose a result to open that part of Settings.
- **Try a different look.** Type `set text to 20 pt` or `>theme`. Use ← and → to preview changes. Choose **Use Theme** or **Use Text Size** to keep the new look, or press Escape to bring the previous one back.

### Ask my notes

Ask My Notes gives Claude Code or Codex read-only access to search your notes. Even if a library allows edits, the agent can’t change it in Ask.

1. In **Settings → Writing → Questions and rewrites**, choose Claude Code or Codex and the libraries you want to ask about. For Codex, use version 0.180.0 or later.
2. In **Settings → Agents**, turn on the server and [share those libraries](mcp.md#choose-what-to-share). **Read Only** is enough. Under **Command Line**, choose **Save Sign-In**.
3. Press `⌘K`, type a question such as `? Which ferry did we choose?` and press Return. Check the model and libraries. Only libraries enabled in both places appear.
4. Choose **Ask** or press `⌘Return`. Your provider receives the question, library names and IDs, the open note’s relative path and library ID when available in those libraries, and the results the agent retrieves. The agent can search again, follow links and read whole notes. Your plan’s limits apply.
5. Open a cited passage to check the answer beside your note. In a narrow window, choose **Show Conversation** to switch back. Choose **Ask a Follow-up** to keep talking with the same agent.

To review the exact text first, turn on **Choose passages myself** before your first question. Choose **Choose Passages** to search locally, expand **Full Passage** and uncheck anything you want to leave out. Only your question, checked passages and any previous answer you explicitly include go to the service. Ask never switches to this mode automatically.

Press Escape to hide Ask and stop a pending request. Press `⌘K` and choose **Resume Ask** to pick up your draft. Stopping a running agent ends its context. Use the close button to end the conversation. Ask displays up to 12 earlier answers and clears the conversation after 30 minutes without activity.

### Work with an agent

To let Codex or Claude Code search and act on your behalf, open **Settings → Agents**, turn on the server and [share the libraries you choose](mcp.md#choose-what-to-share). Choose **Read & Write** for notes you want the agent to change. Under **Command Line**, choose **Save Sign-In**.

Press `⌘K` and type `>Work with an Agent`. Check the service, model and shared libraries. Type or dictate a request, such as “Find the notes from Iceland and move the shoot plans into my existing Photography folder.” Choose **Send**. Continue in the same conversation to refer to the earlier results.

This mode uses Agents sharing settings. The agent can search across shared libraries and save changes to writable notes. It can also use its configured tools and services, including file access outside Neon Ink. The agent receives the open note’s relative path and library ID when it’s available and shared. Your provider’s usage limits and charges apply.

Back ends the session. Stopping work won’t undo a change that has already been saved. Check **Changes** before repeating a request.

### Customize agent instructions

Open **Settings → Writing → Agent Instructions…**. You can edit the instructions before connecting a service. Keep private details and keys out of them. Your chosen service receives the relevant instructions with your request.

- **General Agent** guides **Work with an Agent** and voice edits with agent tools on.
- **Ask My Notes** guides the read-only conversation and also accompanies General Agent instructions in **Work with an Agent**. It leaves manually chosen passages alone.
- **Write by Voice** guides every voice edit. For example, ask it to turn spoken lists into Markdown checkboxes. **Dictate on This Mac** stays local and literal.

Expand **View Full Instructions** to check the text Neon Ink will send with your changes. General Agent shows the combined Ask instructions. Write by Voice includes your saved writing style, the current tool setting and the fixed response format the editor needs. Your provider may add instructions of its own.

Choose **Save Changes** to apply all three sections to new conversations and voice edits. **Restore Default** resets only the selected section. Choose **Cancel** to discard unsaved changes.

### Add an answer to another note

Ask for a short entry in plain text, such as “Write a line for my print list about the frame we picked.” You can also open the microphone menu in the editor, choose **Ask My Notes by Voice…**, check the transcript and choose **Open Ask**. This starts a fresh conversation. Use **Previous Draft** in Ask to return to an unfinished question.

1. Ask about notes from one personal library. Under the answer, choose **Add to Note…**. If you’re editing a note, choose **Choose Note and Photo…**.
2. Check the destination in that library. Ask can suggest a note named in your question. Choose whether to include source links. If your sources link to local photos, pick one or choose **Continue Without Photo**. The photos stay on your Mac.
3. Compare **Preview** and **Markdown**. Choose **Add to Note** to append the entry. Press `⌘Z` in the editor to undo it in one step. Cancel leaves the note and photos alone.

Use **Save as Command…** before adding the entry to reuse the steps. Give the command a name, write instructions for future questions and decide whether to choose a photo each time. You can keep the destination or choose one each time. Each run starts with a new question and a fresh conversation. The command saves no transcript, answer or photo.

### Work with selected text or dictation

Select a few lines, press `⌘K` and type `>checklist`. Check the preview, then choose where the result goes. You can replace complete lines in Live or Source, add to the note, create a note, keep an unsaved note on this Mac or copy the Markdown. Press `⌘Z` in the editor to undo a replacement or addition.

- **Rewrite selection** lets you describe the change. Choose **Send for Preview** to send only your selected words and request to the service you chose.
- **Dictate a note** starts with a fresh recording. Use the transcript as it is, make a checklist on your Mac or ask your chosen service to pull out decisions and action items. If you send it for formatting, the model gets the transcript and instructions. The open note stays out of that request.

If you need to leave, choose **Keep Transcript**. Your dictated words appear in an unsaved note at the top of the note list. To keep a formatted result, choose **Keep Working** and save or copy the result first.

You can set up **Questions and rewrites**, **Autocomplete** and **Write by Voice** separately. To change access later, return to **Settings → Writing**.

### Save a command for next time

If you often copy quotes into the same research note, set it up once.

1. Select a passage, press `⌘K` and type `>saved`. Open **Saved commands** and choose **Clip to research**.
2. Give it a name. Open **Destination → Choose Note…** and pick your research note. If you work on several projects, leave **Ask each time** on instead.
3. Expand **Include** to keep a link to the original, add today’s date or add a tag. Choose **Save & Try** to check the quote before adding it.
4. Next time, select a different passage and type the command’s name in Quick Open. Check the result in **Note** or **Markdown**. Press `⌘Z` in the editor to undo an addition.

You can also start with **New Command** or choose **Save as Command…** from a checklist, rewrite or dictation preview. Neon Ink saves the steps on this Mac. The command doesn’t keep a copy of your selection, recording, transcript or answer.

- **Pick up tomorrow** gathers unfinished tasks from the open note. Like clipping a quote, it works on your Mac with all writing services off.
- **Wrap up a meeting** starts a new recording. Dictate a recap after the meeting. Check the transcript and decide whether to send it for formatting.
- **Check my feedback** pairs an open shared comment with the earlier and current passages. Choose **Only the changes** to compare them on your Mac. If you ask for a second opinion, you can keep the answer in an unsaved note. Private annotations stay out. You decide when to reply, resolve or approve.
- **Challenge this plan** asks questions about a selection. **Draft Friday’s update** turns selected notes into a progress report. With **Draft a bug report**, you can describe a problem out loud. Each shows what will go to your chosen service before you send it.
- **Settle in to read** lets you pick a font, text size, theme and sidebar layout for a reading session. End the session to bring back your usual view.

After a model replies, go back to check what you sent. Choose **Back to Result** to see the same answer or **Send Again** to ask for a fresh one. Sending again counts as another request.

If someone edits the destination while you’re looking at a preview, check it again before adding anything. Refreshing the destination after dictation keeps the formatted recap. If Neon Ink can’t tell whether a moved or replaced file is still the one you chose, edit the command and choose the note again.

Open **File → Saved Commands → Manage Saved Commands…** to edit, duplicate or delete a command. Deleting a command removes its shortcut and leaves your notes alone.

### iCloud Drive

Add an ordinary folder in iCloud Drive or [open an Obsidian vault](#import-obsidian-vaults) in place. macOS handles syncing.

- **Find a file by name.** A cloud replaces the folder icon beside an iCloud library. A cloud with a down arrow beside a file means it still needs to download. Browse by folder or use Quick Open (`⌘K`) to find it by name or path. Quick Open shows **Download & Open** for files that need a download. Text search only includes documents on this Mac.
- **Open one note.** Choose a document to download it. Keep reading while you wait, or choose **Cancel** to stay on the current note. macOS may finish the download in the background. If it fails, reconnect and choose **Retry**. Returning to a previous session, browsing, indexing and agent checks leave other files in iCloud.
- **Choose attachments individually.** In Read or Live, click **Download** beside an embedded image or file. The image appears in the note as soon as it’s ready. For other files, choose **Open** or **Show in Finder** where available. A regular file link shows its options first. If several paths match, choose one. Missing files and permission problems have separate messages.
- **Work offline.** Local files remain available without a connection. If a folder says **Contents not listed yet**, choose **Show in Finder**, make the folder available on this Mac, then choose **Refresh**. To keep an entire folder offline, use [Keep Downloaded in Finder](https://support.apple.com/guide/mac-help/work-with-folders-and-files-in-icloud-drive-mchl1a02d711/mac).

HTML previews use local assets only. Hidden items, excluded paths and symbolic links remain outside the library. Opening a file leaves agent permissions unchanged.

### Create and organize files and folders

Select a library or folder and choose **File → New Note** (`⌘N`). You can also click the compose button beside the document list title or right-click a destination. In All Libraries, the note goes beside the open document. If you have several libraries and no document open, choose a library first.

**Your note is already a file.** Neon Ink creates `Untitled.md` right away and opens it in **Live Preview**. If that name is taken, it tries `Untitled 1.md`, `Untitled 2.md` and so on. Even a blank note stays in the folder until you move it to the Trash.

The title is selected for you. Type a name and press Return to start writing, or press Escape to keep the current name. The title names the file. Add a heading in the note if you want one in the Markdown. If the name is taken, choose a different one. To rename the file later, select it in the list and choose **Rename…** (⇧⌘E).

**Write in Live Preview or Source.** Press `⌥⌘U` to switch between them. Both save to the file as you type. Press `⌘S` to save immediately. Other apps, sync services and agents with access to the folder can see the file.

**Finish an unfiled note.** Choose **Resume Note** above the document list, check the name and folder, then save the note.

If Neon Ink can’t keep a recovery copy of an unsaved note, it cancels Quit. Check your storage and try again, or resume the note and save it to a library. Use **Discard Note** only if you no longer need the text. If the recovery file is damaged, Neon Ink keeps a copy and shows its location at launch.

Point to a library or folder in the sidebar, click **•••** and choose **New Folder**. You can also right-click it or use **⇧⌘N**. In All Libraries, choose a parent if you have more than one library. Type the name in the sidebar. Return creates the folder and Escape cancels. If the name is taken, edit it in place. The new folder takes keyboard focus. If you started from an unsaved note, focus returns to your writing instead. Empty folders stay visible after relaunch.

Folder counts show Markdown and HTML documents. When there are no notes, the list can show up to eight visible attachments directly inside the folder. Click a filename to reveal it in Finder, or choose **Show in Finder** to locate the folder. Large folders may show a partial list without a total. **New Note** targets the selected folder.

Creating an item leaves agent permissions unchanged and keeps your own work out of the review Inbox.

To organize saved files, select a document or folder and open **Library**, or right-click the item. Finish active edits and saves first.

- **Copy and Paste** (`⌘C`, `⌘V`) work within one library while Neon Ink is open. Select the folder or library where you want the copy, then paste. If the name is taken or has history from an earlier note, choose a new name or cancel. Choose **Copy** to confirm the new name and create the copy. **Show in Library** selects the copy without changing what’s open in the reader. Copies start without unsaved changes, annotations, approvals or reading history.
- **Move To…** (`⇧⌘J`) and **Rename…** (`⇧⌘E`) keep reading positions, unsaved changes and review history with the original. Drag an item onto a visible folder in the same library, or use **Move To…** for other destinations. The chooser shows the original path and dims excluded folders. When renaming a file, type just the name. The extension stays in place. Press Return to review the new path and links before confirming.
  - The preview checks saved documents for broken paths, changed destinations and links that still reach the moved item. For example, renaming one of two notes called Brief can make `[[Brief]]` open the other one directly. Check aliases and choices before you proceed.
  - Choose **Review Move…** or **Check Links** to see which links would stop working or open a different note. **Link Details** shows the original Markdown and any proposed change. Select the links you want to update.
  - Before choosing **Move & Update** or **Rename & Update**, review the list of notes that will change. Updating a link in another note clears any approval on that note. Leave the boxes unchecked to move or rename the item without editing other notes.
  - Updates preserve relative or library-root paths, queries and headings. If you already read the open note, it updates quietly. Earlier unread changes and edits from another app still appear for comparison. Wiki links, ambiguous references, HTML and links inside moved files stay untouched. Review those and any unsaved changes by hand.
  - Cancel leaves the files alone. If a file changes before the rename or move, Neon Ink keeps the name you entered. Choose **Check Links** again and select the updates you still want. If any repairs fail after the move, the item stays at its new path. Open the first listed note and check the remaining paths manually.
- **Move to Trash…** (`⌘⌫`) shows what you’re about to remove. Check the contents and resolve any unsaved changes first. Choose **Undo Move to Trash** on the receipt to return to the restored item if you haven’t navigated away. Until you quit, **Library → Undo Move to Trash** can bring back the last file or folder you moved to the Trash. You may lose approvals, versions saved for comparison and Inbox requests. Shared comments stay hidden. If the item changed or its old path is occupied, inspect it in Finder.
- **Remove from Neon Ink…** disconnects the entire library and permanently deletes its unsaved changes, private notes, shared comments and approvals. Save any changes you want to keep first. Files on disk stay unchanged. **Undo Move to Trash** can’t reverse this.

Folder copies and moves include attachments and Finder’s `.DS_Store`. Use Finder for other hidden or excluded contents, packages, hard links and symbolic links. Check permissions before copying locked files or read-only folders. If copying stops, inspect the hidden partial copy named in the error. Trash requires a writable Trash folder on the same volume.

### Import Obsidian Vaults

Choose **Open Obsidian Vault…** during setup, from **+** beside Libraries or from the **File** menu. You’ll edit the same files you use in Obsidian. For an ordinary folder, use **Choose Folder…** or press **⇧⌘O**.

Select a location from Obsidian’s local list and press Return to preview it. Check the parent names beside matching vault names or use **Browse** to find another folder. You can choose any notes folder, even without Obsidian installed. Neon Ink checks only the folder you choose.

Review skipped folders and unavailable files before adding the library. The totals include notes in [iCloud Drive](#icloud-drive). You can download them as you open them. You can open a vault even if an optional attachment is unavailable. If a folder or document blocks setup, choose **Show in Finder**, check that you can open it, then choose **Check Again** (⌘R).

If the vault is already inside a library, expand **Full paths** to check both locations. Open the selected folder directly if it appears in the sidebar. Excluded folders stay excluded. If the vault contains an existing library, open that library or browse to a separate folder. Your sharing settings stay the same.

**Add Library** leaves notes, attachments and Obsidian settings untouched. It creates no Inbox requests and gives agents no new access through Neon Ink.

Once indexing finishes, follow wiki links by name, alias or path. Choose **Browse tags** and select the vault to [find notes by tag](#tags-and-smart-collections). Before you [rename or move a note](#create-and-organize-files-and-folders), check which links will break or open a different file. The same links and embeds work in other Markdown libraries. When you compare saved revisions, Neon Ink shows the saved reference. Approving a revision covers only that note.

In **Read**, Neon Ink keeps single line breaks in a vault unless you turn on **Strict line breaks** in Obsidian. Reopen the note after changing that setting. In any Markdown library, `<br>`, `<br/>` and `<br />` start a new line, including inside table cells.

In a vault, **Read** hides paired `%% comments %%`. Switch to **Live** or **Source** to see and edit them. Comments still appear in searches and revision comparisons. They’re part of the revision you approve and can be read by agents with access to the note. Tags, tasks and attachments inside comments also count in [search filters and collections](#tags-and-smart-collections).

Editing a paragraph leaves other properties, comments and plugin blocks in place. You can read fenced Dataview and Tasks queries as code. Neon Ink doesn’t run Obsidian plugins or templates.

**Follow-up candidates.** Style callouts and highlights, preview embedded notes, sections and blocks in place and play local audio.

### Import from Bear

Choose **Import from Bear…** during setup, from **+** beside Libraries or in the **File** menu. To read an existing Markdown folder in place, use **Choose Folder** instead.

1. Choose a [Bear backup](https://bear.app/faq/backup-restore/) (`.bear2bk`), a TextBundle, a Markdown file or a folder of [exported notes](https://bear.app/faq/export-your-notes/). For Markdown with images or other attachments, choose the whole export folder.
2. Under **Save in**, choose a location outside the export and your libraries. Name a new folder. Archived and trashed notes are off by default.
3. Select **Preview**. Expand folders under **New folder** and review **Warnings**. Use **Back** to change your choices or refresh the preview after a new export.
4. Choose **Import** to save the previewed files and open the folder as a private library. Neon Ink never merges into an existing folder.

- **One file per note.** Write each selected note as a Markdown file in the chosen folder. Preserve existing subfolders in a Markdown export. Keep headings and nested tags such as `#work/projects` in the note. Tags never create extra folders or copies.
- **Portable attachments and links.** Copy images and other attachments into the destination, use relative paths and update links between notes once their filenames are known. Preserve dates when the export supplies them.
- **Review exceptions.** Flag filename conflicts and missing link targets. Skip locked notes and list them so you can unlock them in Bear. Preview changes to tags such as `#meeting notes#` and `#2026#`, including any names that would collide. Let the reader choose whether to include archived or trashed notes when the backup identifies them. Never silently overwrite a file.

Your original backup or export stays untouched. Importing creates no Inbox requests and gives agents no access to the new library through Neon Ink. If Neon Ink can’t find the note a link points to, it leaves the link as it is.

If the files are ready but the library didn’t open, check the new folder in Finder and try adding it again. Neon Ink also keeps a list matching Bear notes to their new files outside the library. If saving that list fails, try again without copying your notes a second time.

**For developers.** In `NeonInkCore`, run `BearImport.preview(source:destination:includeArchived:includeTrashed:)` off the main actor with a local export folder, single Markdown file, TextBundle or classic stored/deflated ZIP backup. Choose a **new** folder under an existing real parent outside the source. Show `notes`, `paths` and `warnings`, then rebuild the preview if either inclusion option changes. Both default to false. A single Markdown file has no access to sibling attachments, so select the export folder to include them.

Call `preview.commit()` after confirmation. It publishes the preview snapshot without merging into existing folders. A cleanup error names a hidden staging folder for manual inspection. Retry uses a fresh staging folder. Only after success should the caller register the folder privately and store `notePathsByID` in local app state. The converter creates no library, grant or review request.

The converter reads Bear’s `net.shinyfrog.bear` metadata in TextBundle `info.json`, including ISO creation and modification dates. It resolves note IDs from both Bear 3 TextBundle exports (`bear-note-unique-identifier`) and backups (`uniqueIdentifier`). Tag conversion covers letters, numbers, spaces, hyphens, underscores and nested paths. Check tags with emoji or other symbols and indented code blocks manually. Only fenced and inline code are protected during conversion. It handles inline Markdown links, Bear open-note URLs and simple wiki links. For Markdown exports, only attachments found in inline links are copied. Review omitted files and unresolved links in the preview, especially for HTML and reference links. Inputs are bounded to 20,000 entries, 256 MiB total, 64 MiB per file and 4 MiB per Markdown body. ZIP64, encrypted ZIPs and linked filesystem entries are unsupported. ZIP decompression uses Apple’s system zlib on Darwin, with no bundled third-party code or additional package dependency.

### Tags and smart collections

In Live or Source, click **Add tag** beside the formatting buttons. After you add a tag, look for the tag icon there. In a narrow window, open **Format**. You can also click the note’s title or right-click a note in the list and choose **Add Tag…**.

Type a name like `travel` or `travel/iceland`. Choose a tag from this library or **Create** to use a new name. Click your choice or press Return. Neon Ink adds the tag at the end of the note. Press ⌘Z to undo.

You can also type `#travel` right in a paragraph. As you type, the list shows tags from your library. It works with Autocomplete turned off. A space after `#` at the start of a line makes a heading.

Choose **Browse tags** in the sidebar or **File → Browse Tags…**. Pick a library or browse all connected libraries. Expand a tag to see its branches, or filter by any part of a tag path. A note tagged both `#travel` and `#travel/iceland` counts once under `#travel`. To add a tag to the open note, choose **Add to** beside the note’s name and confirm the tag.

Use ↑ and ↓ to select a tag, → to expand it and ← to collapse it. Press Return to move to the matches. Check the library and path, then click a document or use the arrow keys and Return to open it. Escape closes the browser without changing your place.

Select a tag and choose **Rename…** above the matches, or press Option-Return. Choose a library and enter the new name. Click **Preview Changes** or press Return. Renaming `#travel` to `#trips` also changes `#travel/japan` to `#trips/japan`. If the new tag already exists, **Merge Tags** combines them. There’s no automatic undo, and Neon Ink can’t separate merged tags for you.

Select a note in the preview to see the text before and after each edit. Step through the edits with `⌥⌘[` and `⌥⌘]`, or choose **Compare Full Note** to see them in context. In an Obsidian vault, the preview flags edits inside `%% comments %%` so you can check text that **Read** hides.

Check which folders were excluded and which notes Neon Ink skipped. Cloud-only files, unsaved changes and tags Neon Ink can’t safely edit stay untouched. If a note changes before saving starts, preview again. Updating a note clears its approval.

Compare the collection filters in the preview. Check which will change, which will stay the same and whether any filters would cancel each other out. Collections for the chosen library follow the new tag. Skipped notes that still use the old tag may drop out. **All Libraries** filters stay the same unless this is your only library and nothing was skipped. Collections for other libraries stay untouched. If the new tag would be too long or have too many levels for a filter, that collection stays the same and the preview tells you.

In the preview, use Tab or Shift-Tab to reach **Rename Tag** or **Merge Tags**. If only saved searches will change, choose **Update Collections**. Press Space to apply the changes or Escape to cancel.

Neon Ink saves notes first. Check the results for each collection. If a note can’t be saved, the filters stay unchanged. Choose **Preview Remaining** to finish the rename. If a collection changed or couldn’t be saved, your notes keep their changes. Choose **Preview Collections** to try just the filters again.

Open **Search text** (`⌥⌘F`) and choose one library or all connected libraries. Try `tag:travel -tag:archived "blue hour"` to find travel notes and skip archived ones. Use `is:untagged` for documents without tags. A parent like `tag:travel` includes `#Travel/Iceland` and counts each document once.

Search for `#travel` to see text matches. Choose **Search tag travel** (Control-Return) to include notes tagged only in YAML and notes with nested tags. Tag results show the matching branch. Add words to see excerpts instead. In Read, click a hashtag or select it with Control-T and press Return to search that document’s library. In Live Preview, Command-click the tag.

Type `tag:` or `-tag:` and use the arrow keys and Return to insert a tag. Continue typing to add another filter. For example, complete `tag:travel`, press Space and add `-tag:archived`. Counts cover the chosen scope before other filters apply. Press Control-Return while suggestions are open to search for the operator as text.

Type `has:` or `modified:` to see what each filter finds. Use the arrow keys and Return to choose one, then keep typing. For a range, select **Choose Dates…**. Set a start, an end or both, then click **Add Dates**. Try `tag:travel has:task -has:attachment modified:7d film` to find travel notes about film with unfinished tasks and no links to local files, last changed today or in the previous six days.

- `has:task` finds unchecked Markdown list items like `- [ ] Pack film`, including numbered and nested tasks. Use `-has:task` for documents without unfinished tasks. HTML files have no Markdown tasks.
- `has:attachment` finds local links and images like `[Guide](guide.pdf)`, `![Map](images/map.png)` and `![[Part.stl]]`. HTML links and images count too. Neon Ink recognizes a fixed list of common image, model, document, media, data and archive extensions, even if the file is missing. A name ending in `.zip` counts as an archive. Names ending in `.com` or `.app`, dotted note names like `[[2026.12.26]]`, web links, headings and links to Markdown or HTML files don’t count.
- `modified:today`, `modified:yesterday` and `modified:7d` use the file’s last change in your local time zone. Use `modified:2026-12-26` for one day or `modified:2026-12-01..2026-12-26` for both dates and the days between them. Leave one end open with `modified:2026-12-01..` or `modified:..2026-12-26`.

Each filter must match. Put a minus sign before a filter to exclude matches, as in `-modified:today`. Use double quotes to search for literal text like `"has:task"`. If a filter is unfinished, complete it or choose to find it as text before saving the search.

Search skips files stored only in iCloud. When Neon Ink can only index an excerpt or can’t parse a Markdown file, the file can still match a date. It won’t match either form of a task or attachment filter.

Neon Ink reads inline tags and the YAML `tags` and `aliases` properties at the beginning of Markdown files. Use a single value or a list. Quote YAML values that start with `#`. Properties stay in the source and out of the reading outline. You can use `&` and `*` as punctuation in text and comments. Neon Ink treats malformed or deeply nested headers, headers over 64 KiB and headers that use YAML anchors or alias references as ordinary Markdown. Rebuilding search restores the local index from your files.

The sidebar follows the folders you see in Finder. Add `#travel/iceland` and `#photography` to `Trips/Iceland.md` and either tag search finds the same file. Search for `tag:travel tag:photography` to require both.

**Save a search.** In **Search text** (⌥⌘F), enter a search or choose a library, then click **Save Collection…**. Name your collection and press Return to save. You can also add a reading filter before saving. For example, save `tag:travel -tag:archived "blue hour"` with **Favorites only** to keep your starred travel notes together. To start with just a reading filter, clear the search, choose **All Libraries** and open **Reading Filters**.

Task, attachment and date filters work in smart collections too. Save `tag:travel has:task -has:attachment modified:7d` with **Unread** and **Favorites only** to find starred travel notes you still need to read. The collection updates as you check off tasks, add attachments or change files. Relative dates follow your local calendar, so you don’t need to edit the search each day.

**Unread** includes notes you’ve never opened and notes that changed since you last read them. **Changed Since Last Read** shows only the latter. When you open an unread note, it stays in the list until you move on. Matches update as notes, tags and stars change.

Select a collection in the sidebar to see its scope and filters. Choose **Edit Filters…** to change what it includes. When you finish the last task, the open note stays in reach even after it leaves the list. Right-click the collection to edit, rename or remove it. You can also focus it and press ⌘Return to edit, ⌥Return to rename or ⌘Delete to remove. If its library is offline, reconnect the library. If you removed the library, edit the collection to choose another one.

Collections stay on this Mac, private from agents. Removing a collection leaves your notes and favorites unchanged.

**Proposed controls.** Let the tag picker edit the YAML list. Show search filters as removable chips.

## Inbox and review

Your **Inbox** (`⇧⌘I`) is dedicated to agent submissions for Markdown and HTML files. Agents request review when they need your attention. To receive a request for each changed save through Neon Ink, choose **Read & Write** and turn on **Send every agent edit to Inbox** in the library’s agent access settings. An agent that writes directly to a shared library can also call `request_review` for that revision. Previews and your own edits stay out of your **Inbox**.

- **Track pending submissions.** Neon Ink keeps one pending entry per document in your **Inbox**. Follow-up review requests can add an optional title, note, agent label or session reference without creating duplicate items. If you or an agent edit a pending submission without requesting review again, the entry stays in your **Inbox** labeled **Modified since submission**.
- **Find past requests.** The **Inbox** stays in the sidebar while requests are pending or the pane is open. Press ⇧⌘I or choose **Inbox** in the menu bar anytime, then choose **Reviewed**.
- **Follow edits in Changes.** Press ⇧⌘R to see the latest file changes and recorded agent edits, newest first. Check the agent, library and file names to tell sessions apart. Expand one to see how many times each file changed. Agents supply their own names and session details. Neon Ink leaves other file changes unlabeled. Choose a library or turn on **Changed since I read it** to narrow the list.
- **Check a file’s earlier version.** Changes offers **Compare with Last Read Version** when Neon Ink still has that version. When Neon Ink detects a later save, **Open Newer Version** takes you to the current copy, even when the text is the same. If a file moved or changed names, choose **Copy Relative Path** to check its old location. If the library is offline, choose **Reconnect Folder…**.
- **Inspect changes since your last read.** Press ⇧⌘D or choose **Compare with Last Read Version**. In Unified or Split, use ⌥⌘[ and ⌥⌘] to move between changes, or choose a heading from the list. **Show in Reader** opens that passage. Choose the info button to check which lines changed.
- **Compare with a pinned version.** Opening the **Review** inspector (`⌥⌘R`), opening a pending **Inbox** submission or leaving a comment pins that version as your review baseline separately from last-read tracking so later revisions stay comparable. Choose **Compare with Review Version** to inspect changes since then. Matching revisions are labeled inline, independently of approval. When two different revisions compare equal, open another available comparison from that result. To change the pinned version, open the comparison menu and choose **Use Current Version (…) for Future Comparisons**.
- **Keep review decisions separate.** Opening a submission leaves it in your **Inbox**. **Mark Reviewed** removes that request from the queue and offers **Undo**. You can then open the next named request. Resolving a comment closes a thread. **Approve** signs off on the exact saved revision. Only you can click **Approve** or **Revoke** in Neon Ink. Approval is bound to the exact revision (content hash and generation), so any later edit requires fresh approval while resolved threads stay resolved.
- **Compare HTML revisions.** In **Rendered**, wide windows open **Side by side**. Choose **One at a time** to give a report more room. Narrow sheets switch to one preview automatically. Choose the earlier or current version by name. Turn off **Link scrolling** to read different sections. **Source** shows the number of change groups and reveals edits such as accessible labels. Return to **Rendered** to find the same version, layout preference and reading positions. Previews use the saved standalone HTML and the global script setting. They cannot fetch the network or look up adjacent files in today’s library.

## Annotations and feedback

Choose **Read** for passage annotations and shared feedback on saved Markdown. You can also annotate isolated HTML previews.

- **Mark a passage.** Select text in Markdown or HTML. Choose **Highlight** (⇧⌘H) to save a private highlight immediately. Use **Undo** to remove it. Choose **Note** (⌥⌘N) for a private note or **Comment** for agent feedback. These actions are also on the selection’s context menu.
- **Resume a note or comment.** Escape or × collapses the note or comment you’re writing. **Resume** brings it back. If you select another passage, choose **Keep Original Quote** or **Use New Selection**. When Neon Ink cannot verify a quote, select it again. **Discard** has a session-only Undo. Unsent text survives closing the window but disappears when you quit Neon Ink.
- **Review before sharing.** Check the library, quote and message before turning a private note into a comment. **Keep Private** takes you back to your note. **Continue as Comment** leaves a draft. Choose **Share with Agents** when you’re ready. Use ⇧⌘Return to submit. **Save for future sharing** saves a comment that authorized agents can read if you later enable library access. Saving a comment never turns access on.
- **Keep notes private by default.** Highlights and notes stay on your Mac, even when a library has read-write access. Choose **Comment** to start a thread. For feedback, authorized agents see only the explicitly shared quote, its anchored revision, thread resolution state and thread messages. Surrounding context, character ranges, private notes, unsent comments and approval state stay local.
- **Keep decisions human-only.** Starting a thread, choosing what to share, editing or deleting private notes, resolving or reopening threads, reattaching moved anchors and approving revisions happen only in Neon Ink. Agents can read shared threads with `get_comments` and post replies with `reply_to_comment`.
- **Follow passages across revisions.** Anchors track quoted passages across edits to Markdown and HTML files. If a passage disappears or matches more than once, Neon Ink flags the annotation as **Missing** or shows the number of possible matches. Select the updated passage and choose **Move to Selected Passage…**.
- **Recover a discussion after switching branches.** If a deleted file returns to the same path with the same contents, private notes can reappear automatically. Shared threads stay hidden from agents. To share them again, open **Review**, choose **Restore Shared Comments…** and confirm **Restore and Share**. The file needs fresh approval.
- **Recover an unreadable annotation file.** If Review reports a damaged file, choose **Show in Finder**. Each file covers all libraries. Pause agent access before recovering shared comments. If a newer version of Neon Ink wrote the file, update first. To start with an empty store, quit Neon Ink, move the affected file to a private location outside your libraries and reopen the app. Keep the original for recovery.
- **Store annotations outside your folders.** Private notes and shared comment threads live in local app storage outside your library directories.
- **Future ideas.** Portable Markdown sidecar files for shared comments and inline accept or reject suggestions.

## HTML previews

Open an HTML file to preview it without leaving Neon Ink. JavaScript runs by default, including after edits. Open the lock menu in the preview toolbar to reach the JavaScript setting. You can also choose **Settings → Privacy → Run JavaScript in all HTML files**. The setting applies to open previews and both sides of a comparison.

HTML previews are read-only and block network access. You can select text, add private notes and share comments with either setting. Text inside a web component’s shadow tree can’t be annotated. Choose **Approve** in Review to approve the current revision.

**Local files in HTML previews.** Use relative paths such as `images/plot.png` for pictures, styles, scripts, fonts and media. Keep these files downloaded inside the library, outside hidden or excluded folders such as `vendor` and `build`. The preview blocks symbolic links and absolute `file://` URLs, even when they point inside the library. If a page looks incomplete, check its paths and use Finder to download any needed files from iCloud.

## Mermaid diagrams

Add a fenced `mermaid` block to a Markdown note. The surrounding text appears first, so you can keep reading while the diagram loads.

````markdown
```mermaid
flowchart LR
    Draft --> Review
    Review --> Revise
    Revise --> Review
    Review --> Approve
```
````

Click the diagram or choose **Zoom** to pan, magnify or go full screen. The viewer names the section and file. **Show in Document** returns to that diagram even after switching documents. **Fit** brings the whole diagram back into view. Choose **Source** to inspect the original text or **Copy** to reuse it. If a diagram can’t render, its source stays selectable and **Retry** runs the renderer again.

Diagrams render locally with a bundled copy of Mermaid. Turning off JavaScript in HTML previews leaves Mermaid diagrams available. Neon Ink caches rendered images on your Mac, outside your library.

## Rich documents and embeds

See [Writing Markdown for Neon Ink](../Sources/NeonInkDesktop/MarkdownGuide.md) for examples and differences between Read and Live.

| Format | What you can do |
| --- | --- |
| Markdown | Native reading and source editing, including tables, tasks and code |
| MP4 | Inline playback in **Read** and **Live** |
| HTML | [Isolated previews](#html-previews) for `.html` and `.htm` files |
| Mermaid | [Inline diagrams with zoom and selectable source](#mermaid-diagrams) |
| STL | [Local models with a thumbnail and a 3D viewer](#stl-models) |

| Format | Ideas for future versions |
| --- | --- |
| SVG and images | Scalable illustrations, image galleries, zoom and metadata |
| PDF | [Native previews, page links and search in scans](../ROADMAP.md#10-extended-file-handling) |
| CSV and TSV | Sortable, filterable tables |
| JSON and YAML | Collapsible structured data explorer |
| Source code | Syntax-highlighted file viewer |
| LaTeX | Rendered equations |
| GeoJSON | Interactive maps |
| Excalidraw | Drawing previews |

Ordinary relative links open local STL models. A future version could show interactive previews directly in a note.

```markdown
# Print iteration 3

![[gutter-hook-v3.stl]]
![[print-results.csv]]
![[comparison.html]]
```

Any future inline HTML preview would follow the same isolation and script settings as a standalone HTML file. A library link cannot bypass access restrictions.

## STL models

Choose **File → Open STL Model…** or follow a local link such as `[Inspect the hook](models/hook.stl)` in a Markdown document. The sheet opens in **Preview**. Switch to **3D** and drag to orbit, scroll or pinch to zoom, and double-click to reset. With the model focused, the arrow keys rotate, `+` and `−` zoom, and `0` resets the view. **Show in Document** returns to the link. For a standalone file, choose **Done**.

STL files store numbers without units. Choose the units used at export to label the dimensions. The choice does not rescale the model or change the file.

Neon Ink reads binary and ASCII STL files up to 64 MiB and two million triangles. Relative links respect library exclusions. Symbolic links in a model path are blocked. The preview watches the file and its parent folder while open. Remote filesystem edits and moves higher in the folder tree may require reopening the preview.

## Writing

Neon Ink opens editable Markdown in **Live** by default. Inbox reviews, links to headings, search passages and recovery of unsaved changes start in **Read**. HTML previews remain read-only.

- **Write in Live Preview.** Move the caret into a paragraph to reveal its Markdown. Command-click a link to follow it. Click a task box or press `⌥⌘Return` on its line to toggle it. Move the caret inside the brackets to edit the marker directly.
- **Link notes and add tags.** In Live or Source, type `[[` to find a note in this library. When names match, check the path above each filename. For example, choose the copy in `Trips` to link to `Trips/Iceland.md`. Type `[[Trips/Iceland#` for headings in that note or `[[#` for headings in your current text. Type `#` and start a tag to see tags used elsewhere in this note or indexed in other notes in this library, such as `#travel/iceland`. Click a suggestion or use ↑ and ↓, then Return or Tab. Escape closes the list. Files opened on their own suggest only their own headings.
- **Edit tables and media.** Click a cell to edit the whole pipe table, including the alignment row. Move outside the block to see the grid again. Incomplete tables stay editable as text. Click a local image or Mermaid diagram to edit its source. Choose **Read** to select text in a rendered table. [See examples and performance results](../experiments/live-preview/README.md).
- **Fold long notes as you write.** In Live, click the arrow beside a heading or parent list item, or put the insertion point in the section and press `⌥⌘K`. Copying across a fold includes the hidden Markdown. If you try to cut, replace or delete hidden text, the section opens first. Check the selection before trying again. Source always shows the whole note.
- **Fold more in Read.** Live can hide up to 3,000 lines at once, even in a longer note. If **Fold All** would exceed that limit, your current folds stay as they are. If your saved folds exceed it, Live shows the whole note. Choose **Switch to Read** in the notice to keep your place and see your saved folds.
- **Add images and STL models.** In Live or Source, paste a screenshot or drag files from Finder to the insertion point. You can also copy files in Finder and press `⌘V`. Put an image on its own line to see it in Live. In Live, put the insertion point in an STL link and choose **Preview Model** to open the [3D viewer](#stl-models). You can also Command-click the link. If an app copies both text and a picture of the text, Neon Ink pastes the text.
- **Switch views without losing your place.** The menu in the toolbar shows whether you’re in Read, Live or Source. In **Read**, choose **Live** or press `⌥⌘E` to start editing. Switch between **Live** and **Source** with `⌥⌘U`. Both share the same selection, undo history and formatting toolbar. Use `⌘B` for bold, `⌘I` for italic, `⌘E` for inline code, `⇧⌘K` for a link, `⌥⌘1` to `⌥⌘6` for headings and `⌥⌘0` for a plain paragraph. Return to the saved paragraph with `⌘Return`.
- **Save as you write.** Live and Source save directly to your Markdown file after a short pause, periodically during longer edits, and when you leave the note. Press `⌘S` to save immediately. Other apps, sync services and agents with access can see saved changes.
- **Preserve untouched bytes.** Atomic, revision-checked saves keep UTF-8 BOMs, line endings (LF, CRLF, CR or mixed), trailing newlines and untouched lines byte-for-byte. Opening and closing a document without edits leaves its bytes unchanged.
- **Recover unsaved edits.** If a save fails, Neon Ink tries to keep a private recovery copy outside your library folders. If it can’t save the copy, keep the editor open, copy your text somewhere safe, check your storage and press `⌘S` to try again. If a recovery copy is available, choose **Review Changes** in the reader, then **Restore Changes…** or **Discard Changes…** in the editor. Restoring your changes leaves the file untouched until you edit it or choose **Save**.
- **Reconcile conflicting edits.** If the file changes while you’re editing, choose **Compare with Saved File** or **Later**. Choosing **Later** keeps your edits and reading status. **Diff** opens at the first change. Choose **Use Saved Change** on individual changes, undo a merge, or switch to **Edit Text**. Review the result and check the confirmation before **Save Changes to File**. Another change to the saved file requires a fresh review. **Discard Changes and Use Saved File…** requires separate confirmation.
- **Future ideas.** Typewriter mode, slash commands, automatic list continuation, editing cells directly in the rendered grid, frontmatter editing, local revision history and HTML or PDF export.

### Dictate in a note

Open a Markdown note in a library and switch to **Live** or **Source**. Place the cursor where you want to write, or select the words you want to replace.

1. Press **⇧⌘M** (**⇧⌘V** if Write by Voice is on) or choose **Dictate on This Mac** from the microphone menu or **Edit**. Allow microphone access the first time.
2. Wait for the microphone and timer, then speak. The colored words are a preview. Press **Escape** in the editor to cancel. Leaving the editor for another window, a new note or another app also cancels recording.
3. Press the shortcut again or click **Insert**. The text goes where you started. **⌘Z** undoes the whole dictation.

Open the microphone menu and choose **Dictation Settings** to choose **⇧⌘M**, **⌃⇧D**, **⌃⇧M** or **⌃⇧V**. You can also turn on **Hold shortcut to talk** for both voice commands. With that option on, release any key in the shortcut to finish recording. The microphone stays on for up to 0.6 seconds after release to catch the end of your last word. Escape cancels immediately.

**Apple Speech** uses your Mac’s language and may need to download language files. For English, you can also download **Parakeet Unified English** (about 610 MB) in Dictation Settings. Removing Parakeet switches back to Apple Speech.

Dictation runs on your Mac and needs no AI provider. Neon Ink discards the audio and saves the inserted text like any other edit. You can also choose your shortcut and speech model in **Settings → Writing → Dictation → Options…**.

### Write by Voice

Talk naturally to write or edit your note. Open **Settings → Writing** and choose **Set Up…** next to **Write by Voice**. Choose a [provider](#get-suggestions-while-you-write) and model, then choose **Enable Write by Voice**. You can leave Autocomplete off or use a different provider and model for it.

While Write by Voice is on, it comes first in the microphone and Edit menus and uses your dictation shortcut. Press **⇧⌘V** to dictate locally. In the built-in Field Notes sample, your usual shortcut always runs **Dictate on This Mac**. Turning Write by Voice off restores local dictation across your libraries.

When you finish a voice edit, Neon Ink sends the transcript, full note, selection and starting cursor position to your chosen service. Audio stays on your Mac. Ordinary dictation still works locally.

Write by Voice turns speech into Markdown without a chat reply. It uses the selection, nearby text and spoken corrections to work out what belongs in the note.

For new Codex and Claude Code setups, **Use agent tools while writing** starts on. Turn it off to edit only the current note without sharing a library. OpenRouter supports current-note edits only. To use tools, [connect your agent](#work-with-an-agent) and share the current library first. The request also includes the note’s relative path and library ID. Try “Add the camera settings from my shoot log here.” The agent can consult other shared notes, use its configured tools and change other writable notes when asked. It skips requests for interactive approval during dictation. Use **Dictate on This Mac** for literal transcription.

To set a writing style, choose **Edit…** next to **Write by Voice** and expand **Writing style**. Enter instructions such as “Use sentence case for headings and turn action items into Markdown checkboxes.” Choose **Save Changes**. These instructions go to your chosen service with every voice edit. Neon Ink keeps the rules for applying changes separate. To reset the prompt, choose **Restore Default** and save.

1. In **Live** or **Source**, place the cursor near the passage you mean or select some text.
2. Press your dictation shortcut (**⇧⌘M** by default) or choose **Write by Voice** from the microphone menu or **Edit**. Speak a request like “Move the train booking to Done and check it off.” You can also dictate a paragraph and ask for a Markdown checklist.
3. Press the same shortcut again or click **Apply**. If you use **Hold shortcut to talk**, release the keys. To cancel before sending, press **Escape** while recording.
4. Neon Ink applies the changes and saves automatically. Press **⌘Z** once to undo the edit in the active note. Saves to other notes are separate.

If you type or the saved note changes while the service is working, Neon Ink keeps your changes and sets the response aside. For a single-note edit, choose **Retry** to send the same request with the updated note. If the agent request hasn’t been sent, you can still retry. Once sent, copy your transcript and check other notes for changes before trying again. Leaving the note discards the request. For excluded notes, standalone files and the built-in Field Notes sample, use **Dictate on This Mac** instead.

### Get suggestions while you write

Pause for a second in Live or Source to see the next few words in gray. Press **Tab** to insert them, **Escape** to dismiss them or keep typing. If you type the same words, the suggestion gets shorter as you go. When there’s text after the insertion point, the suggestion appears beside the line in a small box marked **AI**. Your note changes only when you press Tab, and **⌘Z** undoes it in one step.

Open **Settings → Writing** and choose **Set Up…** next to **Autocomplete**. Suggestions start off.

1. Choose a provider and model. Availability depends on your account.
   - **OpenRouter** uses your own API key and charges your OpenRouter account. Pick from the text models in its catalog. Models that always think before answering can be too slow to help. **Speed** prefers providers that start answering soonest and can cost more. **Balanced** also weighs price and reliability, or follows the default order in your OpenRouter account if you set one.
   - **Claude Code** uses your Claude plan. Choose Haiku, Sonnet or Opus.
   - **Codex** uses your ChatGPT plan. Choose a model available to your account.
2. To check your choice before saving, choose **Test**. This sends a sample sentence and can use credits.
3. Available libraries start checked. Uncheck any you want to leave out, then choose **Enable Autocomplete**. To change your choices or include libraries you add later, choose **Edit…**. Turning Autocomplete off keeps your choices.

If you need to sign in to Claude Code or Codex, follow the steps in Terminal, then return to **Writing**. Choose **Check again** if your models haven’t appeared. Switching accounts also changes the account that tool uses elsewhere on your Mac. Your plan’s limits apply.

When you pause, Neon Ink sends up to 1,000 characters before the insertion point and up to 500 after it. That can include text from nearby paragraphs. It sends nothing from [excluded notes](#libraries-and-discovery) or standalone files. With OpenRouter, Neon Ink asks for companies that don’t store the text. Your key stays in Keychain. Neon Ink checks your sign-in status with Claude Code or Codex before sending text. The service handles your sign-in. Neon Ink turns off tools, connected servers and saved conversations for suggestions.

While you type a tag or a `[[note link]]`, Neon Ink pauses AI suggestions and looks for matches on your Mac. Once you go back to writing, nearby text can include the tags and links you just wrote.

If suggestions stop, open **Settings → Writing** to see why.

### Check usage and spending

Open **Settings → Usage** and choose **7 days**, **30 days** or **This year**. Each period includes today. History starts when Neon Ink begins counting on this Mac. Opening, reading and typing counts cover the main workspace. They leave out separate windows for files opened from Finder.

**Estimated spend** combines OpenRouter charges reported to Neon Ink with Exa’s local research estimate. A cancelled request can still cost money even if Neon Ink never receives its price. Check your provider’s bill for the final amount. Claude Code and Codex show requests and any token counts they report. Neon Ink counts Codex requests when it sends them to the helper. It counts Claude Code requests when the helper starts returning an answer, finishes successfully or reports tokens used. A sign-in error alone doesn’t count. Requests cancelled or timed out before that response are missing from the Claude Code totals. Local transcription has no per-minute charge.

**Activity** separates estimated words typed from words accepted with Tab and words transcribed. A voice edit counts as applied when it changes the note. Undo leaves activity totals unchanged. Reading time includes Read and Live modes. It skips ten-second intervals with edits and pauses when the reader loses focus or you’re idle.

Neon Ink keeps daily totals on this Mac, outside your libraries. Usage history contains no document names, text, prompts or audio. Turn off **Keep usage history on this Mac** to stop counting. Choose **Clear History…** to remove all periods. This leaves your research budget and provider accounts unchanged.

### Where attachments go

Files already in this library stay where they are. Neon Ink copies other files into an `attachments` folder beside the note and saves pasted images there as PNG. The original files stay untouched. Other apps and people with access to that folder can see the copies.

If a name is taken, Neon Ink reuses an identical file or adds a number, such as `Map 2.png`. After a copy, choose **Show in Finder** to see the new files. Click the folder button in the editor to see the message again. **Undo** removes the Markdown links together and keeps the files. **Redo** restores the links without making more copies.

Use a note in a library. For a file opened on its own, add its folder as a library first. For an unsaved note, choose a folder and save there so the links stay valid. Choose original files outside excluded folders. Download files from outside the library in Finder first. If an app offers a file that hasn’t been saved yet, save it in Finder before dragging it.

Add up to 100 items at once. Images can be up to 25 MiB and STL files up to 64 MiB, with up to 128 MiB of copies per batch.

## Agent tools

In **Settings → Agents**, check each library’s access and [connect your agent](mcp.md#set-up-access). Choose **Manage…** to share a library with all clients as **Read Only** or **Read & Write**. New libraries stay private until you share them. While the server is on, you can close the reader window and pause access from the menu bar. Quit Neon Ink to disconnect.

An agent can browse nested tags, narrow a search by tag or folder, check a file’s availability and follow wiki backlinks. It can give you a Markdown note link without opening the app or downloading a cloud-only file. Your favorites, unsaved changes and approval history stay private.

With **Read & Write**, an agent can [move or rename a Markdown note](mcp.md#move-or-rename-a-note) within that library. Ask to see the destination and link changes first. A move keeps the note’s contents and approval. Repairing a link in another note changes that note and clears its approval.

Write and review actions require `read_write` access. You decide when to start a thread, resolve it, reattach its anchor or approve a revision.

| Task | Tools |
| --- | --- |
| Check Markdown support | `get_markdown_guide` |
| Discover | `list_libraries`, `list_documents`, `list_tags`, `search` |
| Read | `get_metadata`, `read_document`, `get_outline`, `read_section` |
| Explore links | `get_backlinks` |
| Write (`read_write`) | `create_document`, `move_document`, `update_section`, `replace_report` |
| Review and shared feedback | `request_review` (`read_write`), `get_comments`, `reply_to_comment` (`read_write`) |

Future tool ideas outside the current set include `append`, `tag`, `find_related`, `find_broken_links`, `get_changes`, `get_revision`, `diff`, `open_document`, `reveal_section`, `list_assets` and `attach_asset`.

For example, a future tool could open a proposal directly at “Alternatives” after finishing research while respecting user preferences and never granting script execution. See [architecture](architecture.md) for revision checks, file replacement and trust boundaries.

## Mac integration

### Link to a Markdown note or heading

Click the note title and choose **Copy Link**. To link to a section, filter the headings and click the link icon beside one. Paste the link into a task or calendar entry on this Mac, or use it as the destination of a Markdown link in another note. It contains the library ID, relative path and optional heading, so treat it like the note’s title. It needs the same connected library.

A link like `neonink://open?library=935EA984-6B45-4105-984B-1A129A95BBF5&path=Trips/Plan.md&heading=Day%20one` opens Read. Copy a fresh link after moving the file. For repeated headings, copied links include the occurrence and total in reading order. Recopy after reordering sections. If the title is missing or ambiguous, choose a section in the outline.

[Install the command-line helper](mcp.md#use-the-command-line) and run it from your project. Opening a file works without agent access.

```sh
neonink open ./plan.md --heading "Implementation"
neonink open "Field Notes/Day one.md"
```

Use the exact heading title. The helper sends an absolute path such as `neonink://open?file=/…/plan.md&heading=Implementation`. A successful exit means macOS accepted the request. Check Neon Ink for a missing note or an ambiguous heading.

- **Outside your libraries**, check the path and choose **Open File** to open just that file. Neon Ink asks before reading it. While that prompt is open, Neon Ink ignores additional links. If the path redirects to another file, open the original in Finder.
- **Inside a library**, links respect exclusions and offline folders. Reconnect an offline library to follow its links. To open an excluded file privately, choose it directly in Finder.

Opening a link never adds a folder or grants agent access. If an import is open, finish or cancel it first. Neon Ink will then handle the request.

Finder Quick Look, a Share extension, Spotlight, Apple Shortcuts, Services and menu bar capture remain ideas for later.

## Priorities

- **Core v1 workflow.** Reading, libraries, themes, full-text search, Quick Open, Markdown editing, HTML previews, Inbox, annotations, shared agent feedback over MCP, revision comparisons and human approval.
- **Organize your library.** [Manage files and folders](#create-and-organize-files-and-folders), [open an Obsidian vault](#import-obsidian-vaults), [import from Bear](#import-from-bear) or [find notes by tag](#tags-and-smart-collections).
- **Research.** [Collect a web page](#collect-a-web-page) or [cite a source](#find-sources-for-a-passage).
- **New in [1.0 beta 11](releases.md#10-beta-11).** [Changes and optional agent review](../ROADMAP.md#85-working-with-agents), [smart collections](#tags-and-smart-collections) and [everyday editing](#writing).
- **Next milestone.** [PDF previews and text recognition](../ROADMAP.md#10-extended-file-handling).
- **Follow-up candidates.** Structured data and additional embeds.
- **Longer term.** Knowledge graph, semantic search across your notes and iPhone and iPad clients.
