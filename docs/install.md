# Install and try Neon Ink

Neon Ink requires a Mac with Apple silicon and macOS 27 or later. You can check both in **Apple menu → About This Mac**. You don’t need Xcode or an agent.

## Install the beta

**Before updating from beta 12 or earlier**, save any edits you want to keep, [export your custom themes](themes.md#settings--appearance) and back up your Mac. Beta 13 starts with an empty library list. Your Markdown, HTML and attachments stay where they are. [Add the same folders again](#open-a-folder) to open them.

The previous workspace stays on your Mac. Its recovery drafts, comments, approvals, saved collections, favorites and reading history won’t appear in the new workspace. Agent access starts off. To reconnect an agent, follow [Set up access](mcp.md#set-up-access).

Already running an earlier beta? Choose **Neon Ink → Check for Updates…**. Betas 1–5 may show your installed version as `1.0.0`. After updating, choose **Neon Ink → About Neon Ink** to confirm the beta number.

For a new installation, follow these steps.

1. [Download Neon Ink for Mac](https://neonink.app/download). You can [verify the download](#verify-the-download) before opening it.
2. Open the disk image, drag **Neon Ink** to **Applications** and eject the image.
3. Open **Neon Ink** from Applications. If macOS blocks the app, stop and leave your security settings in place.

### Verify the download

Save the [matching SHA-256 checksum](https://neonink.app/download/checksum) beside the disk image. Keep both original filenames. In Terminal, type `cd` followed by a space, drag the folder containing both files into Terminal and press Return. Type `shasum -a 256 -c` followed by a space, drag the checksum file into Terminal and press Return. Look for `OK` beside the disk image name. If the check fails, download both files again before continuing.

## Open a folder

On first launch, choose **Get started** to preview a theme, then **Continue**. **Skip to Folders** goes straight to the folder step. Night Desk plays during setup. **Mute music** remembers your choice. **Pause motion** stops the northern lights.

Use **Choose Folder…** or **File → Add Library…** to select a folder of notes. Neon Ink reads the files in place. Press **⌘K**, type part of a filename or path and press Return to open it. See [keyboard navigation and accessibility](accessibility.md) for more shortcuts.

If your folder is in [iCloud Drive](features.md#icloud-drive), you can browse by name and download individual notes as you open them. For offline reading, use **Keep Downloaded** in Finder before you go offline.

For an [Obsidian vault](features.md#import-obsidian-vaults), choose **Open Obsidian Vault…** to open the folder in place. For a [Bear backup or export](features.md#import-from-bear), choose **Import from Bear…** to preview the files and save them in a new folder. Both choices are also in the **File** menu.

To open a single Markdown file, press **⌘O** or choose **Open With → Neon Ink** in Finder. Its parent folder stays out of your libraries.

To try a review with sample documents, [download NeonInk-Review.zip](https://neonink.app/download/samples) and unzip it. Add **Field Notes** and **Journal** from **Neon Ink Review** as separate libraries. Your **Inbox** stays empty when you add existing files.

## Try your first review

You can try the first three steps with agent access off.

1. In **Field Notes**, open **Iceland → Shoot-Plan.md**. Choose **Read** to view the saved plan. Follow **Night watch** to open **Night-Watch.html** and try changing the time. Press **⌘[** to return to the plan.
2. Select a sentence under **Scout the shore**. Open **Review** (⌥⌘R), choose **Comment** and ask “Where should I stand for the midnight shot?” Choose **Save for future sharing**. Agents can read the question once you grant access to this library. If access is already on, the button says **Share with Agents**.
3. Select another sentence and choose **Note**. Check the quote, type a thought and choose **Save Private Note**.

To try a revision, [connect an agent](mcp.md#set-up-access) and grant **Read & Write** only to **Field Notes**. Leave **Journal** off. Try this prompt.

> Can you use Neon Ink to read my shared question in Iceland/Shoot-Plan.md, reply in the thread and preview a one-sentence addition to “Scout the shore”? Keep the heading and wait for me before saving.

If the preview looks right, ask the agent to save through Neon Ink and request review of the saved revision. Open the submission in **Inbox** and choose **Compare with Review Version** in **Review**. Read the reply and choose **Resolve** if it answers your question. Choose **Approve** when you’re happy with this revision. A later edit clears approval.

## Privacy and updates

- Agent access starts off. All connected apps, including a paired Claude Desktop extension, can read shared comments in the libraries you share. Permission to use research credits is separate. Private notes and drafts stay outside MCP. [Check what agents can access](mcp.md#what-agents-can-access), including how separate filesystem tools affect privacy.
- [Dictation](features.md#dictate-in-a-note) transcribes audio on your Mac. [Edit by Voice](features.md#edit-a-note-by-voice) is off by default. When enabled, finishing a voice edit sends your transcript, full note, selection, cursor position and writing instructions to the selected service, even if automatic suggestions are off. Turn it off in **Settings → Suggestions**. Audio stays on your Mac.
- HTML previews block network access and run JavaScript by default, including after edits. To turn scripts off, use **Settings → Privacy → Run JavaScript in all HTML files**.
- The beta sends crash reports, errors and rendering diagnostics to Sentry by default. Reports omit document text and error details and hide your home folder in file paths. To opt out, turn off **Share diagnostics** in the same pane.
- While running, Neon Ink checks for updates about once an hour on stable releases and every 60–90 minutes on betas. It asks before installing. To check now, choose **Neon Ink → Check for Updates…**. Choose **Update available** in the sidebar or the agent menu to read the highlights before installing. Critical updates can open the update dialog directly.
- Open **Help → What’s New** anytime. When an update keeps your workspace, you can also open **What’s New** in the sidebar or dismiss it for that version. A fresh workspace skips the sidebar prompt. Press Escape to return to your document.

## Remove Neon Ink

1. Save your work and choose **Neon Ink → Quit Neon Ink**.
2. In Finder, open **Applications** and move **Neon Ink** to the Trash.

Your notes and folders stay where they are. App data and Keychain items stay on your Mac.
