# Claude Desktop extension QA

Start with the [app setup guide](../docs/mcp.md#set-up-access) and [connection architecture](../docs/architecture.md#agent-connections). The automated checks below cover packaging and communication. Use the [signed app check](#signed-app-and-claude) to see the actual installer and Keychain prompts.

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

`neonink mcp` connects clients that still use the older handshake with the shared token. To test an installed Codex with the manual example, the plugin install command and the marketplace path from the desktop link, run the following command.

```sh
NEONINK_QA_CODEX="$(command -v codex)" script/check --filter 'MCPEmbeddedHTTPJourneyTests/testHelperServesClientsWithOlderHandshakes'
```

The test uses temporary libraries and a fresh Codex home for each method. For plugin launches a test relay reads a random, temporary credential outside the package and starts the real helper. Each method lists tools without a login, model call or Keychain access. The desktop check reads the plugin descriptions and all three starter prompts from the Codex app server in order.

The test then reinstalls the same plugin version in both Codex profiles with a second server and a new credential. The first server keeps running, so a stale port fails authentication. Both profiles must still list every tool. Without `NEONINK_QA_CODEX`, the test runs the helper but leaves Codex out.

Check the install sheet separately in the signed app. Codex can send the starter prompt when you choose **Try it**. With no library shared, confirm the first prompt asks “What all can you do with Neon Ink?” The other prompts should work without a named project. Check that the packing list stays a preview.

## Validate a synthetic extension

To inspect the generated archive without Claude or Keychain, provide an empty temporary destination and a local MCPB CLI. The test uses the app icon and a placeholder helper. Neither the app nor the verification suite requires the CLI.

```sh
directory=$(mktemp -d)
NEONINK_QA_ARCHIVE="$directory/Neon Ink.mcpb" script/check --filter 'ClaudeDesktopTests/testArchiveIsSelfContained'
mcpb unpack "$directory/Neon Ink.mcpb" "$directory/unpacked"
mcpb validate "$directory/unpacked/manifest.json"
```

Check that the archive contains only manifest.json, icon.png and an executable server/neonink, then remove the temporary directory you created. The layout and `${__dirname}` command follow the official [binary example](https://github.com/modelcontextprotocol/mcpb/tree/main/examples/calculator-rust). The MCPB docs don’t say how Claude handles executable permissions or code signatures during installation, so confirm that the helper starts in the signed test below.

## Local demo with the bundled helper

Run `./demo/launch --agents` to try the setup sheets with sample libraries. The demo checks the exact signed helper it packaged, including the copy in the extension. For a separate workspace, check that the manifest adds only an opaque `NEON_INK_DESKTOP_WORKSPACE` value to the command environment. The value points the copy to the same endpoint as the app. The default workspace still omits the environment field.

1. Start two [demo sessions](../demo/README.md#test-agent-setup) with different ports. Share Field Notes in one and Studio in the other. Repeat setup from the second session. Check that `list_libraries` returns only Studio through the newly installed plugin or extension. The plugin uses the configured port and the extension uses the workspace identifier. Changing the state path alone should never block setup.
2. Reopen the same demo bundle. After the server starts, setting up another app should reuse the running server’s token. Pause, stop, replace or revoke the token and confirm setup no longer uses the previous listener’s copy. This extra in-memory reuse is limited to the debug demo.
3. Check both installers. Each should show a short introduction and a longer example of planning a weekend, leaving a comment and seeing the revision. The two apps can share the example. The body should never repeat the introduction.

### Tell the prompts apart

| Where it appears | What to record |
| --- | --- |
| Claude Desktop, before Install | Record the Claude version, package source, build type and exact warning. A custom extension generated by the demo has shown a warning about local access and unverified developer details. Check again with the signed release. |
| macOS, while starting the server or signing in | Record the requesting executable, Keychain item label, action and whether access was granted once. Distinguish the app’s server item, the port-specific helper sign-in and Claude’s pairing items. |
| macOS, during the signing test | A request by `codesign` for a signing key concerns the build itself. Keep it separate from app sign-in results. |

Record no passwords, tokens or private configurations. Compare the executable identities with `codesign -dr -` on the app and on `Contents/Helpers/neonink`. [Keychain access follows the program’s signing requirements](https://developer.apple.com/library/archive/documentation/Security/Conceptual/CodeSigningGuide/AboutCS/AboutCS.html). An [ad hoc signature](https://developer.apple.com/documentation/technotes/tn3127-inside-code-signing-requirements) can change with every rebuild. The demo pins its exact helper by code hash and stores the command sign-in under `app.neonink.NeonInk.cli.debug`. A second demo using the same port can replace that sign-in. Release builds require the `neonink` identifier and the app’s Apple signing team. Check for repeated prompts on an unlocked login keychain across a signed update.

[Anthropic’s directory review](https://support.claude.com/en/articles/10949351-getting-started-with-local-mcp-servers-on-claude-desktop#h_df27ba7397), a signature on an MCPB archive and the helper’s Apple signature are three different checks. The build signs the helper. Neon Ink generates the custom archive at setup time. Record what Claude displays for each tested build. Don’t assume signing the helper or archive removes Claude’s warning.

## Signed app and Claude

Use a separate clean macOS user and test Claude profile. Never use personal libraries. Install a Developer ID signed, notarized build in Applications. Use two synthetic folders, each with a guide.md, and put a second note in an excluded Drafts folder in the first library.

1. With Claude absent, check the install guidance. Check that a disk image launch asks you to move the app. Confirm that an unsigned development build cannot pair.
2. Install Claude. Search Settings for Claude, Claude Desktop and extension. Confirm each finds Agents. With the server off, cancel the connection sheet. Verify access stays off. Connect with no grants. [Record the installer prompt](#tell-the-prompts-apart) before approving the test extension in Claude. Check that its helper starts and ask it to run `list_libraries`. Expect no libraries.
3. Share only the first folder read-only. Verify the name, access level, successful guide read, denied Drafts read and refused create. Check Activity. Confirm the second folder remains private.
4. Pause, resume, change the port, replace the general token and relaunch both apps. Verify the helper recovers without another install or Keychain prompts. Repeat after a signed update that keeps the same workspace. Check the general helper with `neonink doctor` after saving its sign-in, then repeat after relaunch and update. Record any additional password request separately for each executable. Move Neon Ink between /Applications and ~/Applications and reopen it. The extension should keep working without Reconnect.
   - In a separate disposable account, pair the signed beta 12 helper and share the first test folder. Update to the signed build with a fresh workspace. Verify access is off, no grants remain in the new workspace and the old helper can’t read the guide. Install and pair the current extension. Check that `list_libraries` is empty and the old helper still can’t read. Share the first folder again and verify only the new helper can read the guide.
5. Check the off and paused messages separately. Disconnect, then verify the extension cannot read while a separately authorized client still can. Reconnect and revoke all access. Re-enable the server and verify both old credentials fail.
6. In a disposable account only, deny Keychain access while disconnecting. Check that Claude access stops and Retry Removal stays available. Restore Keychain access, retry and check that the warning clears.
7. On an administrator-provided restricted profile, confirm Claude blocks installation. Check that Neon Ink describes pairing only. Disconnect in Neon Ink, remove the extension in Claude and discard the test account.

References include the [MCPB manifest](https://github.com/modelcontextprotocol/mcpb/blob/main/MANIFEST.md), [Claude extension controls](https://support.claude.com/en/articles/10949351-getting-started-with-local-mcp-servers-on-claude-desktop#h_17d0fb22f8), [legacy lifecycle](https://modelcontextprotocol.io/specification/2025-11-25/basic/lifecycle) and [modern stdio](https://modelcontextprotocol.io/specification/2026-07-28/basic/transports/stdio).
