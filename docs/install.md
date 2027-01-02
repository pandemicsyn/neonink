# Install Neon Ink on your Mac

You’ll need a Mac with Apple silicon and macOS 27 or later. Check both in **Apple menu → About This Mac**.

1. [Download Neon Ink for Mac](https://neonink.app/download). You can [verify the download](#verify-the-download) before opening it.
2. Open the disk image, drag **Neon Ink** to **Applications** and eject the image.
3. Open **Neon Ink** from Applications. If macOS blocks the app, keep your security settings in place. Download a fresh copy and [verify it](#verify-the-download) before trying again.

[Open a folder](guides/open-folder.md) or [try Field Notes](guides/field-notes.md). You can skip writing tools and email updates. If you sign up for updates, Neon Ink sends the email address you enter.

## Verify the download

1. Save the [matching SHA-256 checksum](https://neonink.app/download/checksum) beside the disk image. Keep both original filenames.
2. In Terminal, type `cd` followed by a space. Drag the folder containing both files into Terminal and press Return.
3. Type `shasum -a 256 -c` followed by a space. Drag the checksum file into Terminal and press Return.

Look for `OK` beside the disk image name. If the check fails, download both files again before continuing.

## Privacy and updates

The beta sends crash reports and diagnostics by default. Turn off **Share diagnostics** in **Settings → Privacy** to opt out. [What stays on your Mac](guides/privacy.md)

Choose **Neon Ink → Check for Updates…** to check now. The app also checks about once an hour while it’s running. It asks before installing. Choose **Help → What’s New** to see the [release notes](releases.md).

## Remove Neon Ink

Save your work and choose **Neon Ink → Quit Neon Ink**. In Finder, open Applications and move Neon Ink to the Trash. Your notes, folders, app data and Keychain items stay on your Mac.
