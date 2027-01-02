# tern-mcp-apps (public distribution)

MCP Apps for **omp**: the extension is the MCP Apps host (one host per main omp process, with a capability handshake, tool metadata discovery, tool hooks, CSP/permissions, display modes, a widget below the composer with a `Manage` button, an MCP Apps manager overlay with selected-session snapshot previews, and a transcript link row). Built artifacts only — nothing to install, build, or compile.

Version: 0.0.11

- `package.json` — root package: `omp plugin install github:quantcompute/tern-mcp-apps-public` reads `omp.extensions` → `./omp-extension/index.js`.
- `omp-extension/` — omp extension: `index.js` (single bundled file, deps inlined) + `public/shim.html`, `public/shim.js`; its own `package.json` points omp at `./index.js` for `omp -e ./omp-extension`.
- `examples/demo-mcp-server/server.js` — bundled demo MCP server (Streamable HTTP, one tool `show_chart` with a `ui://` chart app).
- `examples/demo-mcp-server/mcp.json.example` — example MCP config for the demo server (not loaded automatically; the package ships no root `.mcp.json` so omp never auto-discovers it).
- `docs/` — architecture, bridge protocol (HTTP/WS contract, states, events), experiment notes.

Source, tests and build scripts live in the private development repo (`quantcompute/tern-mcp-apps`); this repo is regenerated from it.

## Quick start

Install / load the omp extension (pick one):

```sh
# install from GitHub (root package.json declares omp.extensions → omp-extension/index.js)
omp plugin install github:quantcompute/tern-mcp-apps-public

# or run it without installing, from a clone
omp -e ./omp-extension
```

The installed plugin intentionally registers no MCP server: this package ships no root `.mcp.json`, so installing it never produces a failed `appbridge-demo` connection (omp's plugin provider auto-discovers root `.mcp.json`/`mcp.json` in enabled extensions).

Try it end to end with the optional demo MCP server (needs Bun on the host that runs it):

```sh
# demo MCP server on 127.0.0.1:17400 (tool show_chart → ui://appbridge-demo/chart.html)
bun examples/demo-mcp-server/server.js
```

Register the demo server with omp by copying or merging `examples/demo-mcp-server/mcp.json.example` into your project `.mcp.json` or `~/.omp/agent/mcp.json`, or set `APPBRIDGE_MCP_SERVERS`. Then in an omp session:

```
/appbridge restart     # reload MCP config so appbridge-demo is picked up
/appbridge open appbridge-demo show_chart {"symbol":"NVDA"}
```

The extension is the host: each main omp process runs its own app-bridge host and binds `127.0.0.1:17337`, falling back to `17338`–`17346` then an ephemeral port when busy; an explicit `APPBRIDGE_PORT` pins one port with no fallback unless `fallbackPorts` is passed programmatically. Hosting and the widget run in the main omp session only (subagent sessions skip them; their `/appbridge` commands notify that appbridge is main-session only). A tool call to `show_chart` (by you or the model, `mcp__appbridge_demo_show_chart`) opens a session; every ready session posts a clickable transcript link row and appears in the widget below the composer while ready apps exist. The widget is hidden when there are no ready apps (and no error), shows a one-line error with `/appbridge restart` if the host failed to start, and otherwise shows a segmented `<tabs>` carousel when more than one ready app exists (newest auto-selected; duplicate titles numbered), the selected app's clickable markdown link to its session URL, and a `Manage` button — host lifecycle is via `/appbridge restart` and `/appbridge stop`. Open a link in any browser: the shim and AppBridge work in a normal browser tab.

The widget's `Manage` button — or `/appbridge ui` (`ui` subcommand) / `ctrl+shift+a` — opens the MCP Apps manager overlay (needs an interactive TUI; notifies when the host is not running or there are no ready sessions): header `MCP Apps · N ready · host 127.0.0.1:<port>` (`host not running` when the host has no bound port), a left ready-session list (`title`, `server · tool`; click selects; `↑`/`↓` or `j`/`k` move), and a right pane previewing the selected session only with a PNG snapshot captured on selection (loading spinner; `snapshot unavailable: …` on error; inline `<image>`; text fallback `snapshot captured W×H · inline image rendering unavailable in this host`), metadata `server · tool · W×H · KB`, and buttons `Open in Tern` (disabled outside Tern), `Open in browser`, `Recapture`, `Close app`. Keys: `↑`/`↓` (`j`/`k`) select, `Enter` open (Tern inside Tern, else browser), `b` browser, `r` recapture, `x` close app, `Esc` close. Only one captured session is held at a time; the snapshot blob is released on selection change and manager close. Previews need a headless Chromium-family browser found via `APPBRIDGE_BROWSER` or standard Edge/Chrome/Chromium paths/`PATH`, driven over CDP against the session URL with `?snapshot=1`: the shim appends `snapshot=1` to its `/ws/<id>` URL so the host tracks snapshot sockets separately and never replaces or closes the live viewer socket (broadcasts go to live sockets only; `/a/<id>/state` reports `wsConnections` live-only and `snapshotConnections`), and the shim replays the stored manifest tool input/result on load. Terminal inline images use kitty graphics, iTerm2, or sixel, with an alt-text fallback; Tern renders images natively.

### MCP Apps host behavior

- Advertises MCP Apps support on MCP `initialize` (`io.modelcontextprotocol/ui`, `text/html;profile=mcp-app`), discovers tools from `tools/list` metadata (`_meta.ui.resourceUri` or deprecated `_meta["ui/resourceUri"]`), refreshes on `tools/list_changed` / `resources/list_changed`, and hooks `tool_call` / `tool_result` to launch the app.
- App-only tools (`_meta.ui.visibility` without `"model"`) are removed from the model's active tool list; app `tools/call` is limited to `"app"`-visible tools on the session's own MCP server.
- Reads `resources/read` for a `ui://` resource with `mimeType: "text/html;profile=mcp-app"` (`text` or base64 `blob`), merges `_meta.ui` over listing metadata, enforces CSP, applies `permissions` as the iframe `allow` attribute, honors `prefersBorder`, and selects/validates display modes (`inline`/`fullscreen`).
- `ui/initialize` returns `HostContext` (tool info, theme, display mode, 960×640 container dimensions, platform, locale, time zone, user agent) and host capabilities (open links, server tools/resources, logging, model context with text + structuredContent, messages, and sandbox CSP/permissions when declared).

### Optional Tern CLI open

When omp runs in a Tern pane (`TERN_PANE` set), `/appbridge open <session-id>` can open the same session URL in a Tern browser block via `tern browser` + `tern focus`, anchored to the session's `owner` pane (falling back to `TERN_PANE`). If Tern is unavailable or omp is not in a Tern pane, the link row is posted and the URL printed instead. Sessions always post the clickable transcript link row and appear in the widget below the composer while ready. The manager's `Open in Tern` button is disabled outside Tern; `Enter` opens the selected session in Tern when inside Tern and in the browser otherwise, and Tern renders snapshot previews natively as inline images.

## omp commands

```
/appbridge status
/appbridge list
/appbridge ui                                # open the MCP Apps manager overlay (also ctrl+shift+a)
/appbridge open <server> <tool> [jsonArgs]   # create a session for a tool
/appbridge open <session-id|prefix>          # open an existing ready session (Tern CLI block in a Tern pane, else link row)
/appbridge close <session-id|prefix>         # end a session (app/teardown + close sockets)
/appbridge close-all
/appbridge restart                           # stop active host, start fresh host (new URL/port)
/appbridge stop                              # close host
```

## Files the built pieces expect

- `publicDir` for the shim resolves to `omp-extension/public/` next to the bundled `index.js`; keep the folder together.
- State and config: port `APPBRIDGE_PORT` pins one port (default tries 17337–17346 then ephemeral); `APPBRIDGE_BROWSER` pins the headless Chromium-family browser used by manager snapshot previews (otherwise auto-detected from standard Edge/Chrome/Chromium paths and `PATH`); `TERN_PANE` only selects the optional Tern CLI block for `/appbridge open <session-id>` (the transcript link row is posted regardless) and stamps each session's `owner` for pane-anchored opening.
- Host UI: widget key `appbridge` (placement `belowEditor`) mounted only while ready apps exist or the host is errored (otherwise removed), showing a segmented `<tabs>` carousel when more than one ready app exists (newest auto-selected; duplicate titles numbered), the selected app's clickable markdown link, and a `Manage` button that opens the MCP Apps manager overlay, or a one-line error with `/appbridge restart`; `/appbridge ui` (also `ctrl+shift+a`) opens the manager, whose left list selects ready sessions and whose right pane previews the selected session only as a PNG snapshot captured on selection (`snapshot unavailable: …` on error; inline `<image>` where kitty graphics, iTerm2, or sixel is supported; otherwise text fallback `snapshot captured W×H · inline image rendering unavailable in this host`; Tern renders images natively) with metadata and `Open in Tern` (disabled outside Tern), `Open in browser`, `Recapture`, `Close app` actions, keys `↑`/`↓` (`j`/`k`) select, `Enter` open (Tern inside Tern, else browser), `b` browser, `r` recapture, `x` close app, `Esc` close; one captured session at a time, snapshot blob released on selection change and manager close. Snapshots need a headless Chromium-family browser found via `APPBRIDGE_BROWSER` or standard Edge/Chrome/Chromium paths/`PATH`; capture opens the session with `?snapshot=1`, in which the shim appends `snapshot=1` to its `/ws/<id>` URL so the host tracks snapshot sockets separately and never replaces or closes the live viewer socket (broadcasts go to live sockets only; `/a/<id>/state` reports `wsConnections` live-only and `snapshotConnections`), and the shim replays the stored manifest tool input/result on load. `/appbridge restart` restarts the host, `/appbridge stop` closes it; subagent sessions skip hosting/widget.
- Tool discovery, CSP/permissions, display modes, and session state are described in `docs/`.

See `docs/bridge-protocol.md` for the HTTP/WS contract and `docs/architecture.md` for the design.
