# Claude Desktop extension QA

## Helper without Keychain or Claude

Safe on any Mac, and part of the normal test suite.

```sh
script/check --filter 'AgentServerModelTests/testPackagedDesktopHelperWithoutKeychain'
```

The test signs a temporary copy of the debug helper ad hoc, packages it with the app’s archive code, unpacks the extension and runs the exact command in its manifest. Separate pair, forget and server processes share a synthetic secret in a temporary file. The file storage is compiled only into debug builds. Before sending the secret, the test asks the helper to confirm it will use the file and stops otherwise. It covers signature checks by audit token, both handshakes, library permissions, pause, rotation, port changes, restart, disconnect and revocation. It can’t show Keychain prompts, Developer ID checks or how Claude installs the extension.

## Developer ID helper without Keychain storage

Opt in on a Mac with a Developer ID Application identity installed. No Claude installation is needed.

```sh
NEONINK_QA_DEVELOPER_ID='Developer ID Application: Example Company (TEAMID)' NEONINK_QA_TEAM_ID=TEAMID \
  script/check --filter 'AgentServerModelTests/testDeveloperIDHelperWithoutKeychain'
```

The test signs a temporary copy of the debug helper with hardened runtime and runs the same steps as the test above. Packaging and pairing use the app’s own signing requirement: an Apple certificate chain, the `neonink` identifier and your Team ID. It also checks that another team and an ad hoc copy are refused before any secret is sent. Expect one passed test with no skips.

The app and helper use synthetic credentials in memory and a temporary file. `codesign` uses your signing key, so macOS may ask for access. Choose **Allow** to approve just this use. The helper isn’t notarized or timestamped. This test can’t show how a release build’s helper uses Keychain or how Claude installs the extension.

To check a packaged release without using a signing key, run:

```sh
codesign --verify --strict -R='anchor apple generic and identifier "neonink" and certificate leaf[subject.OU] = "TEAMID"' \
  "/path/to/Neon Ink.app/Contents/Helpers/neonink"
```

## Helper with Keychain

Run only on a disposable macOS account with an unlocked, empty login keychain. No Claude installation is needed. The normal release helper has no QA override.

```sh
NEONINK_QA_SIGN_AS=- script/check --filter 'AgentServerModelTests/testSignedDesktopHelper'
```

To exercise Developer ID signing, replace the dash with the quoted identity, for example `NEONINK_QA_SIGN_AS='Developer ID Application: Example Company (TEAMID)' script/check --filter 'AgentServerModelTests/testSignedDesktopHelper'`. Supply an identity already installed in the test account. The test copies the built helper to a temporary `Neon Ink.app/Contents/Helpers/neonink`, signs that copy with hardened runtime and uses it to pair and forget. It then packages the helper as an extension, unpacks it and runs the server command from the manifest. It does not launch a GUI or notarize a bundle. Ad hoc signing tests process launch and same-binary Keychain access. It has no trusted Team ID, cannot pass the production pairing check and cannot verify Keychain continuity across signed updates.

The fixture pins the helper identifier to `neonink`, the identifier in shipped releases, and checks the running process by audit token before sending any credential. Both `testSignedDesktopHelper` and `testPackagedDesktopHelperWithoutKeychain` use an identifier-only requirement. `testDeveloperIDHelperWithoutKeychain` uses the shipped requirement, which also checks for an Apple signature and the app’s Team ID. Check a packaged build with `codesign -dvv "/Applications/Neon Ink.app/Contents/Helpers/neonink"` and compare the TeamIdentifier to the app’s.

The test uses the same temporary PersistenceStore and private UserDefaults suite as the server tests. It reserves loopback ports and uses an in-memory app credential store. The helper alone uses a Keychain item under `app.neonink.test.desktop-helper` with a unique account derived from the temporary state path. The production SecItem backend uses the default Keychain. Targeting a file requires the deprecated SecKeychain APIs. This test leaves the search list and default keychain unchanged. Never run it under a personal account.

The test pairs through stdin, keeps one helper running over pipes, and checks both handshakes, the catalog, no grants, a read, refused write, exclusions, pause, resume, rotation, port change, restart, disconnect and revocation. Expect one passed test with no skips. Cleanup calls the same signed helper to delete only its test item, stops the server and removes the temporary directories and preferences suite. If the process is killed, discard the disposable account.

## Other clients through the helper

`neonink mcp` connects clients that still use the older handshake with the shared token. To test an installed Codex with the exact copied example, run the following command.

```sh
NEONINK_QA_CODEX="$(command -v codex)" script/check --filter 'MCPEmbeddedHTTPJourneyTests/testHelperServesClientsWithOlderHandshakes'
```

The test uses temporary libraries, an empty Codex home and a random token held in memory. It lists tools without a login, model call or Keychain access. Without `NEONINK_QA_CODEX`, it still runs the helper but leaves Codex out.

## Validate a synthetic extension

To inspect the generated archive without Claude or Keychain, provide an empty temporary destination and a local MCPB CLI. The test uses the app icon and a placeholder helper. Neither the app nor the verification suite requires the CLI.

```sh
directory=$(mktemp -d)
NEONINK_QA_ARCHIVE="$directory/Neon Ink.mcpb" script/check --filter 'ClaudeDesktopTests/testArchiveIsSelfContained'
mcpb unpack "$directory/Neon Ink.mcpb" "$directory/unpacked"
mcpb validate "$directory/unpacked/manifest.json"
```

Check that the archive contains only manifest.json, icon.png and an executable server/neonink, then remove the temporary directory you created. The layout and `${__dirname}` command follow the official [binary example](https://github.com/modelcontextprotocol/mcpb/tree/main/examples/calculator-rust). The MCPB docs don’t say how Claude handles executable permissions or code signatures during installation, so confirm that the helper starts in the signed test below.

## Signed app and Claude

Use a separate clean macOS user and test Claude profile. Never use personal libraries. Install a Developer ID signed, notarized build in Applications. Use two synthetic folders, each with a guide.md, and put a second note in an excluded Drafts folder in the first library.

1. With Claude absent, check the install guidance. Check that a disk image launch asks you to move the app. Confirm that an unsigned development build cannot pair.
2. Install Claude. Search Settings for Claude, Claude Desktop and extension. Confirm each finds Agents. With the server off, cancel the connection sheet. Verify access stays off. Connect with no grants, approve the extension in Claude, check that its helper starts and ask it to run list_libraries. Expect no libraries.
3. Share only the first folder read-only. Verify the name, access level, successful guide read, denied Drafts read and refused create. Check Activity. Confirm the second folder remains private.
4. Pause, resume, change the port, replace the general token and relaunch both apps. Verify the helper recovers without another install or Keychain prompts. Repeat after a signed update that keeps the same workspace. Move Neon Ink between /Applications and ~/Applications and reopen it. The extension should keep working without Reconnect.
   - In a separate disposable account, pair the signed beta 12 helper and share the first test folder. Update to the signed build with a fresh workspace. Verify access is off, no grants remain in the new workspace and the old helper can’t read the guide. Install and pair the current extension. Check that `list_libraries` is empty and the old helper still can’t read. Share the first folder again and verify only the new helper can read the guide.
5. Check the off and paused messages separately. Disconnect, then verify the extension cannot read while a separately authorized client still can. Reconnect and revoke all access. Re-enable the server and verify both old credentials fail.
6. In a disposable account only, deny Keychain access while disconnecting. Check that Claude access stops and Retry Removal stays available. Restore Keychain access, retry and check that the warning clears.
7. On an administrator-provided restricted profile, confirm Claude blocks installation. Check that Neon Ink describes pairing only. Disconnect in Neon Ink, remove the extension in Claude and discard the test account.

References include the [MCPB manifest](https://github.com/modelcontextprotocol/mcpb/blob/main/MANIFEST.md), [Claude extension controls](https://support.claude.com/en/articles/10949351-getting-started-with-local-mcp-servers-on-claude-desktop), [legacy lifecycle](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle) and [modern stdio](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio).
