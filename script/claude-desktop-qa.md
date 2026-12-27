# Claude Desktop extension QA

## Scripted helper, no Claude profile

Run on a disposable macOS account with an unlocked, empty login keychain. No Claude installation is needed. Use the debug test build so the isolated profile is available. The normal release helper has no QA override. The test checks for the debug command before sending a secret.

```sh
NEONINK_QA_SIGN_AS=- script/check --filter 'AgentServerModelTests/testSignedDesktopHelper'
```

To exercise Developer ID signing, replace the dash with the quoted identity, for example `NEONINK_QA_SIGN_AS='Developer ID Application: Example Company (TEAMID)' script/check --filter 'AgentServerModelTests/testSignedDesktopHelper'`. Supply an identity already installed in the test account. The test copies the built helper to a temporary `Neon Ink.app/Contents/Helpers/neonink`, signs that copy with hardened runtime and launches it directly. It does not launch a GUI or notarize a bundle. Ad hoc signing tests process launch and same-binary Keychain access. It has no trusted Team ID, cannot pass the production pairing check and cannot verify Keychain continuity across signed updates.

The fixture pins the helper identifier to `neonink`, the identifier in shipped releases, and checks the running process by audit token before sending any credential. Only this test uses an identifier-only requirement. The installed app also requires an Apple signature and the same team as the app. Check a packaged build with `codesign -dvv "/Applications/Neon Ink.app/Contents/Helpers/neonink"` and compare the TeamIdentifier to the app’s.

The test uses the same temporary PersistenceStore and private UserDefaults suite as the server tests. It reserves loopback ports and uses an in-memory app credential store. The helper alone uses a Keychain item under `app.neonink.test.desktop-helper` with a unique account derived from the temporary state path. The production SecItem backend uses the default Keychain. Targeting a file requires the deprecated SecKeychain APIs. This test leaves the search list and default keychain unchanged. Never run it under a personal account.

The test pairs through stdin, keeps one helper running over pipes, and checks both handshakes, the catalog, no grants, a read, refused write, exclusions, pause, resume, rotation, port change, restart, disconnect and revocation. Expect one passed test with no skips. Cleanup calls the same signed helper to delete only its test item, stops the server and removes the temporary directories and preferences suite. If the process is killed, discard the disposable account.

## Validate a synthetic extension

To inspect the generated archive without Claude or Keychain, provide an empty temporary destination and a local MCPB CLI. The test uses the app icon and a synthetic installation path. Neither the app nor the verification suite requires the CLI.

```sh
directory=$(mktemp -d)
NEONINK_QA_ARCHIVE="$directory/Neon Ink.mcpb" script/check --filter 'ClaudeDesktopTests/testBinaryArchiveContainsOnlyIconAndManifest'
mcpb unpack "$directory/Neon Ink.mcpb" "$directory/unpacked"
mcpb validate "$directory/unpacked/manifest.json"
```

Check that the archive contains only manifest.json and icon.png, then remove the temporary directory you created. The [0.3 schema](https://github.com/modelcontextprotocol/mcpb/blob/main/src/schemas/0.3.ts) accepts strings for `entry_point` and `command`. The public examples use a bundled binary and relative paths. They give no guarantee that Claude will accept an absolute path outside the archive. Verify this with a real signed installation below.

## Signed app and Claude

Use a separate clean macOS user and test Claude profile. Never use personal libraries. Install a Developer ID signed, notarized build in Applications. Use two synthetic folders, each with a guide.md, and put a second note in an excluded Drafts folder in the first library.

1. With Claude absent, check the install guidance. Check that a disk image launch asks you to move the app. Confirm that an unsigned development build cannot pair.
2. Install Claude. Search Settings for Claude, Claude Desktop and extension. Confirm each finds Agents. With the server off, cancel the connection sheet. Verify access stays off. Connect with no grants, approve the extension in Claude and ask it to run list_libraries. Expect no libraries.
3. Share only the first folder read-only. Verify the name, access level, successful guide read, denied Drafts read and refused create. Check Activity. Confirm the second folder remains private.
4. Pause, resume, change the port, replace the general token and relaunch both apps. Verify the helper recovers without another install or Keychain prompts. Repeat after a signed update. Move Neon Ink between /Applications and ~/Applications, reopen it and use Reconnect. Check the new helper path.
5. Check the off and paused messages separately. Disconnect, then verify the extension cannot read while a separately authorized client still can. Reconnect and revoke all access. Re-enable the server and verify both old credentials fail.
6. In a disposable account only, deny Keychain access while disconnecting. Check that Claude access stops and Retry Removal stays available. Restore Keychain access, retry and check that the warning clears.
7. On an administrator-provided restricted profile, confirm Claude blocks installation. Check that Neon Ink describes pairing only. Disconnect in Neon Ink, remove the extension in Claude and discard the test account.

References include the [MCPB manifest](https://github.com/modelcontextprotocol/mcpb/blob/main/MANIFEST.md), [Claude extension controls](https://support.claude.com/en/articles/10949351-getting-started-with-local-mcp-servers-on-claude-desktop), [legacy lifecycle](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle) and [modern stdio](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio).
