# tern-mcp-apps (public distribution)

MCP Apps for **omp** (an extension hosting the app-bridge) and **Tern** (a plugin opening the app inline next to omp). Built artifacts only — nothing to install, build, or compile.

Version: 0.0.6

- `package.json` — root package: `omp plugin install github:quantcompute/tern-mcp-apps-public` reads `omp.extensions` → `./omp-extension/index.js`.
- `omp-extension/` — omp extension: `index.js` (single bundled file, deps inlined) + `public/shim.html`, `public/shim.js`; its own `package.json` points omp at `./index.js` for `omp -e ./omp-extension`.
- `tern-plugin/` — Tern plugin: `plugin.toml`, window half `window.luau`, optional remote host half `host.luau`.
- `examples/demo-mcp-server/server.js` — bundled demo MCP server (Streamable HTTP, one tool `show_chart` with a `ui://` chart app).
- `.mcp.json` — registers the demo server as `appbridge-demo` when run from this repo.
- `docs/` — architecture, bridge protocol (HTTP/WS contract, states, events), experiment notes.

Source, tests and build scripts live in the private development repo (`quantcompute/tern-mcp-apps`); this repo is regenerated from it.

## Quick start

```sh
# demo MCP server on 127.0.0.1:17400 (tool show_chart → ui://appbridge-demo/chart.html)
bun examples/demo-mcp-server/server.js
```

Install / load the omp extension (pick one):

```sh
# install from GitHub (root package.json declares omp.extensions → omp-extension/index.js)
omp plugin install github:quantcompute/tern-mcp-apps-public

# or run it without installing, from a clone (run from the repo root so .mcp.json is picked up)
omp -e ./omp-extension
```

Then in an omp session:

```
/appbridge stop        # after .mcp.json appears/changes in a running session
/appbridge open appbridge-demo show_chart {"symbol":"NVDA"}
```

The extension listens on `http://127.0.0.1:17337` (`APPBRIDGE_PORT` overrides). A tool call to `show_chart` (by you or the model, `mcp__appbridge_demo_show_chart`) opens a session; `/appbridge list` shows them, `/appbridge status` prints health.

### In Tern

```sh
tern plugin install github.com/quantcompute/tern-mcp-apps-public/tern-plugin
# or: tern plugin link <path-to-this-repo>/tern-plugin
```

- A session that becomes ready (model tool call, or `/appbridge open …`) automatically opens in a browser block anchored to the pane that initiated it (`owner`), only when that `owner` pane is a pane of the session's host in the Tern window's tabs (Tern sessions are window-scoped, so the initiating pane is in one window), focused for input. Sessions without an `owner` pane in this window are manual-only; one session has at most one block per window (an existing block is focused instead of opening another), and the extension keeps one active shim WebSocket per session (newer connection closes older ones with `4001`).
- Palette: `MCP Apps: Open`, `Open Beside`, `Pick…`, per-session `Open <title> (<id>)` rows, `Close…`, `Close All`, `Status`.

### Outside Tern (plain terminal)

No Tern needed: the extension posts a display-only transcript row with a clickable link to the app:

```
↗ MCP App ready: Show chart (08984d97213e60b9)
```

Open the link in any browser (the shim + AppBridge work in a normal browser tab).

### omp on a Tern remote host

Install the Tern plugin on **both** machines (window machine + each remote host, e.g. `tern plugin install github.com/quantcompute/tern-mcp-apps-public/tern-plugin` in a pane on the remote host) and load the extension in the remote omp (`omp -e <path>/omp-extension`, with its own MCP config). The window half fetches `/apps` through the remote host half on that host's loopback; blocks opened for remote panes load `127.0.0.1` on the remote host. No port forwarding needed for discovery; the page leg also uses the remote loopback by default.

## omp commands

```
/appbridge status
/appbridge list
/appbridge open <server> <tool> [jsonArgs]   # create a session for a tool
/appbridge open <session-id|prefix>          # open an existing ready session in Tern
/appbridge close <session-id|prefix>         # end a session (app/teardown + close blocks)
/appbridge close-all
/appbridge stop
```

## Files the built pieces expect

- `publicDir` for the shim resolves to `omp-extension/public/` next to the bundled `index.js`; keep the folder together.
- Tern plugin files stay together in one directory (`tern-plugin/`).
- State and config: port `APPBRIDGE_PORT` (default 17337); `TERN_PANE` presence switches Tern auto-open vs. the inline link row; `TERN_PANE` stamps each session's `owner` for pane-anchored auto-open; Tern `tern.kv` keys `base_url`, `auto_open`.

See `docs/bridge-protocol.md` for the HTTP/WS contract and `docs/architecture.md` for the design.
