# NoteAgent

A standalone Swift package for conversations about Markdown libraries on macOS and iOS. It has no third-party dependencies. The Mac app uses it for OpenRouter in Ask My Notes and Write by Voice.

## Host responsibilities

Create a conversation for one account, model and immutable set of library grants. The library names and IDs go to the model with each question. Supply a tool-capable OpenRouter model and an exchange closure that sends the JSON body to chat completions and returns a successful response body. Keep credentials, HTTP deadlines, cancellation, spending limits and usage accounting in the host. The exchange must check authorization before sending, including after any credential lookup.

Use `send(_:structured:)` with a JSON object for editor context. The conversation adds the authorized library names. Use the default text mode for a plain question.

Implement `NoteLibrary` using the app’s index and document reader. Search and backlink results must stay within the specified library. Enforce exclusions, saved file identity and safe path resolution in each operation. Bound search results and file reads before returning them. Throw `AgentError.unavailable` for a missing or excluded note and `AgentError.denied` for revoked access. A truncated read cannot authorize proposals. The package checks relative path syntax but cannot verify a filesystem or interpret symlinks.

Call `end()` and cancel the task on permission, account or model changes. The host’s `checkAccess()` must also reject a revoked session permanently. Earlier requests may already have reached the provider. Only completed turns enter the in-memory conversation. Start a fresh conversation if history exceeds the request limit.

## Changes and review

Read-only mode offers search, backlinks and reading. `Answer.sources` lists notes read this turn, not verified citations. Validate any quotes against the saved notes before displaying links.

In `proposeChanges` mode, the model may propose one replacement or same-library move per note read in the current turn. The host supplies the original revision. Never treat the assistant’s text as proof of a save. Show the diff, including affected links, and check write permission, revision, unsaved edits and destination conflicts again when the user approves. The package has no tool for committing changes or running commands.

## Limits and checks

A turn allows eight model requests and sixteen tool calls. Requests and responses are limited to 512,000 bytes each and each tool result to 128,000 bytes. These bounds do not guarantee a particular price or model context size.

Run `swift test --package-path Packages/NoteAgent` from the repository root. The tests use synthetic notes and scripted OpenRouter responses. No API key is needed.
