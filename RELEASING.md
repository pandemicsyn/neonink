# Neon Ink macOS betas

Use a Mac with macOS 26+, Swift 6.2.3 or later, Python 3.9+ and Xcode command line tools.
Build on the architecture you want to distribute. Each DMG contains one architecture.

## Local build

```sh
swift test
python3 -B -m unittest discover -s script
./script/release_macos.py 0.1.0-beta.1
cd .build/releases/v0.1.0-beta.1-local
shasum -a 256 -c *.sha256
open *.dmg
```

The default uses the current working tree and ad hoc signing. Repeating a version
replaces its local artifacts. Use this for local testing only. Copy Neon Ink to
Applications and check a Markdown document with math, a small HTML report and an
oversized report. Check that switching libraries and relaunching work.

## Stage a beta for testers

Use a clean, pushed commit with passing tests and a fresh version number. Confirm
that the signing certificate is in your keychain with
`security find-identity -v -p codesigning`. Configure a Keychain profile once with
`xcrun notarytool store-credentials neonink-notary` and authenticate the GitHub
CLI with release access to pandemicsyn/neonink.

```sh
export NEONINK_SIGN_IDENTITY='Developer ID Application: Your Name (TEAMID)'
export NEONINK_NOTARY_PROFILE='neonink-notary'
./script/release_macos.py 0.1.0-beta.1 --draft
```

This signs with hardened runtime, submits the DMG to Apple, staples and validates
the ticket, then uploads the DMG and SHA-256 checksum to a **draft prerelease**
targeting the current commit. Artifacts remain under
`.build/releases/v0.1.0-beta.1/`. The script never publishes a release.

Before publishing manually, verify the checksum, test a downloaded build on a
second Mac, confirm the target commit and architecture, and write the release
notes. Keep the prerelease flag enabled. Increment the beta number for each cut.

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
