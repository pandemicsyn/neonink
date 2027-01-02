# Fix an agent connection

Open **Settings → Agents**. Make sure the server is running and access isn’t paused. Starting the server restores access to shared libraries for all connected apps.

## Test the connection

Ask your app, “Use Neon Ink to list my shared libraries.” This checks the connection without opening a note. If you haven’t shared a library yet, the list will be empty.

Where available, choose **Options → Check Connection** before asking. This shows whether a request reached Neon Ink. **Activity** shows the name the app supplied. Some apps leave it out or use a generic name. You don’t need to install a skill to see requests.

If the folder was replaced, Neon Ink blocks access. [Reconnect the original folder](reconnect-folder.md) and review its permissions. If an app still shows older tools, [repeat setup](../mcp.md).

## Why Neon Ink uses Keychain

Other apps on your Mac can reach the server’s address. Neon Ink checks a private code called a token before it shares anything. It keeps the token in your Mac’s Keychain so you can quit and reopen the app without setting up every connection again.

For the Codex plugin and local commands, Neon Ink signs in a small program called a helper. It saves a copy of the token in Keychain for this port. That keeps the token out of the setup prompt. You don’t need to install the command-line tool. **Any app that can run a signed-in helper can use the libraries you share.** The Claude Desktop extension has its own helper and a separate sign-in. It uses the same library permissions.

## If macOS asks for your password

A [Keychain prompt](https://support.apple.com/guide/keychain-access/if-youre-asked-for-access-to-your-keychain-kyca1243/mac) means an app is asking macOS to use a saved sign-in. Check which app is asking. If you don’t recognize the request, choose **Deny**. Never paste your Mac password into a chat or an agent’s settings.

You usually won’t need to enter a password each time. If you allowed access just once, macOS can ask again. If prompts keep coming back, make sure your login keychain is unlocked and reopen Neon Ink from Applications. If an app still can’t connect, repeat its setup from that copy. For Claude Desktop, use **Reconnect**.

## Control or stop access

To stop sharing just one folder or pause the server, [change library access](../agents/access.md#pause-or-stop-access).

- **Disconnect** under **Claude Desktop → Manage…** ends the extension’s pairing. You can also remove the extension in Claude. A separate manual connection still works with the general token.
- **Replace Token…** in **Server Settings…** cuts off every copy of the general token. Claude Desktop stays paired. Choose **Command Line… → Save Sign-In** to reconnect apps using the helper. For manual connections, copy a fresh configuration into each app you want to keep.
- **Revoke & Turn Off…** stops everyone, disconnects the extension and removes the server token from Keychain. If removal fails, unlock your keychain and choose **Revoke Again**. Copies saved in other apps will no longer work once revocation succeeds.

<details>
<summary>What does Activity record?</summary>

**Activity** shows recent requests and active subscriptions in this app session. Entries distinguish previews from saved edits, new review requests from duplicates and tool errors from successful HTTP exchanges. Client names are self-reported. The log keeps up to 100 entries in memory and omits arguments, file contents, comment bodies and tokens.

</details>
