# Bridge protocol (v0)

Authoritative contract between the two pieces:

- **omp extension** (`omp-extension/src/**`) — runs in the omp process (Bun); each main omp process runs its own host. Owns the MCP Apps host behavior (capability advertisement, tool metadata discovery, tool hooks, visibility enforcement, resource reads, CSP/permissions/display modes), the MCP connection, the app session store, the HTTP + WebSocket server, the transcript link row, and the host widget below the composer.
- **shim page** (`omp-extension/public/**`) — runs in any browser (including an optional Tern browser block). Hosts the MCP App in a sandboxed iframe, runs the ext-apps `AppBridge`, and relays the app's requests to the extension over WebSocket.

```
Browser tab / Tern block
  └─ shim page  ──WS──▶  omp extension host  ──▶  MCP server (Streamable HTTP)
       └─ sandboxed iframe (ui:// HTML)          └─▶  omp session (sendUserMessage, context)
```

## MCP Apps host behavior

- **Capability advertisement**: the extension's MCP client sends `initialize` with
  `capabilities.extensions: { "io.modelcontextprotocol/ui": { "mimeTypes": ["text/html;profile=mcp-app"] } }`.
  An MCP client is created per server on demand.
- **Tool discovery**: `tools/list` entries whose `_meta.ui.resourceUri` (or deprecated `_meta["ui/resourceUri"]`) points at a `ui://` resource are cached per server. `mcp_notification` events for `tools/list_changed` / `resources/list_changed` invalidate the cache and refresh the extension's tool map. Minted omp tool names map through omp's `getAllTools()` `mcpServerName`/`mcpToolName`, with the sanitized-prefix fallback `mcp__<sanitized server>_<tool>`.
- **Visibility**: `_meta.ui.visibility` defaults to `["model", "app"]`. Tools whose visibility excludes `"model"` are removed from the model's active tool list (`getActiveTools`/`setActiveTools`). App `mcp/toolsCall` is rejected for a tool whose visibility excludes `"app"` and for any tool not belonging to the session's MCP server.
- **Tool hooks**: the `tool_result` hook (using the `tool_call` input recorded by `toolCallId`, or the result's own input) matches a discovered MCP UI tool and launches the app from its metadata resource URI without re-running a duplicate tool call when the result is already present. `/appbridge open <server> <tool>` launches by explicit server/tool and runs the tool if no result is supplied.
- **Resource read**: `openApp` calls `resources/read` for the tool's `resourceUri`. The first content item must have a `ui://` URI and `mimeType: "text/html;profile=mcp-app"`; HTML is taken from `text` or decoded from base64 `blob`. `_meta.ui` from the content is merged over the `resources/list` listing metadata and parsed for `csp`, `permissions`, `prefersBorder`, `availableDisplayModes`, and `preferredDisplayMode`. Unknown display modes are ignored.
- **CSP**: `app.html` is served with `Content-Security-Policy: buildAppCsp(meta.csp)`:

```
default-src 'none';
script-src 'self' 'unsafe-inline' <resourceDomains>;
style-src 'self' 'unsafe-inline' <resourceDomains>;
img-src 'self' data: <resourceDomains>;
font-src 'self' <resourceDomains>;
media-src 'self' data: <resourceDomains>;
connect-src 'self' <connectDomains>;   // omitted domains => connect-src 'none'
frame-src <frameDomains>;              // omitted domains => frame-src 'none'
object-src 'none';
base-uri <baseUriDomains>;             // omitted domains => base-uri 'self'
```

Empty domain lists are omitted; invalid values containing whitespace, `;`, or newlines are dropped. No external origins are allowed unless the server declares them.
- **Permissions and border**: `permissions` is parsed for `camera`, `microphone`, `geolocation`, and `clipboardWrite`; the shim applies it as the iframe `allow` attribute via `buildAllowAttribute`. `prefersBorder` is passed in the manifest and sets the shim's border/background styling.
- **Display modes**: the host supports `inline` and `fullscreen`. The view's modes come from `_meta.ui.availableDisplayModes` (`viewDisplayModes`), falling back to the deprecated `appCapabilities.availableDisplayModes`. The initial `displayMode` is `preferredDisplayMode` when it is supported by both host and view, else `inline`. `ui/request-display-mode` is validated against host and view modes; the shim applies the resulting mode, returns it to the app, and updates host context with `ui/notifications/host-context-changed`.
- **HostContext**: `ui/initialize` returns `toolInfo` (`{ tool: { name, title?, description?, inputSchema? } }`), `theme` (`light`/`dark`), `displayMode`, `availableDisplayModes` (`inline`/`fullscreen`), `containerDimensions` (`960`×`640`), `platform`, `locale`, `timeZone`, and `userAgent`.
- **Host capabilities** (shim `AppBridge`): `openLinks`, `serverTools`, `serverResources`, `logging`, `updateModelContext` (`text` + `structuredContent`), `message` (`text`), and `sandbox` (`csp`/`permissions`) when declared by the resource.

## Host server

`Bun.serve` bound to `127.0.0.1` only.

- Port: when neither `options.port` nor a valid `APPBRIDGE_PORT` env is set, `AppBridgeHost.start()` tries `17337`–`17346` in order, then `0` (ephemeral), advancing to the next candidate when binding fails (Bun's "Failed to start server. Is port X in use?"); if every candidate fails the last error is rethrown. An explicit `options.port`/`APPBRIDGE_PORT` does **not** fall back unless `AppBridgeHostOptions.fallbackPorts` is supplied programmatically (tried in order after it). `0` alone picks an ephemeral port. `host.port`/`host.baseUrl` reflect the bound port.
- Each app session gets a random 32-hex-character `token` and an 8-byte (`16`-hex-character) id. Every `/a/:id/*` and `/ws/:id` request must carry `?token=<token>`; otherwise `401`.
- Host lifecycle and omp UI: hosting and the widget run in the main omp session only; subagent sessions (`ctx.agent.kind === "sub"`) do not start/host appbridge, discover tool metadata, or register/refresh the widget, and their `/appbridge` commands notify that appbridge is main-session only. The extension keeps a widget (`key: "appbridge"`, placement `"belowEditor"`, re-set on every state change) mounted only when at least one ready app exists or the host status is `error`; otherwise it is removed and nothing is shown. When ready apps exist it shows a segmented `<tabs>` carousel when more than one exists (newest auto-selected; duplicate titles get `#1`/`#2` suffixes), the selected app's clickable markdown link `[↗ <title>](<url>)`, and a `Manage` button that opens the manager overlay; when the host is errored with no ready app it shows one line `MCP Apps · appbridge error: <error> — /appbridge restart`. The widget has no status/port line, raw-URL toggle, or host lifecycle controls; `/appbridge restart` stops the active host then starts a fresh host (notifying the new URL/port); `/appbridge stop` closes the host; `/appbridge status|list|ui|open|close|close-all` inspect and manage sessions.
- Manager overlay: opened by `/appbridge ui` (`ui` subcommand), keyboard shortcut `ctrl+shift+a`, or the widget's `Manage` button; requires an interactive TUI and notifies when the host is not running or there are no ready sessions. Header `MCP Apps · N ready · host 127.0.0.1:<port>` (`host not running` when the host has no bound port); compact left ready-session list (title, `server · tool`; click selects; `↑`/`↓` or `j`/`k` move); right pane previews the selected session only, with a PNG snapshot captured on selection (loading spinner; error `snapshot unavailable: …`; inline `<image>`; text fallback `snapshot captured W×H · inline image rendering unavailable in this host`), metadata `server · tool · W×H · KB`, and buttons `Open in Tern` (disabled outside Tern), `Open in browser`, `Recapture`, `Close app`. Keys: `↑`/`↓` (`j`/`k`) select, `Enter` open (Tern inside Tern, else browser), `b` browser, `r` recapture, `x` close app, `Esc` close. Only one captured session is held at a time; the previous snapshot blob is released on selection change and manager close.
- Snapshot mode: the manager reaches the session through a headless Chromium-family browser located via `APPBRIDGE_BROWSER` or standard Edge/Chrome/Chromium paths/`PATH`, driven over CDP, loading the shim URL with `?snapshot=1`, waiting for `window.__appbridgeSnapshotReady` (or `window.__appbridgeSnapshotError`), then `Page.captureScreenshot`. In snapshot mode the shim appends `snapshot=1` to its `/ws/<id>` URL; the host tracks snapshot sockets separately from the live viewer socket so the live socket is never replaced or closed; broadcasts (`sendToSession`/`notifySession`) go to live sockets only. Snapshot replay relies on the shim re-sending the stored manifest `toolInput`/`toolResult` on load.
- Ready sessions always post a transcript link row (`postSessionLink`, `customType: "appbridge-link"`, `excludeFromContext: true`, clickable markdown link) from tool handling and `/appbridge open <server> <tool>`, regardless of whether omp runs inside Tern. `/appbridge open <session-id>` keeps the optional Tern CLI open when `TERN_PANE` is set (`tern browser` + `tern focus` anchored to the session's `owner` or `TERN_PANE`), else posts the link row and prints the URL; if Tern is unreachable it falls back to the URL text. Worst case (plain terminal, no Tern availability) the widget and transcript row give the URL to open manually.
- A newer live WebSocket for the same session takes over: earlier live sockets are closed with code `4001` ("session reopened in another window"). Each session has one active live shim WebSocket; snapshot sockets (`?snapshot=1`) are tracked separately, never replace or close the live socket, and receive no broadcasts from the extension.

### HTTP routes

| Method | Path | Response |
| --- | --- | --- |
| GET | `/health` | `{ ok: true, name: "omp-appbridge", version: "0.0.10", sessions: number }` |
| GET | `/apps` | `{ sessions: AppSessionSummary[] }` |
| GET | `/a/:id/?token=…` | `200 text/html` — `public/shim.html` (`?snapshot=1` puts the shim in snapshot mode) |
| GET | `/a/:id/app.json?token=…` | `200 application/json` — `AppManifest` |
| GET | `/a/:id/app.html?token=…` | `200 text/html; charset=utf-8` — the app HTML, with `Content-Security-Policy: buildAppCsp(meta.csp)` |
| GET | `/a/:id/state?token=…` | `200 application/json` — debug state: `{ id, status, ready, wsConnections, snapshotConnections, lastSize, hostContext, methodCounts }` (`wsConnections` counts live sockets only; `snapshotConnections` counts snapshot sockets) |
| POST | `/a/:id/close?token=…` | ends the session: sends `app/teardown` over its WS, closes its sockets, marks it `closed` (`200 {ok:true,id}`; `401` bad token; `405` non-POST). Idempotent. |
| GET | `/assets/shim.js` | `200 text/javascript` — `public/shim.js` (built; `503` with a "run bun run build:shim" hint when absent) |
| WS | `/ws/:id?token=…` | bridge socket (JSON-RPC 2.0 subset, below); at most one active live socket per session — a newer live connection replaces earlier ones (closed with code `4001`). `?snapshot=1` opens a snapshot socket tracked separately: it never replaces or closes the live viewer socket, and extension broadcasts go to live sockets only. |

`AppSessionSummary`:

```ts
interface AppSessionSummary {
  id: string;
  server: string;
  tool: string;          // MCP tool name
  resourceUri: string;   // ui://…
  title: string;
  url: string;           // http://127.0.0.1:<port>/a/<id>/?token=<token>
  status: "ready" | "closed";
  createdAt: number;
  owner?: number;        // Tern pane id (TERN_PANE) of the omp process that created the session; omitted when unknown/outside Tern
}
```

`owner` is stamped once at session creation from the extension process's `TERN_PANE` environment variable (the Tern pane the omp process runs in) and omitted outside Tern (`TERN_PANE` empty/unset). It is stored on the session record and presence is tested with `!== undefined`; it is used by `/appbridge open <session-id>` as the preferred Tern block anchor.

`HostContext` (used in `AppManifest.hostContext` and `ui/initialize`):

```ts
interface HostContext {
  toolInfo?: {
    tool: {
      name: string;
      title?: string;
      description?: string;
      inputSchema?: Record<string, unknown>;
    };
  };
  theme: "light" | "dark";
  displayMode: "inline" | "fullscreen";
  availableDisplayModes: Array<"inline" | "fullscreen">;
  containerDimensions?: Record<string, unknown>;  // { width: 960, height: 640 }
  platform?: "web" | "desktop" | "mobile";
  locale?: string;
  timeZone?: string;
  userAgent?: string;
}
```

`AppManifest` (served at `/a/:id/app.json`):

```ts
interface AppManifest {
  sessionId: string;
  title: string;
  toolName: string;
  server: string;
  resourceUri: string;
  htmlUrl: string;               // "/a/<id>/app.html?token=<token>"
  sandbox: string;               // "allow-scripts allow-forms" (never allow-same-origin)
  csp?: McpUiResourceCsp;        // merged _meta.ui.csp
  permissions?: McpUiResourcePermissions; // camera/microphone/geolocation/clipboardWrite
  prefersBorder?: boolean;       // merged _meta.ui.prefersBorder
  viewDisplayModes?: McpUiDisplayMode[];  // merged _meta.ui.availableDisplayModes
  preferredDisplayMode?: McpUiDisplayMode; // merged _meta.ui.preferredDisplayMode
  resourceMeta?: McpUiResourceMeta;       // merged _meta.ui object
  toolInput: Record<string, unknown>;
  toolResult: CallToolResult | null;
  hostContext: HostContext;
}
```

The app is rendered in an iframe with `sandbox="allow-scripts allow-forms"` (opaque origin) — the spec's "desktop/native host" path; the host page is a browser page or Tern browser block, not a same-origin web app. The iframe `allow` attribute is built from `permissions` when present.

## WebSocket bridge

Frames are JSON text, JSON-RPC 2.0 subset:

- request: `{ "jsonrpc": "2.0", "id": 1, "method": "…", "params": { … } }`
- response: `{ "jsonrpc": "2.0", "id": 1, "result": { … } }` or `{ "jsonrpc": "2.0", "id": 1, "error": { "code": -32000, "message": "…" } }`
- notification: `{ "jsonrpc": "2.0", "method": "…", "params": { … } }`

### Shim → extension requests

| Method | Params | Result |
| --- | --- | --- |
| `mcp/toolsCall` | `{ name, arguments?, _meta? }` | `CallToolResult` (`{ content, structuredContent?, isError?, _meta? }`) |
| `mcp/resourcesRead` | `{ uri }` | `{ contents: Array<{ uri, mimeType?, text?, blob? }> }` |
| `mcp/resourcesList` | `{ cursor? }` | `{ resources: Array<{ uri, name?, mimeType? }> }` |
| `host/openLink` | `{ url }` | `{}` |
| `host/message` | `{ role: "user", content: ContentBlock[] }` | `{}` |
| `host/updateModelContext` | `{ content?, structuredContent? }` | `{}` |
| `host/requestDisplayMode` | `{ mode: "inline" \| "fullscreen" }` | `{ mode }` |

Notes:

- `mcp/toolsCall` targets the same MCP server as the session. The host rejects an empty `name`, a tool whose visibility lacks `"app"`, and tools from another server. User-approval gating is a follow-up (see `docs/experiments.md`).
- `host/message` text blocks are joined and submitted to omp via `sendUserMessage`.
- `host/updateModelContext` stores `content`/`structuredContent` and delivers it as hidden next-turn context (last write wins).
- `host/requestDisplayMode` validates `inline`/`fullscreen`, lets the host callback accept/override, returns the resulting mode, and updates the session's `hostContext.displayMode`.

### Shim → extension notifications

| Method | Params |
| --- | --- |
| `host/sizeChanged` | `{ width?, height? }` |
| `host/log` | `{ level: "debug" \| "info" \| "warning" \| "error", data?: unknown }` |
| `host/ready` | `{}` |

### Extension → shim requests

| Method | Params | Result |
| --- | --- | --- |
| `app/hostContext` | partial `HostContext` (e.g. `{ theme?, displayMode? }`) | `{}` |

### Extension → shim notifications

| Method | Params | Shim action |
| --- | --- | --- |
| `app/toolInput` | `{ arguments }` | `bridge.sendToolInput({ arguments })` |
| `app/toolResult` | `{ result }` | `bridge.sendToolResult(result)` |
| `app/toolCancelled` | `{ reason? }` | `bridge.sendToolCancelled({ reason })` |
| `app/teardown` | `{}` | teardown bridge, close iframe |

Closing a session (`/appbridge close`, `close-all`, `POST /a/:id/close`, or `/appbridge stop` / `/appbridge restart` for the whole host) sends `app/teardown`, closes sockets and sets `status: "closed"`; `/apps` keeps the entry (the widget only shows `ready` sessions).

## Shim page behavior

1. Derive `sessionId` from `location.pathname` (`/a/<id>/`) and `token` from `location.search`.
2. `GET ./app.json?token=…` → `manifest`. Set border styling from `manifest.prefersBorder` (`true` borders, `false` transparent, omitted auto). Create `<iframe sandbox=manifest.sandbox src=manifest.htmlUrl>` inside `#root`; set `allow` via `buildAllowAttribute(manifest.permissions)` when declared. Apply the initial display mode (`inline` or `fullscreen`) class to `#root`.
3. Open `ws(s)://${location.host}/ws/${sessionId}?token=…`, appending `snapshot=1` as a query parameter to that URL when the page URL carries `?snapshot=1`; JSON-RPC `call(method, params)` / `notify(method, params)`.
4. Create the bridge with host capabilities advertising `openLinks`, `serverTools`, `serverResources`, `logging`, `updateModelContext` (`text` + `structuredContent`), `message` (`text`), and `sandbox` (`csp`/`permissions`) when the manifest declares them:

```ts
const bridge = new AppBridge(
  null, // no embedded MCP client: every MCP call is forwarded over the WS to the extension
  { name: "omp-appbridge", version: "0.0.10" },
  {
    openLinks: {},
    serverTools: {},
    serverResources: {},
    logging: {},
    updateModelContext: { text: {}, structuredContent: {} },
    message: { text: {} },
    // ...(manifest.csp || manifest.permissions ? { sandbox: { csp, permissions } } : {})
  },
  { hostContext: manifest.hostContext },
);
```

5. Handlers (ext-apps `AppBridge` setters, verified against `@modelcontextprotocol/ext-apps@2.2.0`):

| Setter | Action |
| --- | --- |
| `oncalltool(params)` | `call("mcp/toolsCall", params)` |
| `onreadresource(params)` | `call("mcp/resourcesRead", params)` |
| `onlistresources(params)` | `call("mcp/resourcesList", params)` |
| `onlistresourcetemplates()` | `{ resourceTemplates: [] }` |
| `onlistprompts()` | `{ prompts: [] }` |
| `onmessage(params)` | `call("host/message", params)` then `{}` |
| `onopenlink(params)` | `call("host/openLink", params)` then `{}` |
| `onupdatemodelcontext(params)` | `call("host/updateModelContext", params)` then `{}` |
| `onrequestdisplaymode({ mode })` | Validate `mode` against host modes (`HostContext.availableDisplayModes`) and view modes (`manifest.viewDisplayModes ?? bridge.getAppCapabilities()?.availableDisplayModes`); if invalid return `{ mode: current }`. Else `call("host/requestDisplayMode", { mode })`, apply the returned mode to `HostContext`/root class, `bridge.setHostContext(...)`, return `{ mode: actual }`. |
| `onsizechange({ width, height })` | `notify("host/sizeChanged", { width, height })` |
| `onloggingmessage(params)` | `notify("host/log", { level: params.level, data: params.data })` |
| `oninitialized()` | `bridge.sendToolInput({ arguments: manifest.toolInput })`; if `manifest.toolResult` then `bridge.sendToolResult(manifest.toolResult)` |

6. `await bridge.connect(new PostMessageTransport(iframe.contentWindow, iframe.contentWindow))`.
7. On extension messages: `app/hostContext` merges the partial update into the current host context, applies any display-mode change, calls `bridge.setHostContext(next)`, and replies `{}`; `app/toolResult` → `bridge.sendToolResult(result)`; `app/toolCancelled` → `bridge.sendToolCancelled(...)`; `app/teardown` → teardown and close.
8. Show a visible error banner in `#root` when `app.json` or the WebSocket fails.
9. In snapshot mode (`?snapshot=1`) the shim relies on the same `oninitialized` replay of the stored manifest `toolInput`/`toolResult` on load, sets `window.__appbridgeSnapshotReady` once the bridge/replay is ready, and sets `window.__appbridgeSnapshotError` on a manifest/WebSocket error; its snapshot socket keeps the live viewer socket alive.

The shim bundle is built with `bun run --cwd omp-extension build:shim` → `omp-extension/public/shim.js` (gitignored).

## Extension → omp session mapping

| Bridge event | omp action |
| --- | --- |
| `host/message` | `pi.sendUserMessage(text)` |
| `host/updateModelContext` | stash; at next user turn `pi.sendMessage({ customType: "appbridge-context", content, display: false }, { deliverAs: "nextTurn" })` |
| `host/openLink` | open in system browser (`pi.exec`, per-platform `open` / `cmd /c start` / `xdg-open`) |
| `host/log` | `pi.logger.debug` |
| `host/requestDisplayMode` | accept `inline` / `fullscreen` (callback may override), update session host context, return `{ mode }`; shim applies the layout and emits `host-context-changed` |
