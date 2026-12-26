# Install and try Neon Ink

Neon Ink 1.0 beta 7 requires a Mac with Apple silicon and macOS 27 or later. You can check both in **Apple menu → About This Mac**. You don’t need Xcode or an agent.

## Install the beta

Already running an earlier beta? Choose **Neon Ink → Check for Updates…**. Betas 1–5 may show your installed version as `1.0.0`. After updating, choose **Neon Ink → About Neon Ink** to confirm the beta number.

For a new installation, follow these steps.

1. [Download Neon Ink for Mac](https://neonink.app/download). You can [verify the download](#verify-the-download) before opening it.
2. Open the disk image, drag **Neon Ink** to **Applications** and eject the image.
3. Open **Neon Ink** from Applications. If macOS blocks the app, stop and leave your security settings in place.

### Verify the download

Save the [matching SHA-256 checksum](https://neonink.app/download/checksum) beside the disk image. Keep both original filenames. In Terminal, type `cd` followed by a space, drag the folder containing both files into Terminal and press Return. Type `shasum -a 256 -c` followed by a space, drag the checksum file into Terminal and press Return. Look for `OK` beside the disk image name. If the check fails, download both files again before continuing.

## Open a folder

On first launch, choose **Get started** to preview a theme, then **Continue**. **Skip to Folders** goes straight to the folder step. **Explore a sample note** lets you try the reader without adding a library. Night Desk plays during setup. **Mute music** remembers your choice. **Pause motion** stops the northern lights.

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

If the preview looks right, ask the agent to save through Neon Ink. Open the submission in **Inbox** and choose **Compare with Review Version** in **Review**. Read the reply and choose **Resolve** if it answers your question. Choose **Approve** when you’re happy with this revision. A later edit clears approval.

## Privacy and updates

- Agent access starts off. Every client with the same token can read shared comments in libraries you grant it access to. Private notes and drafts stay outside MCP. [Check what agents can access](mcp.md#what-agents-can-access), including how separate filesystem tools affect privacy.
- HTML previews block network access and run JavaScript by default, including after edits. To turn scripts off, use **Settings → Privacy → Run JavaScript in all HTML files**.
- The beta sends crash reports, errors and rendering diagnostics to Sentry by default. Reports omit document text and error details and hide your home folder in file paths. To opt out, turn off **Share diagnostics** in the same pane.
- Neon Ink checks for updates every 60–90 minutes while running and asks before installing. To check now, choose **Neon Ink → Check for Updates…**. Choose **Update available** in the sidebar or the agent menu to read the highlights before installing. Critical updates can open the update dialog directly.
- After upgrading, open **What’s New** in the sidebar or dismiss it for that version. Reopen the bundled notes from **Help → What’s New**. Press Escape to return to your document.

## Remove Neon Ink

To remove just one library, save any drafts you need, right-click the library in the sidebar and choose **Remove from Neon Ink… → Remove**. This revokes agent access through Neon Ink and permanently deletes local drafts, private notes, shared comments and approvals for this library. Your files stay in their folder.

To uninstall the app, you can leave your libraries connected.

**Optional if you used Exa in the source build.** You can leave your key in Keychain. If you’d like to remove this Mac’s copy, choose **Settings → Research → Remove Key** before you quit. This turns off Exa for all libraries in Neon Ink. It doesn’t revoke the key at Exa or change your saved notes.

1. Save any drafts you want to keep. In **Settings → Agents → Advanced**, turn off **Launch at Login** if it’s on.
2. If you ever turned on **MCP Server**, expand **Connect an agent app** in **Settings → Agents** and choose **Revoke… → Revoke & Turn Off** if available. Turning on the server creates a Keychain token even if no agent connects. Wait for **Copy Token** and **Revoke…** to disappear. If you see a Keychain error, restore Keychain access and retry revocation even if the server says **Off**. Remove the connection and any copied token from your agent’s configuration.
3. Choose **Neon Ink → Quit Neon Ink**. Closing the reader alone can leave the server running.
4. Move **Neon Ink.app** from **Applications** to the Trash. Keep your library folders.

To keep local notes, shared discussions, approvals, drafts and reading positions for a reinstall, leave the app’s data in place. To remove that data from the default setup, use **Finder → Go → Go to Folder…** and open `~/Library/Application Support/`. Back up the **NeonInk** folder, check that it contains no library you want to keep, then move just that folder to the Trash. This removes local review history for **all** libraries.

macOS stores preferences separately, including whether the server starts on launch. To reset the installed app’s preferences too, quit the app and run `defaults delete app.neonink.NeonInk` in Terminal. This does not revoke tokens. If you removed the app before turning off **Launch at Login**, check **System Settings → General → Login Items & Extensions**.
