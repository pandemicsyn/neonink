# Neon Ink macOS betas

Use a Mac with macOS 26+, Swift 6.2, Python 3.9+ and Xcode command line tools.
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
There is no automatic updater.
