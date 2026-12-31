# Open experiments

Questions the v0 scaffold leaves unresolved. Each has steps and concrete pass/fail criteria. Spec references: the 2026-01-26 ext-apps specification at [apps.mdx](https://github.com/modelcontextprotocol/ext-apps/blob/main/specification/2026-01-26/apps.mdx) and the [MCP Apps API docs](https://apps.extensions.modelcontextprotocol.io/api).

## 1. Tern TSP `web` node inside an omp transcript

Can an omp extension render a `web` node (e.g. JSX `<web url=…>` in a render result or a `ctx.ui.custom` view) inside a Tern pane, and does Tern host it?

Steps:

1. Point an omp session at a test MCP server whose tool result carries `_meta.ui.resourceUri`, so the extension creates a session and returns its shim URL.
2. In the extension, render a `<web url=…>` node from a tool result or a `ctx.ui.custom` view inside the transcript.
3. Inspect the TUI node tree with the `tui debug` tool and read the Tern document ops (`tui doc ops` or equivalent) to see whether the node reaches the terminal as kind `web` and whether Tern mounts it as a web view.
4. Check whether omp passes the `web` kind through its terminal renderer and whether Tern creates a browser surface for it.

Pass: the node appears as kind `web` in the TUI tree, Tern reports hosting a web view, and the shim page loads and completes the handshake in the transcript iframe. → Inline rendering needs no Tern plugin; move the browser-block path to fallback.

Fail: the node is dropped, rendered as plain text, or Tern rejects/mis-hosts it. → Keep the Tern browser block route from [architecture.md](./architecture.md) as the only inline route.

## 2. MCP access from an extension

Should the omp extension keep its own MCP client connections, or should omp core expose an extension-facing facade (e.g. `pi.mcp`) with `listTools` (including `_meta`), `readResource`, and `callTool`?

Steps:

1. Inspect the omp extension API for any MCP access path. In v0 there is none, so the extension opens its own `@modelcontextprotocol/client` connection to each server from `APPBRIDGE_MCP_SERVERS`.
2. Compare the two paths against the required operations: list tools with `_meta.ui.resourceUri` preserved, read `ui://` resources including `_meta.ui.csp`, and call tools with arguments and `_meta`.
3. Probe whether omp's own configured MCP servers can be reached from an extension without duplicating their connection/configuration/authentication.

Acceptance for self-connection: the extension lists a test server's tools with `_meta` intact, reads its UI resource, and calls a tool, against a Streamable HTTP server configured only in `APPBRIDGE_MCP_SERVERS`.

Acceptance for a `pi.mcp` facade: the same three operations succeed against a server configured in omp itself, with no second connection config, and the extension preserves `_meta` on both list and read results. A working facade is the preferred outcome; self-connection remains the fallback.

## 3. Shim round-trip in a Tern browser block

Does the full shim round-trip work inside a Tern browser block against a test MCP server?

Steps:

1. Start a test Streamable HTTP MCP server exposing a tool with `_meta.ui.resourceUri` and a `ui://` HTML resource using the ext-apps `App` class (calls `tools/call`, `open-link`, `ui/message`, `size-changed`).
2. Run omp with the extension loaded, `APPBRIDGE_MCP_SERVERS` pointing at the test server, and call the tool.
3. Run `tern plugin link ./tern-plugin`, then `MCP Apps: Open` (or `MCP Apps: Open Beside`) to open the browser block on the session URL.
4. Observe: shim loads, iframe loads with the CSP header, `ui/initialize` completes, `app/toolInput` and `app/toolResult` arrive, the app's `tools/call` reaches the test server and returns, `ui/message` submits to the omp session, and the size-change notification is logged.

Pass: every step above is observed end to end with no error banner and no console error in the shim; teardown closes the iframe. Fail: record which boundary (manifest fetch, CSP, WebSocket, postMessage handshake, MCP call) failed and keep the limitation listed.

## 4. Approval and rehydration after Tern `web` node idle / click-to-reload

Two related host behaviours:

**Approval.** Should app-initiated `tools/call` (via `mcp/toolsCall`) require user approval, mirroring omp's tool-call gating? Steps: have the app call a tool while approval gating is enabled; confirm a prompt appears and that deny blocks the call while approve forwards it. Pass: an approval prompt is shown for app-initiated calls and denial returns an error to the app. Fail (v0 behaviour): calls execute without a prompt.

**Rehydration.** When Tern idles or the user click-to-reloads a `web` node, does the node recover the same session? Steps: put the session id and token in the node URL; after idle and after click-to-reload, confirm the shim reloads, fetches the manifest, and replays the stored tool input and result rather than starting empty. Confirm the session id in the URL still resolves to the same session on the extension. Pass: the node reconnects to the same session and the app receives the same `toolInput` and `toolResult`. Fail: the node starts empty or cannot reconnect; record what the extension must persist to make replay possible.
