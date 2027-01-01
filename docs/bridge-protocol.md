# Bridge protocol (v0)

Authoritative contract between the three pieces:

- **omp extension** (`omp-extension/src/**`) — runs in the omp process (Bun). Owns the MCP connection, the app session store, and the HTTP + WebSocket server.
- **shim page** (`omp-extension/public/**`) — runs inside Tern's web view. Hosts the MCP App in a sandboxed iframe, runs the ext-apps `AppBridge`, and relays the app's requests to the extension over WebSocket.
- **Tern plugin** (`tern-plugin/**`) — Luau. Finds a ready session on the extension's HTTP API and opens its shim URL in a Tern browser block anchored to the omp pane that initiated the session, in the window that initiated it.

```
Tern browser block (web view)
  └─ shim page  ──WS──▶  omp extension host  ──▶  MCP server (Streamable HTTP)
       └─ sandboxed iframe (ui:// HTML)          └─▶  omp session (sendUserMessage, context)
```

## Host server

`Bun.serve` bound to `127.0.0.1` only.

- Port: `APPBRIDGE_PORT` env, default `17337`. `0` picks an ephemeral port (the chosen port is exposed on the host instance).
- Each app session gets a random 32-hex-character `token`. Every `/a/:id/*` and `/ws/:id` request must carry `?token=<token>`; otherwise `401`.

### HTTP routes

| Method | Path | Response |
| --- | --- | --- |
| GET | `/health` | `{ ok: true, name: "omp-appbridge", version: "0.0.5", sessions: number }` |
| GET | `/apps` | `{ sessions: AppSessionSummary[] }` |
| GET | `/a/:id/?token=…` | `200 text/html` — `public/shim.html` |
| GET | `/a/:id/app.json?token=…` | `200 application/json` — `AppManifest` |
| GET | `/a/:id/app.html?token=…` | `200 text/html; charset=utf-8` — the app HTML, with `Content-Security-Policy: buildAppCsp(meta.csp)` |
| GET | `/a/:id/state?token=…` | `200 application/json` — debug state: `{ id, status, ready, wsConnections, lastSize, hostContext, methodCounts }` |
| POST | `/a/:id/close?token=…` | ends the session: sends `app/teardown` over its WS, closes its sockets, marks it `closed` (`200 {ok:true,id}`; `401` bad token; `405` non-POST). Idempotent. |
| GET | `/assets/shim.js` | `200 text/javascript` — `public/shim.js` (built; `503` with a "run bun run build:shim" hint when absent) |
| WS | `/ws/:id?token=…` | bridge socket (JSON-RPC 2.0 subset, below); at most one active socket per session — a newer connection replaces earlier ones (closed with code `4001`, reason `session reopened in another window`) |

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
  window?: string;       // Tern window key (TERN_WINDOW_KEY) of the omp process that created the session; "" for the first window; omitted when unknown/outside Tern
}
```

`owner` and `window` are stamped once at session creation from the extension process's `TERN_PANE` and `TERN_WINDOW_KEY` environment variables (the Tern pane and window the omp process runs in) and omitted outside Tern (`TERN_PANE` empty/unset). Both are stored on the session record; presence is tested with `!== undefined` so `window: ""` is kept in summaries and JSON.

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
  csp?: McpUiResourceCsp;        // _meta.ui.csp from the UI resource, if any
  toolInput: Record<string, unknown>;
  toolResult: CallToolResult | null;
  hostContext: {
    theme: "light" | "dark";
    displayMode: "inline" | "fullscreen";
    availableDisplayModes: Array<"inline" | "fullscreen">;
  };
}
```

CSP for `app.html` (`buildAppCsp` in `src/csp.ts`):

```
default-src 'none';
script-src 'unsafe-inline' <csp.resourceDomains>;
style-src 'unsafe-inline' <csp.resourceDomains>;
img-src data: <csp.resourceDomains>;
font-src data: <csp.resourceDomains>;
media-src data: <csp.resourceDomains>;
connect-src <csp.connectDomains>;
frame-src <csp.frameDomains | 'none'>;
base-uri <csp.baseUriDomains | 'none'>
```

Empty domain lists are omitted (so no external connections by default). The app is rendered in an iframe with `sandbox="allow-scripts allow-forms"` (opaque origin) — this is the spec's "desktop/native host" path; the host page is a web view, not a same-origin web app.

## WebSocket bridge

Frames are JSON text, JSON-RPC 2.0 subset:

- request: `{ "jsonrpc": "2.0", "id": 1, "method": "…", "params": { … } }`
- response: `{ "jsonrpc": "2.0", "id": 1, "result": { … } }` or `{ "jsonrpc": "2.0", "id": 1, "error": { "code": -32000, "message": "…" } }`
- notification: `{ "jsonrpc": "2.0", "method": "…", "params": { … } }`

### Shim → extension requests

| Method | Params | Result |
| --- | --- | --- |
| `mcp/toolsCall` | `{ name, arguments?, _meta? }` | `CallToolResult` (`{ content, structuredContent?, isError?, _meta? }`) |
| `mcp/resourcesRead` | `{ uri }` | `{ contents: Array<{ uri, mimeType?, text? }> }` |
| `mcp/resourcesList` | `{ cursor? }` | `{ resources: Array<{ uri, name?, mimeType? }> }` |
| `host/openLink` | `{ url }` | `{}` |
| `host/message` | `{ role: "user", content: ContentBlock[] }` | `{}` |
| `host/updateModelContext` | `{ content?, structuredContent? }` | `{}` |
| `host/requestDisplayMode` | `{ mode: "inline" \| "fullscreen" }` | `{ mode }` |

Notes:

- `mcp/toolsCall` targets the same MCP server as the session. The host rejects empty `name`. Visibility/approval gating is a follow-up (see `docs/experiments.md`).
- `host/message` text blocks are joined and submitted to omp via `sendUserMessage`.
- `host/updateModelContext` is stored and delivered as a hidden next-turn context message (last write wins).

### Shim → extension notifications

| Method | Params |
| --- | --- |
| `host/sizeChanged` | `{ width?, height? }` |
| `host/log` | `{ level: "debug" \| "info" \| "warning" \| "error", data?: unknown }` |
| `host/ready` | `{}` |

### Extension → shim requests

| Method | Params | Result |
| --- | --- | --- |
| `app/hostContext` | `{ theme?, displayMode? }` | `{}` |

### Extension → shim notifications

| Method | Params | Shim action |
| --- | --- | --- |
| `app/toolInput` | `{ arguments }` | `bridge.sendToolInput({ arguments })` |
| `app/toolResult` | `{ result }` | `bridge.sendToolResult(result)` |
| `app/toolCancelled` | `{ reason? }` | `bridge.sendToolCancelled({ reason })` |
| `app/teardown` | `{}` | teardown bridge, close iframe |

Closing a session (`/appbridge close`, `close-all`, `POST /a/:id/close`, or `MCP Apps: Close…`/`Close All` in Tern) sends `app/teardown`, closes the session's sockets and sets `status: "closed"`; `/apps` keeps the entry (rows/pickers/auto-open only use `ready`). The Tern plugin's poll closes any browser block whose session is no longer `ready` or has dropped out of `/apps`.

## Shim page behavior

1. Derive `sessionId` from `location.pathname` (`/a/<id>/`) and `token` from `location.search`.
2. `GET ./app.json?token=…` → `manifest`. Create `<iframe sandbox=manifest.sandbox src=manifest.htmlUrl>` inside `#root`.
3. Open `ws(s)://${location.host}/ws/${sessionId}?token=…`; JSON-RPC `call(method, params)` / `notify(method, params)`.
4. Create the bridge:

```ts
const bridge = new AppBridge(
  null, // no embedded MCP client: every MCP call is forwarded over the WS to the extension
  { name: "omp-appbridge", version: "0.0.5" },
  { openLinks: {}, serverTools: {}, serverResources: {}, updateModelContext: { text: {} }, logging: {} },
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
| `onrequestdisplaymode({ mode })` | `call("host/requestDisplayMode", { mode })` |
| `onsizechange({ width, height })` | `notify("host/sizeChanged", { width, height })` |
| `onloggingmessage(params)` | `notify("host/log", { level: params.level, data: params.data })` |
| `oninitialized()` | `bridge.sendToolInput({ arguments: manifest.toolInput })`; if `manifest.toolResult` then `bridge.sendToolResult(manifest.toolResult)` |

6. `await bridge.connect(new PostMessageTransport(iframe.contentWindow, iframe.contentWindow))`.
7. On extension notifications: `app/hostContext` → `bridge.setHostContext(next)`; `app/toolResult` → `bridge.sendToolResult(result)`; `app/toolCancelled` → `bridge.sendToolCancelled(...)`; `app/teardown` → teardown and close.
8. Show a visible error banner in `#root` when `app.json` or the WebSocket fails.

The shim bundle is built with `bun run --cwd omp-extension build:shim` → `omp-extension/public/shim.js` (gitignored).

## Extension → omp session mapping

| Bridge event | omp action |
| --- | --- |
| `host/message` | `pi.sendUserMessage(text)` |
| `host/updateModelContext` | stash; at next user turn `pi.sendMessage({ customType: "appbridge-context", content, display: false }, { deliverAs: "nextTurn" })` |
| `host/openLink` | open in system browser (`pi.exec`, per-platform `open` / `cmd /c start` / `xdg-open`) |
| `host/log` | `pi.logger.debug` |
| `host/requestDisplayMode` | accept `inline` / `fullscreen`, else keep current; return `{ mode }` |

## Tern plugin

Base URL: `tern.getenv("APPBRIDGE_URL")` or `tern.kv.get("base_url")` or `http://127.0.0.1:17337`.

Auto-open requires the extension to stamp `window`/`owner` on the session: sessions without them are never auto-opened (manual open still works). One session has at most one browser block per window, and only one active shim WebSocket (newer connection closes older ones with `4001`).

- `GET <base>/apps` → pick the newest `ready` session.
- Window selection: a session belongs to the window whose key equals `session.window` (`cx.window_key()`, the `TERN_WINDOW_KEY` of the omp process). Auto-open only considers sessions of this window; when `session.window` is absent it falls back to `session.owner` being a pane of the session's host (`session._host_id`; the local host for local sessions) in this window's tabs, and when neither is known the session is never auto-opened (manual open still works). Sessions without `window`/`owner` are manual-only.
- Owner pane: `session.owner` when it is a pane of the session's host and is a block in this window's tabs; else `cx.session:focused()` when `cx.session:pane(id)` is an agent pane, else the first agent pane `cx.session:pane(id)` resolves in this window. (`cx.agents:list()` and `cx.session:panes()` include panes of sessions attached from other hosts; those are not blocks in this window.)
- Open: before opening, the plugin lists this window's browser blocks (`browser {op:"blocks"}`) and focuses an existing block whose URL matches `/a/<id>/` instead of creating another; a per-session in-flight guard prevents concurrent opens for the same session, so one session has at most one block per window. Otherwise it calls `cx.browser:call({ op = "open", url = session.url, owner = owner, corner = "br", width = 960, height = 640 })`; `how = "beside"` variant docks the block next to the pane instead of floating. The open result carries `{ block, url }`; the plugin then calls `cx.layout:focus(block)` so the page has keyboard without a click.
- Auto-open: a 2 s timer polls `/apps`; the first successful poll only records the baseline of ready session ids. Later polls open the newest ready id not seen before that belongs to this window (floating, over the initiating pane). `tern.kv` key `auto_open = false` disables the automatic open while keeping the baseline.
- Commands (`tern.command`, `run(cx)` takes no args): `open`, `open-beside`, `pick`, `status`, plus one dynamic `session-<id>` row per ready session (`MCP Apps: Open <title> (<short id>)`, hidden via `available` once the session leaves `/apps`). `pick` uses `cx:pick` with items `{label: title, detail: "<short id> · <tool>", group: "MCP Apps", icon: "sparkle", id}` (newest first); the answer table carries `id`.
- omp side: `/appbridge open <session-id|prefix>` resolves a unique ready session in the host store and opens it through the Tern CLI (`tern browser '{"op":"open", url, owner, corner:"br", width:960, height:640}'` then `tern focus <block>`), using the session's `owner` or falling back to `TERN_PANE`, and falling back to the URL text when Tern is unreachable. When the session has a `window`, both commands run as `tern --window <session.window> …`, targeting the initiating window.
- Remote hosts: the window half fetches `/apps` from this machine directly, and for each connected remote host (`host.kind == "remote"`, `host.state == "connected"`) sends `{ op: "fetch", port: base_port, path: "/apps" }` through `cx.hosts:send(host.id, …)` to this plugin's host half on that host. `tern-plugin/host.luau` handles the `message` hook, fetches `http://127.0.0.1:<port><path>` from the daemon's machine with `tern.fetch`, and replies `{ status, error, body }` (only `/apps`, `/health`; body ≤ 4 MiB). Entries are merged oldest→newest with `_host_id`/`_host_name` on each session; the owner is `session.owner` when it is a pane of the session's host (the `kind == "local"` host for local sessions) and is a block in this window's tabs, else picked from `host.panes` intersected with panes that are blocks in this window's tabs (`cx.session:tabs()` + `cx.session:layout(tab.id)` leaves/floats; `cx.session:pane(id)` alone also covers panes of attached sessions not shown here, which `browser open` rejects), preferring the focused pane when it is an agent pane, then an agent pane, then any pane of that host. Each source (local key `0`, or host id) has its own poll baseline.
- Stale-block cleanup: the poll lists `browser {op:"blocks"}` and closes any block whose URL matches `/a/<id>/` for an id not in the current ready set (closed session or vanished host), so `/appbridge close`, `MCP Apps: Close…`/`Close All` and restarts clean up their windows. Cleanup runs only when the ready-set signature changes, or after 3 consecutive polls where no host answered (not on every 2 s poll). `close_session_on_host` POSTs `/a/<id>/close<token>` for local sessions and sends `{op:"close", port, id, token}` to the session host's `host.luau` for remote ones.
