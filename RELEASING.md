# Neon Ink macOS betas

Use a Mac with macOS 27 or later, Xcode 27 or later and Python 3.9 or later.
Build on the architecture you want to distribute. Each DMG contains one architecture.

## Local build

```sh
./script/release_macos.py 0.1.0-beta.1
cd .build/releases/v0.1.0-beta.1-local
shasum -a 256 -c *.sha256
open *.dmg
```

The default uses the current working tree and ad hoc signing. Repeating a version
replaces its local artifacts. Use this for local testing only. Drag **Neon Ink**
to **Applications**, eject the image and open the installed app.

Both builds verify the finished disk image and mount it read-only. The script checks
the Applications shortcut, app signature, version, commit, update and crash
reporting settings, resource bundles, icons, licenses and Sparkle framework.
The installed executable’s architecture and UUID must match the build Mac and
the debug symbols. If verification fails, the previous DMG, checksum and symbols
stay together and the script stops before uploading them.

## Check a downloaded beta on a second Mac

1. Use a fresh account on macOS 27 or later. Download the DMG for the Mac’s
   architecture and the matching `.dmg.sha256` file from the same release.
   In their download directory, run `shasum -a 256 -c <checksum-file>`, substituting
   the actual filename. Continue only if it reports `OK`. Open the image, install
   as above and launch normally. Treat a Gatekeeper warning as a release blocker.
2. Use a disposable copy of a Markdown project. Record its files and checksums
   outside the library. Open a note with a Mermaid diagram, a small interactive
   HTML report and an HTML report larger than 2 MiB. Check that the last one
   shows a bounded source preview. Switch libraries, quit and reopen.
3. Follow the [first review](README.md#install-and-try-neon-ink) and
   [MCP setup](docs/mcp.md#set-up-access) with a test client. Check the server
   and library start off. Grant access only to the test library. Leave a private
   note alongside the shared question. Verify the client can read just the shared
   thread, reply and revise the document while the reader window is closed.
4. Reopen the reader. Compare, resolve and approve the revision. Make one more
   change and confirm approval clears. Record the new checksums and account for
   every change. Follow the [removal instructions](README.md#remove-neon-ink)
   and verify the client disconnects and the library still matches the final
   file list and checksums. Record the version, build, architecture and results.

## Stage a beta for testers

1. Use a clean, full Git checkout of the pushed commit and a fresh beta number.
   Run `script/verify` in that checkout. If you verified elsewhere, run
   `swift build` here first to install the pinned Sparkle tools.
2. Confirm the Developer ID Application certificate with
   `security find-identity -v -p codesigning`. Keep the existing Sparkle signing
   key for `app.neonink.NeonInk` in the login keychain. Configure the Apple
   notary profile once with `xcrun notarytool store-credentials neonink-notary`.
3. Authenticate the GitHub CLI with release access to `pandemicsyn/neonink`.
   Install the [Sentry CLI](https://cli.sentry.dev/commands/auth/) and use
   `sentry auth login` or `SENTRY_AUTH_TOKEN`. Check `sentry auth status` and
   confirm the account can upload debug files to the project named by `SENTRY_DSN`.

```sh
export NEONINK_SIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)'
export NEONINK_NOTARY_PROFILE='neonink-notary'
export SENTRY_DSN='https://<key>@o<org>.ingest.us.sentry.io/<project>'
./script/release_macos.py 0.1.0-beta.1 --draft
```

The script signs the app with hardened runtime, submits the DMG to Apple, staples
and validates the ticket, then verifies the mounted app. It signs the update feed
and uploads matching debug symbols to Sentry. The GitHub **draft prerelease**
contains the DMG, SHA-256 checksum and signed appcast XML for the current commit.
Local artifacts remain under
`.build/releases/v0.1.0-beta.1/`. The script never publishes a release.

Before publishing manually, verify the checksum, test a downloaded build on a
second Mac, confirm the target commit and architecture, and write the release
notes. Keep the prerelease flag enabled. Increment the beta number for each cut.

## Crash reporting

Neon Ink sends crashes, review-store failures, document render traces and slow-render
logs to Sentry. Reporting is on by default and people can turn it off under
**Settings → Appearance → Send Crash Reports**. Events carry no document text. Handled errors
send only their domain and code, `NSError` user info is dropped, file I/O tracing is
off, and the home directory is redacted from messages, breadcrumbs, logs, stack frames
and image paths.

Drafts require `SENTRY_DSN` and the [Sentry CLI](https://cli.sentry.dev) signed in
with `sentry auth login` or `SENTRY_AUTH_TOKEN`. The release script writes the DSN
into `Info.plist` with the `production` environment and a `neonink@<version>+<build>`
release. Every build writes `NeonInk.dSYM` beside the DMG, and drafts upload it to
the project the DSN names after notarization, so crash frames show function names
and lines. Local builds
report to the `local` environment only when `SENTRY_DSN` is set, and they never
require it. For `swift run`, export `SENTRY_DSN` to report to `development` with
every trace sampled. Production samples 10% of traces.

## Sparkle updates

Only Developer ID betas enable Sparkle. They check every six hours and expose
**Neon Ink → Check for Updates…**. Installation requires confirmation. Local
DMGs and SwiftPM launches never check. Use a full Git checkout because the
commit count is the build number. Each new beta needs a higher count.

Run `swift build` first to install the pinned Sparkle tools. The draft command
checks the public key, signs the final stapled DMG and a single-entry beta
appcast, verifies both signatures and uploads the XML alongside the DMG.
Keep the release directory until the feed is deployed.

After the GitHub prerelease is public, use an up-to-date checkout with the
Astro site and the same local artifacts. Run on the same architecture as the build.

```sh
./script/release_macos.py 0.1.0-beta.1 --stage-feed
```

This verifies the signatures, release status, asset URL, length and GitHub
SHA-256 digest. It stages the XML in the site directory for review without
running git add or deploying. Commit the file and deploy the site normally.
The assets-only Worker serves `https://neonink.app/updates/appcast-arm64.xml`
(or `appcast-x86_64.xml` for Intel). GitHub Releases serves the DMG.
Keep the XML byte-for-byte intact, including during site rollbacks. Verify after deployment:

```sh
arch=$(uname -m)
curl -fsSL "https://neonink.app/updates/appcast-$arch.xml" | cmp - "site/public/updates/appcast-$arch.xml"
```

Test Check for Updates from an older installed beta on another Mac. Verify that
the new build reopens with the existing library and reports no further updates.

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
