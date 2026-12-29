# Neon Ink macOS releases

To build an installer, use macOS 27 or later, Xcode 27 or later, Python 3.9 or later and
[uv](https://docs.astral.sh/uv/). The first build needs network access for uv
to fetch the pinned Finder layout dependencies and Python 3.11+ if needed.
Build on the architecture you want to distribute. Each DMG contains one architecture.

The current release line is **1.0 beta**. Use `1.0.0-beta.N`, incrementing N for
each public build until the project owner changes the release line. Publish each
beta as a **prerelease** on GitHub Releases. For an approved stable release,
substitute `X.Y.Z` (for example `1.0.0`) throughout the commands and paths below.
The packager derives the channel from the full `NeonInkVersion`.
Keep the public installation guide
and release notes in [Starlight](site/README.md). Link readers to
[neonink.app](https://neonink.app/) and its download routes.

## First beta with the new workspace

Lead the update notes and the GitHub prerelease with the [workspace reset notice](docs/install.md#install-the-beta). Make the warning visible before installation. Verify an update over beta 12 with synthetic notes, an unsaved draft and agent access enabled. The new workspace should show setup with no grants, keep the old data intact and open the same files when the folder is added again. Check that a second launch restores the new workspace.

## Local build

```sh
./script/release_macos.py 1.0.0-beta.1
cd .build/releases/v1.0.0-beta.1-local
shasum -a 256 -c *.sha256
open *.dmg
```

The default uses the current working tree and ad hoc signing. Repeating a version
replaces its local artifacts. Use this for local testing only. Drag **Neon Ink**
to **Applications**, eject the image and open the installed app.

In the signed app, install the CLI from Settings → Agents → Command Line. Check `neonink skill` offline. With a synthetic shared library, choose **Save Sign-In**. Verify `neonink doctor` and `neonink auth logout` through the installed link. Check the manual `pbpaste | neonink auth login` fallback as well. In a clean Codex profile, use **Open in Codex**, review the local plugin, install it and compare `list_libraries` with **Library access** in both the app and CLI. Check **Copy Prompt** in another clean profile. Confirm neither the prompt nor the plugin contains a token or library names.

In a test Grok Bot account, add a custom connector with **Type → Command** and **Run on → This computer**. Use **Copy Command** and the displayed arguments. Check `list_libraries` on the default port and again after changing the port and repeating setup. For **Other MCP app → HTTP Setup**, check that the preview masks the token and a single **Copy Configuration** works in private settings. Keep the copy out of logs and screenshots.

For Claude Desktop, follow the [signed app and update checks](script/claude-desktop-qa.md#signed-app-and-claude) with a clean test account. Record [Claude’s installer warning and macOS Keychain prompts](script/claude-desktop-qa.md#tell-the-prompts-apart) separately. Check both plugin descriptions in their host apps.

To check the command-line helper without installing, copy the app to a temporary
folder and run `"./Neon Ink.app/Contents/Helpers/neonink" --help` there. Open a
synthetic library and quit. From that library, run the helper with
`open ./plan.md --heading "Implementation"`. Verify the section opens in Read,
then try a copied heading link while the app is running. The helper is signed
before the enclosing app and the installer checks that it is executable.

The packager writes the Finder layout and custom volume icon to a temporary
writable image before compression and signing. Open the finished image in Finder
and check that the Still Lake artwork appears, the arrow points from Neon Ink
to Applications and both labels are readable. Finder draws the filenames and
can vary their height. Keep the background light behind both labels, including
when Finder shows the full “Neon Ink.app” name. Check the mounted disk icon
and repeat in both Light and Dark appearance.

All builds verify the finished disk image and mount it read-only. The script checks
the Applications shortcut, app signature, version, commit, update and crash
reporting settings, resource bundles, icons, licenses and Sparkle framework.
The installed executable’s architecture and UUID must match the build Mac and
the debug symbols. If verification fails, the previous DMG, checksum and symbols
stay together and the script stops before uploading them.

## Check a downloaded release

Use the `NeonInk-Review.zip` from the same GitHub release as the installer.
For a local check, run `./demo/prepare-review` at the commit being tested. It contains
two disposable libraries, an oversized report and the original checksums.
Run these checks on the build Mac using a fresh app profile, disposable
libraries and a test MCP client. Use macOS 27 or later. Keep your everyday
installation and libraries separate from the test profile.

1. Download the DMG for the Mac’s architecture and the matching `.dmg.sha256`
   from the same release. In their download directory, run
   `shasum -a 256 -c <checksum-file>` using the actual filename. Continue only
   if it reports `OK`. Drag **Neon Ink** to **Applications**, eject the image
   and open the installed app normally. Stop if Gatekeeper blocks it.
2. Unzip the samples. In Terminal, change to the **Neon Ink Review** folder,
   check that `commit.txt` matches the release commit and run
   `shasum -a 256 -c original.sha256`. Add **Field Notes** and **Journal** as
   separate libraries. Check that **Inbox** is empty and both grants and the
   server are off.
3. Open **Iceland → Shoot-Plan.md**. Check the diagram and follow the link to
   **Night-Watch.html**. Try a different time. **Large.html** should show the
   start of the source and a size warning, with no end marker. Switch to
   **Journal**, quit and reopen. Check that both libraries return.
4. Reopen the shooting plan and switch to **Read**. Select a sentence
   under **Scout the shore**. In
   **Review**, choose **Comment**, ask “Where should I stand for the midnight
   shot?” and choose **Save for future sharing**. Select another sentence,
   choose **Note**, type a unique reminder and choose **Save Private Note**.
   Run the [keyboard and VoiceOver checks](docs/accessibility.md#keyboard-and-voiceover)
   using that shared thread. Discard test drafts without sending them.
5. [Connect a test client](docs/mcp.md#set-up-access). Grant **Read & Write**
   only to **Field Notes**. Close the reader window and give the client this task.

   > Use only Neon Ink MCP. Check that Field Notes is the only shared library.
   > Read the comments on Iceland/Shoot-Plan.md and reply to my question.
   > Read the outline and the “Scout the shore” section. Preview a section
   > update that keeps the heading and adds one sentence about where to stand.
   > Show me the diff and wait before saving.

6. Check that the client saw only the shared question. The reply and preview
   should leave **Inbox** empty. Ask the client to save the preview with
   `update_section` and `preview: false`. Check that **Inbox** stays empty by default.
   Ask it to call `request_review` for the saved revision. Open **Inbox** from the menu bar.
   Expect one submission. In **Review**, choose **Compare with Review Version**,
   check the added sentence and **Resolve** the thread. Confirm approval is still separate.
   Choose **Approve**, then edit and save the plan outside Neon Ink. Check that
   approval clears and the thread stays resolved. Use this edit for the
   [appearance, resizing and motion checks](docs/accessibility.md#appearance-resizing-and-motion).
7. Leave **Shoot-Plan.md** open, quit Neon Ink and launch it again from
   Applications. Check that the revised plan and diagram reopen, the thread
   stays resolved and the edit still needs approval. Switch the diagram to
   **Source** and confirm that its label and code are readable.

### Check removal

In the same **Neon Ink Review** folder, save the final file list and checksums.
Only `Field Notes/Iceland/Shoot-Plan.md` should differ from the original.

```sh
find 'Field Notes' Journal -type f ! -name .DS_Store -exec shasum -a 256 {} + | LC_ALL=C sort -k 2 > final.sha256
diff -u original.sha256 final.sha256
```

[Revoke the test token](docs/mcp.md#control-or-stop-access) and confirm that
the client disconnects. Then [uninstall Neon Ink](docs/install.md#remove-neon-ink)
and run the following check.
An empty diff means the library files and their contents survived removal.
Record the version, build, commit, architecture and results.

```sh
find 'Field Notes' Journal -type f ! -name .DS_Store -exec shasum -a 256 {} + | LC_ALL=C sort -k 2 > removed.sha256
diff -u final.sha256 removed.sha256
```

## Notarize a test installer

1. Use a clean Git checkout and a fresh version.
   Run `script/verify` in that checkout. If you verified elsewhere, run
   `swift build` here first to install the pinned Sparkle tools.
2. Confirm the Developer ID Application certificate with
   `security find-identity -v -p codesigning`. Keep the existing Sparkle signing
   key for `app.neonink.NeonInk` in the login Keychain. The Developer ID certificate
   needs its own matching private key on this Mac.
3. Configure the Apple notary profile once with
   `xcrun notarytool store-credentials neonink-notary`. Enter the Apple Account,
   Team ID and app-specific password at the prompts. Use the production Sentry DSN.

```sh
export NEONINK_SIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)'
export NEONINK_NOTARY_PROFILE='neonink-notary'
export SENTRY_DSN='https://<key>@o<org>.ingest.us.sentry.io/<project>'
./script/release_macos.py 1.0.0-beta.1 --notarize
```

The script signs the app with hardened runtime, submits a temporary ZIP to
Apple and staples the resulting ticket to the app. It then signs and notarizes
the DMG, staples the image and validates both tickets, including the one on the
mounted app. The temporary ZIP stays out of GitHub Releases. The DMG, checksum and
symbols stay in `.build/releases/v1.0.0-beta.1-notarized/`. This build has production
updates and crash reporting enabled. The command skips GitHub and symbol uploads.

## Create a draft for testers

Use the [signing setup](#notarize-a-test-installer) above and push the verified
commit. Authenticate the GitHub CLI with release access to
`pandemicsyn/neonink`. Install the [Sentry CLI](https://cli.sentry.dev/commands/auth/)
and use `sentry auth login` or `SENTRY_AUTH_TOKEN`. Check `sentry auth status` and
confirm the account can upload debug files to the project named by `SENTRY_DSN`.

```sh
./script/release_macos.py 1.0.0-beta.1 --draft
```

This builds and notarizes a fresh DMG, signs the update feed and uploads matching
debug symbols to Sentry. The GitHub draft (marked prerelease only for betas)
contains the DMG, SHA-256 checksum, signed appcast XML and disposable review samples
for the current commit.
Local artifacts remain under
`.build/releases/v1.0.0-beta.1/`. The script never publishes a release.

## Publish a release

Run the [download checks](#check-a-downloaded-release) and confirm the
target commit and architecture. Local verification is sufficient for publication.
Verify that the GitHub draft and Sparkle feed include the matching section
from [release notes](docs/releases.md). Publish the tested
draft in place so the installer, checksum and feed keep their original bytes.
For stable releases use `--prerelease=false --latest` in place of
`--prerelease --latest=false` in this beta example.

```sh
gh release edit v1.0.0-beta.1 --repo pandemicsyn/neonink \
  --prerelease --latest=false --draft=false
```

Finish by [staging the feed and download links](#sparkle-updates) and
[deploying the site](site/README.md#deployment). The GitHub “latest” URL does
not select a prerelease.

## Crash reporting

Neon Ink sends crashes, review-store failures, document render traces and slow-render
logs to Sentry. Reporting is on by default and people can turn it off under
**Settings → Privacy → Share diagnostics**. Events carry no document text. Handled errors
send only their domain and code, `NSError` user info is dropped, file I/O tracing is
off, and the home directory is redacted from messages, breadcrumbs, logs, stack frames
and image paths.

Developer ID builds require `SENTRY_DSN`. Only drafts need the
[Sentry CLI](https://cli.sentry.dev) signed in with `sentry auth login` or
`SENTRY_AUTH_TOKEN`. The release script writes the DSN
into `Info.plist` with the `production` environment and a `neonink@<version>+<build>`
release. Every build writes `NeonInk.dSYM` beside the DMG, and drafts upload it to
the project the DSN names after notarization, so crash frames show function names
and lines. Local builds
report to the `local` environment only when `SENTRY_DSN` is set, and they never
require it. For `swift run`, export `SENTRY_DSN` to report to `development` with
every trace sampled. Production samples 10% of traces.

## Sparkle updates

Before building a release, add its highlights to [release notes](docs/releases.md)
under a heading such as `## 1.0 beta 2` or `## 1.0`. Keep each entry focused on what the
reader can do. Check the version and highlights in the generated feed before
publishing. Changes to the signed feed require a new signature.

Only Developer ID builds enable Sparkle. Stable installs receive only untagged
stable offers. Betas also accept the `beta` channel. Installing stable ends
beta enrollment. Stable builds check about once an hour by default. While running, signed betas schedule automatic
checks at randomized intervals of 60–90 minutes. Sleep and time spent offline
can delay discovery. Betas 1 and 2 retain their six-hour schedule until upgraded.
All Developer ID builds expose
**Neon Ink → Check for Updates…**. Installation requires confirmation. Local
DMGs and SwiftPM launches never check.

Build numbers follow release versions, independent of commit history. For
`X.Y.Z-beta.N`, use `(1000 + 100 × X + Y).Z.N`. Stable releases use 99 for
the last component. The packager accepts major versions through 89, minor
and patch versions through 99 and beta numbers 1–98. Each version gets one
public build. The new range sorts above beta 9 (build 711). Once testers
install a signed candidate, give any rebuild a new version or ask testers to
reinstall the final DMG manually. Sparkle treats same-version builds as equal.

Start with the latest deployed signed feed in the checkout, including when
building a maintenance branch. Each channel must advance, and a new beta
must be newer than stable. For example, 1.0.1 (1100.1.99) can ship after
1.1 beta 1 (1101.0.1). Sparkle offers the patch to stable users while beta
users keep the newer build. Stable 1.1 (1101.0.99) then supersedes both,
even if built from the same commit as its final beta.

Run `swift build` first to install the pinned Sparkle tools. The draft command
checks the public key, signs the final stapled DMG and the architecture’s
appcast, verifies both signatures and uploads the XML alongside the DMG.
Keep the release directory until the feed is deployed.

After the GitHub release is public, use an up-to-date checkout with the
Astro site and the same local artifacts. Run on the same architecture as the build.

```sh
./script/release_macos.py 1.0.0-beta.1 --stage-feed
```

This verifies both signatures, the channel and GitHub prerelease status, the checksum and all four
GitHub asset URLs, lengths and SHA-256 digests. It stages the XML in the site
directory. A stable release replaces older offers and retains any newer beta. A later beta carries
the stable item forward and leaves the three Apple silicon download routes in
`site/public/_redirects` unchanged. Until the first stable release those routes
follow betas. If the offer to retain changes after drafting, rebuild against the
current feed with a new version. Review and commit those files together, then deploy
the site normally.
The assets-only Worker serves `https://neonink.app/updates/appcast-arm64.xml`
(or `appcast-x86_64.xml` for Intel). GitHub Releases serves the DMG.
Keep the XML byte-for-byte intact, including during site rollbacks. Verify after deployment.
For a beta after stable, compare the feed with the beta artifact and all three
downloads with the current stable artifacts, adjusting the directory and DMG name.

```sh
arch=$(uname -m)
curl -fsSL "https://neonink.app/updates/appcast-$arch.xml" | cmp - "site/public/updates/appcast-$arch.xml"
dir=.build/releases/v1.0.0-beta.1
curl -fsSL https://neonink.app/download | cmp - "$dir"/NeonInk-1.0.0-beta.1-arm64.dmg
curl -fsSL https://neonink.app/download/checksum | cmp - "$dir"/*.dmg.sha256
curl -fsSL https://neonink.app/download/samples | cmp - "$dir"/NeonInk-Review.zip
```

Test an upgrade from an older installed beta using a disposable profile.
You can optionally repeat the install and upgrade on another Mac.

1. Choose **Check for Updates…**. Confirm the offer names both the installed
   beta and the available beta, even when they share the same numeric macOS
   version. Betas 1–5 can show only `1.0.0` for the installed version until
   they're updated. Check the highlights against the release notes. Cancel
   once to verify that installation requires confirmation.
2. Install and check **Help → What’s New** in both upgrade paths.
   - **Same workspace.** Check that the existing library reopens. Open
     **What’s New** from the sidebar, return to the same paragraph and
     relaunch. The sidebar prompt should stay dismissed.
   - **From beta 12 to a fresh workspace.** Start with an open note, an
     unsaved draft and agent access enabled. Expect setup, no grants and
     no sidebar prompt. Check that the old workspace and draft are intact.
     Add the folder again, open the note and relaunch. Check that the new
     workspace returns with agent access still off.
3. Check again. The up-to-date message should name the installed beta, such as
   **1.0 beta 5**. Choose **Neon Ink → About Neon Ink** and confirm the same
   label appears with the build number, such as **1.0 beta 5 (588)**.
4. When testing from a build that supports reminders, also let a scheduled
   check find an ordinary update while reading. Verify the sidebar and menu
   bar offer the update without interrupting reading. Open the offer from
   each location in separate runs and check for a single Sparkle dialog.

### Restoring a signing Mac

The public key is pinned in `script/appcast.py`. The matching private key is
in the publishing Mac's Keychain with a separate 1Password Document backup.
Restore that document on a trusted Mac using Sparkle's `generate_keys -f`
with `--account app.neonink.NeonInk`. Delete the exported copy after import.
Check the public key with the following command before cutting a release.

```sh
.build/artifacts/sparkle/Sparkle/bin/generate_keys --account app.neonink.NeonInk -p
```

Never generate a replacement key for existing installs or place private keys in
the repository, site, CI logs or Worker.
