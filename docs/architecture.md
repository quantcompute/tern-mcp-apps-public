# Architecture

tern-mcp-apps lets an MCP server ship an interactive UI alongside a tool result, and renders that UI inside Tern next to the omp agent that called the tool. The app stays in an iframe, talks to the shim over the MCP Apps `postMessage` protocol, and the shim relays everything to the omp extension over a loopback WebSocket. The extension performs MCP calls against the server and writes messages back into the omp session.

See [bridge-protocol.md](./bridge-protocol.md) for the authoritative route names, message schema, and file layout, and [experiments.md](./experiments.md) for open questions.

## Components

| Component | Path | Runs in | Responsibility |
| --- | --- | --- | --- |
| omp extension | `omp-extension/src/**` | omp (Bun) | Registers the `/appbridge` command and a `tool_result` hook. Accepts inline `_meta.ui.resourceUri` UI resources, reads `ui://…` resources from the MCP server, creates a session with a per-session token, and serves the HTTP + WebSocket host at `127.0.0.1`. Routes shim requests to the MCP server and to the omp session. |
| Shim page | `omp-extension/public/shim.html`, `omp-extension/public/shim.ts` | Tern web view | Loads `public/shim.js`, reads the session manifest, creates the sandboxed app iframe, runs the ext-apps `AppBridge`, and bridges its `postMessage` traffic to the extension WebSocket. Shown as a visible error banner if the manifest or WebSocket fails. |
| Tern plugin | `tern-plugin/plugin.toml`, `tern-plugin/window.luau` | Tern (Luau) | Queries the extension's `/apps` endpoint, picks the newest ready session, opens at most one Tern browser block per session in the initiating window (`session.window`, else `session.owner`), focuses an existing block instead of duplicating it, and exposes the `MCP Apps: Open`, `Open Beside`, and `Status` commands. |
| MCP server | external | — | Streamable HTTP MCP server that exposes a tool and the `ui://` resource referenced by the tool's `_meta.ui.resourceUri`. |

The ext-apps `AppBridge` (from `@modelcontextprotocol/ext-apps`) is used on the shim side; the app iframe runs its own `App` class from the same package.

## Data flow

```mermaid
sequenceDiagram
    participant Agent as omp agent
    participant Omp as omp host / session
    participant Ext as omp extension (127.0.0.1:17337)
    participant MCP as MCP server
    participant Tern as Tern plugin (Luau)
    participant View as Tern browser block
    participant Shim as Shim page
    participant Iframe as Sandboxed app iframe

    Agent->>Omp: tool call
    Omp->>Ext: tool_result hook (mcp__<server>_<tool>)
    Ext->>MCP: tools/call (if result not already present)
    MCP-->>Ext: CallToolResult with _meta.ui.resourceUri
    Ext->>MCP: resources/read (ui://…)
    MCP-->>Ext: HTML resource + _meta.ui.csp
    Ext->>Ext: create session (id, token, manifest, owner = TERN_PANE, window = TERN_WINDOW_KEY)
    Tern->>Ext: GET /apps
    Ext-->>Tern: sessions (newest ready session url)
    Tern->>Omp: cx.browser:call open, owner = initiating pane (deduped, in session.window's window)
    Tern->>View: open shim url (corner or beside)
    View->>Ext: GET /a/:id/?token=… (shim.html)
    View->>Ext: GET /a/:id/app.json?token=… (AppManifest)
    View->>Iframe: create sandboxed iframe src=app.html?token=…
    Iframe->>Ext: GET /a/:id/app.html?token=… (HTML + CSP header)
    View->>Ext: WS /ws/:id?token=…
    View->>Iframe: AppBridge connects over postMessage
    Iframe->>Shim: ui/initialize handshake
    Shim->>Iframe: app/toolInput + app/toolResult (from manifest)
    Iframe->>Shim: ui/message / tools/call / open-link / update-model-context
    Shim->>Ext: JSON-RPC over WS (mcp/toolsCall, host/message, …)
    Ext->>MCP: tools/call
    Ext->>Omp: pi.sendUserMessage / next-turn context / open link
```

## Inline routes

There are two ways to place the UI inline in the agent's transcript; route (a) is implemented in v0, route (b) is an open experiment.

### (a) Tern browser block (implemented)

The Tern plugin calls `cx.browser:call({ op = "open", url = session.url, owner = owner, corner = "br", width = 960, height = 640 })` to float the shim URL in a picture-in-picture block anchored to the omp pane that initiated the session, or uses `how = "beside"` to dock the block next to that pane. The extension stamps each session at creation with `owner` = the Tern pane id (`TERN_PANE`) and `window` = the Tern window key (`TERN_WINDOW_KEY`, `""` for the first window; both omitted outside Tern). Auto-open runs only in the window that initiated the session (`session.window == cx.window_key()`, falling back to `session.owner` being a pane of the session's host in this window's tabs); with neither known the session is manual-only. Before opening, the plugin lists the window's browser blocks and focuses an existing block for `/a/<id>/` instead of creating another, with a per-session in-flight guard, so one session has at most one block per window. Owner selection is window-scoped: the plugin prefers `session.owner` when it is a pane of the session's host and a block in this window's tabs, else falls back to the focused agent pane, then the first agent pane of that host, then any pane of that host. The browser block is a web view: the shim page renders there, and the app iframe lives inside it; the extension keeps at most one active shim WebSocket per session (a newer connection closes earlier ones with code `4001`).

### (b) TSP `web` node inside omp's transcript (open experiment)

A `web` node rendered inside omp's transcript (e.g. a JSX `<web url=…>` returned from a render result or a `ctx.ui.custom` view) inside a Tern pane would remove the plugin step. This requires omp to pass the node's kind `web` through to Tern and Tern to host it. Whether that works is unresolved — see [experiments.md](./experiments.md) experiment 1. If it does, inline rendering needs no Tern plugin; if it does not, the Tern browser block route (a) stays.

## MCP Apps protocol summary

The app is a standard MCP Apps UI resource, following the 2026-01-26 ext-apps spec:

- **Resource**: a `ui://…` resource served with `text/html;profile=mcp-app`.
- **Discovery**: a tool result carries `_meta.ui.resourceUri` pointing at the resource; the host reads it and may also use `_meta.ui.csp` for network policy.
- **Handshake**: the host sends `ui/initialize` (via `AppBridge.connect`) and the app replies before notifications flow.
- **Notifications**: `ui/notifications/*` carry tool input/result, host context, size changes, and logging; the host pushes `app/toolInput`, `app/toolResult`, `app/toolCancelled`, `app/hostContext`, and `app/teardown` over the bridge.
- **App → host requests**: `ui/message` (submit a user message to the conversation), `ui/open-link` (open an external URL), `ui/update-model-context` (publish hidden context for the next turn), `tools/call`, `resources/read`, `resources/list`, and host `size-changed` / display-mode requests.
- **CSP and sandbox**: the app HTML is served with a `Content-Security-Policy` built from `_meta.ui.csp` (`resourceDomains`, `connectDomains`, `frameDomains`, `baseUriDomains`); no external domains are allowed by default. The iframe uses `sandbox="allow-scripts allow-forms"` without `allow-same-origin`, giving the app an opaque origin.

The shim constructs `AppBridge` with no embedded MCP client and forwards every MCP request over the WebSocket to the extension, which owns the actual MCP connection. See [bridge-protocol.md](./bridge-protocol.md) for the exact method names and parameters.

## Security model

- **Loopback only**: the host binds `127.0.0.1`. It is not reachable from the network.
- **Per-session token**: each session has a random 32-hex-character token; every `/a/:id/*` and `/ws/:id` request must present `?token=`. Missing or wrong tokens get `401`.
- **Opaque-origin iframe**: the app runs in `sandbox="allow-scripts allow-forms"`, never `allow-same-origin`, so it cannot read the shim page or the host origin. All cross-boundary interaction goes through `postMessage` and the `AppBridge`.
- **CSP from server metadata**: `app.html` is served with `buildAppCsp(meta.csp)`. By default `default-src 'none'` applies; only domains listed by the MCP server's resource metadata are opened up.
- **App-initiated tool calls**: `mcp/toolsCall` targets the session's own MCP server, but visibility and user-approval gating for app-initiated calls is **not yet implemented** — any tool on that server can be invoked by the app. This is tracked in experiments.

## Limitations (v0 scaffold)

- **Streamable HTTP MCP servers only.** stdio servers are not supported; servers come from `APPBRIDGE_MCP_SERVERS` and are connected over Streamable HTTP.
- **Own MCP client connection.** The omp extension opens its own MCP client connections; omp core has no extension-facing MCP API to reuse.
- **Convention-based tool matching.** Mapping a `tool_result` to an MCP tool and server relies on the tool name convention `mcp__<server>_<tool>`.
- **No display-mode switching.** `host/requestDisplayMode` echoes the requested `inline` / `fullscreen` value but the view does not change layout.
- **No view state.** There is no persistence or restoration of app view state across reloads.
- **Single-process memory sessions.** Sessions live only in the extension process memory; they are not persisted or shared across processes.
