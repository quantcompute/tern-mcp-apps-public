# Architecture

tern-mcp-apps lets an MCP server ship an interactive UI alongside a tool result, and renders that UI for the omp agent that called the tool. The omp extension is the MCP Apps host: it discovers UI-bearing tools through MCP tool metadata, reads the `ui://` resource, serves a shim page on loopback, and bridges the sandboxed app's `postMessage` traffic over a WebSocket. The app stays in an opaque-origin iframe; the shim relays everything to the extension, which performs MCP calls against the server and writes messages back into the omp session.

See [bridge-protocol.md](./bridge-protocol.md) for the authoritative route names, message schema, CSP defaults, and file layout, and [experiments.md](./experiments.md) for open questions.

## Components

| Component | Path | Runs in | Responsibility |
| --- | --- | --- | --- |
| omp extension | `omp-extension/src/**` | omp (Bun) | The MCP Apps host: one host per main omp process. Advertises `io.modelcontextprotocol/ui` on MCP `initialize`, discovers tools whose `_meta.ui.resourceUri` (or deprecated `_meta["ui/resourceUri"]`) names a UI resource, refreshes on `tools/list_changed` / `resources/list_changed`, removes app-only tools from the model tool list, hooks `tool_call` input and `tool_result`, reads `ui://` resources with metadata validation, creates sessions with per-session tokens, serves the loopback HTTP+WS host (default `17337`, falling back through `17338`–`17346` then an ephemeral port), enforces CSP/permissions/display modes, posts the transcript link row, renders the host widget below the composer while ready apps exist (or as a one-line error when the host fails to start), and serves the MCP Apps manager overlay (`/appbridge ui`, `ctrl+shift+a`, or the widget's `Manage` button) with selected-session PNG snapshot previews captured through a headless Chromium-family browser over CDP. Subagent sessions skip hosting and the widget. |
| Shim page | `omp-extension/public/shim.html`, `omp-extension/public/shim.ts` | Any browser, including a Tern browser block | Loads `public/shim.js`, reads the session manifest, creates the sandboxed app iframe with CSP and `allow` permissions, applies `prefersBorder` and display-mode layout, runs the ext-apps `AppBridge` with host capabilities and `HostContext`, and bridges its `postMessage` traffic to the extension WebSocket. Shows a visible error banner if the manifest or WebSocket fails. In snapshot mode (`?snapshot=1`) it appends `snapshot=1` to its `/ws/<id>` URL and exposes `window.__appbridgeSnapshotReady` / `window.__appbridgeSnapshotError` for the manager's capture. |
| MCP server | external | — | Streamable HTTP MCP server that exposes a tool and the `ui://` resource referenced by the tool's `_meta.ui.resourceUri`, plus resource metadata (`csp`, `permissions`, `prefersBorder`, `availableDisplayModes`, `preferredDisplayMode`). |

The ext-apps `AppBridge` (from `@modelcontextprotocol/ext-apps`) is used on the shim side; the app iframe runs its own `App` class from the same package. Opening a ready shim URL in a Tern browser block is optional and handled by the `tern` CLI from `/appbridge open <session-id>` when `TERN_PANE` is set.

## Host lifecycle and omp UI

- **Per-process host, port fallback**: each main omp process starts its own `AppBridgeHost`. When neither `options.port` nor a valid `APPBRIDGE_PORT` is set, `start()` tries `17337`–`17346` in order and then `0` (ephemeral), advancing on bind failure ("Failed to start server. Is port X in use?") and rethrowing the last error if all fail. An explicit `options.port`/`APPBRIDGE_PORT` pins one port with no fallback unless `AppBridgeHostOptions.fallbackPorts` is supplied programmatically. `host.port`/`baseUrl` reflect the bound port.
- **Main-session only**: subagent sessions (`ctx.agent.kind === "sub"`) do not start/host appbridge, discover tool metadata, or register/refresh the widget; their `/appbridge` commands notify that appbridge is main-session only.
- **Transcript link row**: every ready session posts `postSessionLink` (`customType: "appbridge-link"`, clickable markdown link, `excludeFromContext: true`) from the tool hooks and `/appbridge open <server> <tool>`, regardless of `insideTern`; `/appbridge open <session-id>` keeps the optional Tern CLI open when `insideTern`, else link row + printed URL.
- **Widget below the composer**: `src/widget.tsx` (`hostWidget(state, actions)`, pi-tui JSX) is rendered at key `"appbridge"`, placement `"belowEditor"`, re-set on every state change from `src/extension.ts`. It is mounted only when at least one ready app exists or the host is in `error` state; otherwise `setWidget(key, undefined, { placement })` removes it (idle/stopped/starting with no ready apps is silent). `HostWidgetState` is `status`, `error?`, `ready[]`, `selectedIndex`; `HostWidgetActions` is `select(id)` and `manage()`. With a selected app it shows a segmented `<tabs>` carousel of ready apps when more than one exists (newest auto-selected; duplicate titles get `#1`/`#2` suffixes), the selected app's clickable markdown link `[↗ <title>](<url>)`, and a `Manage` button that opens the manager overlay; with no selected app in `error` state it shows one line `MCP Apps · appbridge error: <error> — /appbridge restart`. There is no status/port line, raw-URL toggle or row, or host lifecycle controls; host lifecycle runs through `/appbridge restart` and `/appbridge stop`. `src/index.ts` is a thin JSX-free entry calling `registerAppbridge(pi, { renderWidget, createHost? })` and `registerLinkRowRenderer(pi)`; `src/extension.ts` holds host lifecycle, commands (`/appbridge ui`), the `ctrl+shift+a` shortcut, events and widget state; `src/manager.tsx` renders the manager overlay, `src/manager-model.ts` holds its session selection/snapshot model, and `src/snapshot.ts` drives the headless Chromium-family browser over CDP and holds the single snapshot blob (`@oh-my-pi/pi-tui/native/blobs`); `src/host.ts` holds the HTTP+WS host, port fallback, tool metadata cache, sessions and live/snapshot sockets; `src/csp.ts` builds the CSP.
- **Manager overlay**: opened by `/appbridge ui` (`ui` subcommand), keyboard shortcut `ctrl+shift+a`, or the widget's `Manage` button. It requires an interactive TUI and notifies when the host is not running or no ready sessions exist. Layout: header `MCP Apps · N ready · host 127.0.0.1:<port>` (`host not running` when the host has no bound port); a compact left list of ready sessions (`title`, `server · tool`; click selects; `↑`/`↓` or `j`/`k` move); a right pane that previews the selected session only — a PNG snapshot captured when the selection changes (loading spinner; error `snapshot unavailable: …`; inline `<image>`; text fallback `snapshot captured W×H · inline image rendering unavailable in this host`), metadata `server · tool · W×H · KB`, and buttons `Open in Tern` (disabled outside Tern), `Open in browser`, `Recapture`, `Close app`. Keys: `↑`/`↓` (`j`/`k`) select, `Enter` open (Tern inside Tern, else browser), `b` browser, `r` recapture, `x` close app, `Esc` close. Only one captured session is held at a time; the previous snapshot blob is released on selection change and when the manager closes.
- **Snapshot capture**: the manager locates a headless Chromium-family browser from `APPBRIDGE_BROWSER`, then standard Edge/Chrome/Chromium paths and `PATH`, drives it over CDP, opens the session shim URL with `?snapshot=1`, waits for the shim's `window.__appbridgeSnapshotReady` (or `window.__appbridgeSnapshotError`), and takes `Page.captureScreenshot`. In snapshot mode the shim appends `snapshot=1` to its `/ws/<id>` URL; the host tracks snapshot sockets separately so the live viewer socket is never replaced or closed, and broadcasts (`sendToSession`/`notifySession`) go to live sockets only. `/a/<id>/state` reports `wsConnections` (live only) and `snapshotConnections`. Snapshot replay relies on the shim re-sending the stored manifest `toolInput`/`toolResult` on load. Previews render inline where the terminal supports kitty graphics, iTerm2, or sixel (Tern renders images natively), with an alt-text fallback otherwise.
- **Commands**: `/appbridge status | list | ui | open | close | close-all | restart | stop` — `ui` opens the manager overlay; `restart` stops the active host then starts a fresh host (new port/URL); `stop` closes the host. Worst case (plain terminal, no Tern availability) the widget and transcript link give the URL to open manually.

## MCP Apps host integration

- **Capability**: `initialize` from the extension's MCP client includes `extensions: { "io.modelcontextprotocol/ui": { mimeTypes: ["text/html;profile=mcp-app"] } }`.
- **Discovery**: `tools/list` entries with `_meta.ui.resourceUri` (or deprecated `_meta["ui/resourceUri"]`) are cached per server; `mcp_notification` for `tools/list_changed` or `resources/list_changed` refreshes the catalog. Minted omp tool names resolve via omp's `getAllTools()` `mcpServerName`/`mcpToolName`, with a sanitized-prefix fallback.
- **Tool hooks**: the extension's `tool_call` input hook and `tool_result` hook detect a discovered MCP UI tool and launch the app from its metadata resource URI. App-only tools (`_meta.ui.visibility` without `"model"`) are removed from the model's active tool list; app `tools/call` is rejected unless the target tool's visibility includes `"app"` and belongs to the session's server.
- **Resource read**: `resources/read` must return a `ui://` resource with `mimeType: "text/html;profile=mcp-app"`; HTML is taken from `text` or base64 `blob`. `_meta.ui` from the content is merged over the `resources/list` listing metadata and parsed for `csp`, `permissions`, `prefersBorder`, `availableDisplayModes`, and `preferredDisplayMode`.
- **Sandbox and CSP**: served app HTML gets `Content-Security-Policy` from `buildAppCsp(csp)` with restrictive defaults (see [bridge-protocol.md](./bridge-protocol.md)); the iframe is `sandbox="allow-scripts allow-forms"` (never `allow-same-origin`) with an `allow` attribute built from `permissions`.
- **HostContext and capabilities**: `ui/initialize` returns `toolInfo` (tool name/title/description/inputSchema), `theme`, `displayMode`, `availableDisplayModes` (`inline`/`fullscreen`), `containerDimensions` (`960`×`640`), `platform`, `locale`, `timeZone`, and `userAgent`. The shim's `AppBridge` advertises `openLinks`, `serverTools`, `serverResources`, `logging`, `updateModelContext` (text + structuredContent), `message` (text), and `sandbox` `csp`/`permissions` when declared.
- **Display modes**: the initial mode is `preferredDisplayMode` when supported by both host and view (`viewDisplayModes` from `_meta.ui.availableDisplayModes`, falling back to the deprecated app capability), else `inline`. `ui/request-display-mode` is validated against host and view modes; the accepted mode is returned and pushed with `ui/notifications/host-context-changed`.

## Data flow

```mermaid
sequenceDiagram
    participant Agent as omp agent
    participant Omp as omp host / session
    participant Ext as omp extension host (127.0.0.1)
    participant MCP as MCP server
    participant Browser as Browser / Tern block
    participant Shim as Shim page
    participant Iframe as Sandboxed app iframe

    Ext->>MCP: initialize (extensions.io.modelcontextprotocol/ui)
    Ext->>MCP: tools/list (UI resourceUri metadata, visibility)
    Agent->>Omp: tool call (mcp__<server>_<tool>)
    Omp->>Ext: tool_call / tool_result hook
    Ext->>MCP: tools/call (if result not already present)
    MCP-->>Ext: CallToolResult
    Ext->>MCP: resources/read (ui://…, metadata merge)
    MCP-->>Ext: HTML resource + _meta.ui (csp, permissions, display modes)
    Ext->>Ext: create session (id, token, manifest, owner = TERN_PANE)
    Ext->>Omp: post transcript link row + refresh widget
    Browser->>Ext: GET /a/:id/?token=… (shim.html)
    Browser->>Ext: GET /a/:id/app.json?token=… (AppManifest)
    Browser->>Iframe: create sandboxed iframe (sandbox + allow) src=app.html?token=…
    Iframe->>Ext: GET /a/:id/app.html?token=… (HTML + CSP header)
    Browser->>Ext: WS /ws/:id?token=…
    Shim->>Iframe: AppBridge.ui/initialize result (hostCapabilities + HostContext)
    Shim->>Iframe: ui/notifications/tool-input + tool-result (from manifest)
    Iframe->>Shim: ui/message / tools/call / open-link / update-model-context / request-display-mode
    Shim->>Ext: JSON-RPC over WS (mcp/toolsCall, host/message, …)
    Ext->>MCP: tools/call (same-server + app visibility checked)
    Ext->>Omp: pi.sendUserMessage / next-turn context / open link
    Ext->>Browser: app/hostContext (display mode changed)
```

Snapshot previews reuse the session URL with `?snapshot=1`: the manager's headless Chromium-family browser loads the shim, which appends `snapshot=1` to `/ws/<id>` so the host tracks a snapshot socket separate from the live viewer socket; the shim replays the stored manifest `toolInput`/`toolResult`, sets `window.__appbridgeSnapshotReady` (or `window.__appbridgeSnapshotError`), and the manager captures the page with `Page.captureScreenshot` over CDP.

## Inline routes

There are two ways to place the UI alongside the agent's transcript; route (a) is implemented, route (b) is an open experiment.

### (a) Browser tab or optional Tern browser block (implemented)

Every ready session posts a clickable transcript link row and appears in the widget below the composer as a carousel tab while ready apps exist; the selected app has a clickable markdown link to its session URL and the widget's `Manage` button opens the manager overlay, whose right pane previews the selected session's PNG snapshot. Open either in any browser tab: the shim and AppBridge work in a normal browser. When omp runs inside a Tern pane (`TERN_PANE`), `/appbridge open <session-id>` and the manager's `Open in Tern`/`Enter` action are the optional Tern-aware paths: they run `tern browser` + `tern focus` to float a browser block anchored to the session's owner pane (falling back to `TERN_PANE`), and fall back to the link row and printed URL if Tern is unreachable. Sessions are stamped at creation with `owner` = the Tern pane id (`TERN_PANE`), omitted outside Tern. There is no port scan or remote host half.

### (b) TSP `web` node inside omp's transcript (open experiment)

A `web` node rendered inside omp's transcript (e.g. a JSX `<web url=…>` returned from a render result or a `ctx.ui.custom` view) inside a Tern pane would remove the browser-block step. This requires omp to pass the node's kind `web` through to Tern and Tern to host it. Whether that works is unresolved — see [experiments.md](./experiments.md) experiment 1. If it does, inline rendering needs no browser tab or Tern CLI open; if it does not, route (a) stays.

## MCP Apps protocol summary

The app is a standard MCP Apps UI resource, following the 2026-01-26 ext-apps spec:

- **Resource**: a `ui://…` resource served with `text/html;profile=mcp-app`, with `_meta.ui` metadata (`csp`, `permissions`, `prefersBorder`, `availableDisplayModes`, `preferredDisplayMode`).
- **Capability & discovery**: clients advertise `io.modelcontextprotocol/ui` with supported `mimeTypes`; tools point at a UI resource via `_meta.ui.resourceUri` (or deprecated `_meta["ui/resourceUri"]`), and `_meta.ui.visibility` controls model/app access. Hosts refresh on `tools/list_changed` / `resources/list_changed`.
- **Handshake**: the host sends `ui/initialize` (via `AppBridge.connect`) with host capabilities and `HostContext`, and the app replies before notifications flow.
- **Notifications**: `ui/notifications/*` carry tool input/result, host context, size changes, and logging; the host pushes `app/toolInput`, `app/toolResult`, `app/toolCancelled`, `app/hostContext`, and `app/teardown` over the bridge.
- **App → host requests**: `ui/message` (submit a user message to the conversation), `ui/open-link` (open an external URL), `ui/update-model-context` (publish hidden context for the next turn), `ui/request-display-mode`, `tools/call`, `resources/read`, `resources/list`, and size-change notifications.
- **CSP, permissions, and sandbox**: the app HTML is served with a `Content-Security-Policy` built from `_meta.ui.csp`; no external domains are allowed by default. `_meta.ui.permissions` becomes the iframe `allow` attribute. The iframe uses `sandbox="allow-scripts allow-forms"` without `allow-same-origin`, giving the app an opaque origin.
- **Display modes**: `inline` and `fullscreen`; the host picks `preferredDisplayMode` when supported and validates requests against host and view modes.

The shim constructs `AppBridge` with no embedded MCP client and forwards every MCP request over the WebSocket to the extension, which owns the actual MCP connection. See [bridge-protocol.md](./bridge-protocol.md) for the exact method names, fields, and parameters.

## Security model

- **Loopback only**: the host binds `127.0.0.1`. It is not reachable from the network.
- **Per-session token**: each session has a random 32-hex-character token; every `/a/:id/*` and `/ws/:id` request must present `?token=`. Missing or wrong tokens get `401`.
- **Opaque-origin iframe**: the app runs in `sandbox="allow-scripts allow-forms"`, never `allow-same-origin`, so it cannot read the shim page or the host origin. All cross-boundary interaction goes through `postMessage` and the `AppBridge`.
- **CSP from server metadata**: `app.html` is served with `buildAppCsp(meta.csp)`. By default `default-src 'none'` applies; only domains listed by the MCP server's resource metadata are opened up.
- **Permission policy allowlist**: the iframe `allow` attribute is built only from declared `_meta.ui.permissions`.
- **Tool visibility and server isolation**: app-initiated `mcp/toolsCall` is rejected for tools whose visibility excludes `"app"` and for tools on another server. User-approval gating for app-initiated calls is **not yet implemented** — see experiments.
- **Snapshot sockets and headless capture**: snapshot sockets are tracked separately from the live viewer socket; opening one never replaces or closes the live socket, and extension broadcasts (`sendToSession`/`notifySession`) go to live sockets only. Snapshot capture drives a local headless Chromium-family browser over CDP against the loopback session URL with the per-session token; `/a/:id/state` reports `wsConnections` (live only) and `snapshotConnections`.

## Limitations

- **Streamable HTTP MCP servers only.** stdio servers are not supported; servers come from `APPBRIDGE_MCP_SERVERS`, `.mcp.json`, and `~/.omp/agent/mcp.json` and are connected over Streamable HTTP.
- **Own MCP client connections.** The omp extension opens its own MCP client connections: omp exposes minted tool names (`getAllTools()`) but not raw MCP `tools/list` metadata or resources to extensions.
- **Tool-name mapping.** Mapping an omp tool call to an MCP server/tool uses omp's `getAllTools()` `mcpServerName`/`mcpToolName`, with a sanitized-prefix fallback (`mcp__<sanitized server>_<tool>`).
- **No view state.** There is no persistence or restoration of app view state across reloads.
- **Single-process memory sessions.** Sessions live only in the extension process memory; they are not persisted or shared across processes.
- **Port window.** More than 10 concurrent omp hosts spill past `17337`–`17346` onto ephemeral ports and are reachable only via their widget/transcript link; `APPBRIDGE_PORT` pins one port with no fallback unless `fallbackPorts` is passed programmatically.
- **Optional Tern CLI only.** Ready sessions surface through the transcript link row and widget; Tern browser blocks are an optional `tern` CLI path from `/appbridge open <session-id>`.
- **App-initiated tool calls are not approval-gated yet.** Visibility and same-server checks are enforced; user confirmation is not.
- **Display modes.** `inline` and `fullscreen` only (no pip).
- **Snapshot previews need a browser.** Manager previews need a headless Chromium-family browser found via `APPBRIDGE_BROWSER`, standard Edge/Chrome/Chromium paths, or `PATH`; without one the right pane shows `snapshot unavailable: …`. Only one session snapshot is captured and held at a time (released on selection change and manager close).
- **Inline preview images.** Snapshot previews render inline on terminals with kitty graphics, iTerm2, or sixel support (Tern renders images natively); otherwise the manager shows the text fallback `snapshot captured W×H · inline image rendering unavailable in this host`.
- **Manager overlay needs an interactive TUI.** `/appbridge ui` and `ctrl+shift+a` notify when the host is not running, there are no ready sessions, or no interactive TUI is available.
