# Ask provider checks on macOS

These are local transport probes, not live account tests. Manual Ask continues to use the existing single-request providers. It searches saved notes locally and sends only the question, checked passages and an optional previous answer.

## Read-only Ask

The installed Codex 0.180.0 app server still exposed built-in tools in a regular read-only thread during a loopback test with GPT-6 Astra. An ephemeral thread with `isolatedDynamicTools`, empty environments and one synthetic search function exposed just that function. Ask uses this mode and forwards calls to the scoped stdio bridge. Older Codex versions are refused. The app tests exercise discovery, forwarding, permission denial and follow-ups with synthetic processes.

With a temporary home, a loopback model endpoint and the compiled helper pointed at a synthetic MCP endpoint offering search and create, Claude Code reported only the scoped search tool at initialization. Model requests included search and sometimes a deferred tool placeholder. These tests don't verify live answers, billing, or the packaged sign-in.

## Earlier test setup

On December 30, 2026, we ran the installed CLIs with temporary home and configuration directories, an empty working directory and a loopback HTTP endpoint in place of the model. A synthetic stdio MCP server advertised only two tools, `search` and `read`. The endpoint inspected the outgoing requests. It returned errors during tool discovery and scripted responses for a separate Codex lifecycle check. No account, personal server, real notes or paid inference were needed.

- **Codex CLI 0.180.0** used app-server, an ephemeral read-only thread, the app’s feature restrictions, `approvalPolicy: never` and one standard MCP server. With the probe model `gpt-5.4`, the request included resource tools, `message_user` and `view_image`. Explicitly disabling `view_image` removed that tool. The resource and messaging tools remained. With `gpt-6-astra`, inspect `additional_tools` inside the input too. That request exposed orchestration and collaboration tools, including `spawn_agent`. An empty top-level tool list would give false assurance.
- **Claude Code 2.1.358** ran in print mode with built-ins, settings sources and persistence disabled, strict MCP configuration, two explicitly allowed MCP tools and the dontAsk permission mode. Model requests included the two MCP names and, on some requests, a deferred tool placeholder. This does not establish an account-bound session. The app’s Claude probe checks plan and billing method, without pinning the identity of the signed-in account across turns.

Neither result establishes the isolation required for automatic library access. Keep automatic access out of manual Ask. The synthetic server was a test double, not the bundled Neon Ink CLI. Claude was tested only through tool discovery.

## Codex lifecycle with scripted Responses events

Under the existing never-approve policy, unannotated MCP calls failed with an approval error. With accurate read-only annotations (`readOnlyHint: true`, `destructiveHint: false`, `openWorldHint: false`), the same policy allowed a synthetic search and read. The first turn returned a reference and one line from a synthetic shoot plan. Removing the test grant between turns made the next read return “revoked”. The second turn still contained the earlier line. A sentinel in a second synthetic folder never appeared. A third turn reported interrupted after `turn/interrupt`. Closing stdin exited the app server. We did not verify descendant cleanup or an authenticated account change.

This establishes transport behavior only. The test server implemented its own narrow file lookup, without Neon Ink’s index, packaged bridge or grant checks. Before enabling isolated search, repeat the [conversation checks](conversation.md#how-the-codex-path-could-work) against a dedicated bridge and verify the effective tools and account on every supported configuration. Do not carry a grant between services.

The app tests cover a separate path. A deterministic provider receives real manual Ask payloads from a synthetic library. A second library contains a matching sentinel. The tests check explicit context, late replies, changed files and revocation without contacting a service.


## Explicit agent sessions

**Use Agent** and the optional agent tools in **Write by Voice** use the full Neon Ink MCP server and the provider’s own tools. These sessions have no single-library sandbox. The server enforces its configured grants. The instructions about using the bridge for library work guide the model and cannot restrict other tools. The app checks Claude’s plan with user settings enabled for both the probe and agent. Claude does not guarantee a fixed identity between turns. Only use configurations you trust.

The integration follows [T3 Code’s provider approach](https://github.com/pingdotgg/t3code/tree/1824970de608afae187d5d1c3c4d8ba6840748df). Keep the provider’s own instructions and add application context separately. Chat can ask questions. Voice receives a transcript and editor snapshot and returns structured edits without a conversation.

Using the same synthetic setup, Codex 0.180.0 required the experimental API capability for `turn/start.additionalContext`. The mock endpoint received the instructions and ordinary tools. With the Neon Ink server’s tool approval mode set to approve, search and read worked without read-only hints. We also exercised a revoked read and interruption. Claude Code 2.1.358 received appended instructions, called the synthetic search tool and sent its result back to the loopback endpoint. Both turns reported the server connected with `AskUserQuestion` disabled.

We also ran both CLIs through the compiled Neon Ink stdio bridge using a temporary test token and simulated HTTP server. Both returned the simulated create_document receipt. Codex also surfaced a revoked read and interruption. No notes were changed. They do not verify real billing, a packaged helper with a saved sign-in, live model behavior or operating-system permission prompts. Test those separately before release.
