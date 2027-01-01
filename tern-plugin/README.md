# Tern plugin: MCP Apps

This plugin opens ready MCP Apps from the local omp app-bridge host in Tern browser blocks. It talks to the extension over its HTTP API (`GET /apps`, `GET /health`), picks a `ready` session, and opens that session's shim URL anchored to the omp pane that initiated the session, in the Tern window that initiated it.

Two paths open a block:

- **Auto-open:** the plugin polls `/apps` every 2 s. Sessions that were already ready when the plugin (re)loaded form the baseline and are not opened; any session that becomes ready afterwards (a model tool call that matched an MCP UI tool, or `/appbridge open …` in omp) is opened in a floating block over the pane that initiated the session (falling back to the focused agent pane), only in the window that initiated it: `session.window == cx.window_key()`; when `window` is absent it falls back to `session.owner` being a qualifying pane of the session's host in this window's tabs, and with neither known it skips auto-open.
- **Manual:** the palette commands below. `MCP Apps: Pick…` lists every ready session in a picker over the focused pane; each ready session also gets its own palette row `MCP Apps: Open <title> (<short id>)` (hidden once the session leaves `/apps`); `MCP Apps: Open` / `Open Beside` open the newest ready session regardless of the poll baseline.

After a block opens, the plugin calls `cx.layout:focus(block)` so the page has keyboard/pointer without a click (a floating Tern browser block does not take focus on its own; `Open Beside` docks and focuses anyway).

## Halves

| File | Entry | Runs on | Does |
| --- | --- | --- | --- |
| `plugin.toml` | manifest | — | `service = "host.luau"`, `window = "window.luau"` |
| `host.luau` | host half | each Tern daemon where installed (local and/or remote host) | Answers `message` hooks: `{op:"fetch", port, path:"/apps" | "/health"}` fetches `http://127.0.0.1:<port><path>` from that machine; `{op:"close", port, id, token}` POSTs `/a/<id>/close?token=…` there (id/token must be hex) |
| `window.luau` | window half | the machine showing the window | Polls/merges `/apps` (local direct fetch + remote hosts via `cx.hosts:send`), auto-opens, picker, rows, commands |

## Remote hosts

If omp runs in a pane on a Tern remote host, the extension's host is on that remote machine's loopback. Install this plugin on **both** machines:

- window machine: `tern plugin link <path-to>/tern-plugin` (window half);
- remote host (run in a pane there): `tern plugin install <git-or-path>` or `tern plugin link <path>` (host half).

The window half asks each connected remote host's host half for `/apps` (`cx.hosts:send(host.id, {op:"fetch", port, path})`); `host.luau` fetches from that host's loopback and replies with `{status, body, error}` (only `/apps` and `/health`, bodies capped at 4 MiB). Sessions from a host carry that host id; opening one prefers the session's `owner` pane when it belongs to that host and is shown in the window, else an agent pane of that host, as the block owner, so Tern opens the block on that host and the page/WebSocket load `127.0.0.1` there. Auto-open is scoped to the initiating window via `session.window`, with `session.owner` as fallback. Each host has its own poll baseline, so existing sessions on a newly connected host are not auto-opened.

Without the host half on the remote host, remote sessions don't show up in the window's snapshot; `/appbridge open <id>` from the remote omp still opens them (it runs `tern browser` on that host, relayed to the window).

## Prerequisites

- The omp extension (`omp-extension`) is running and serving the app-bridge host on `http://127.0.0.1:17337` (its default port), and at least one MCP App session has status `ready`.
- To point at a different host, set the `APPBRIDGE_URL` environment variable, or store a `base_url` string in `tern.kv` under the key `base_url`:

  ```lua
  tern.kv.set("base_url", "http://127.0.0.1:17337")
  ```

## Settings (tern.kv)

| Key | Default | Meaning |
| --- | --- | --- |
| `base_url` | `http://127.0.0.1:17337` (after `APPBRIDGE_URL`) | Host base URL. |
| `auto_open` | `true` | Set to `false` to keep polling the baseline but never open a block automatically. |

## Install

For development, link the plugin directory:

```sh
tern plugin link <path-to>/tern-plugin
```

Or install it as a normal plugin:

```sh
tern plugin install <path-to>/tern-plugin
```

## Commands

| Command | Id | What it does |
| --- | --- | --- |
| MCP Apps: Open | `open` | Opens the newest ready app session in a floating browser block anchored to the session's initiating pane, falling back to the focused agent pane (bottom-right, 960×640), then focuses it; focuses an existing block for the same session instead of opening another. |
| MCP Apps: Open Beside | `open-beside` | Opens the newest ready app session docked beside the session's initiating pane, falling back to the focused agent pane (`how = "beside"`), then focuses it; deduped the same way. |
| MCP Apps: Pick… | `pick` | `cx:pick` over the focused pane listing every ready session (newest first, `title` + `short id · tool`); choosing one opens and focuses its block. |
| MCP Apps: Open `<title>` (`<short id>`) | `session-<id>` | One row per ready session, registered as sessions appear; opens and focuses that session. `available` hides the row when the session is no longer ready. |
| MCP Apps: Close… | `close` | `cx:pick` over ready sessions; the chosen session is ended (`POST /a/<id>/close` locally, or the host half's `op:"close"` remotely) and every browser block showing it is closed. |
| MCP Apps: Close All | `close-all` | Ends every ready session in the snapshot and closes their browser blocks. |
| MCP Apps: Status | `status` | Checks `GET /health` on the app-bridge host and reports the base URL, ready count and session count. |

Closing works on both halves: locally the window half POSTs to `http://127.0.0.1:<port>/a/<id>/close?token=…` directly; for a session on a remote host it sends `{op:"close", port, id, token}` to that host's `host.luau`, which POSTs from that machine. Stale blocks whose session turned `closed` or vanished from `/apps` (e.g. after `/appbridge close <id>` in omp) are closed once per session id during cleanup (see Stability below).

`/appbridge open <session-id|prefix>` in omp also opens an existing session in Tern (via `tern browser` + `tern focus`), using the session's `owner` when set, else the pane from `TERN_PANE`, as the owner. When the session names a window (`session.window`), both commands run as `tern --window <session.window> …`, so they target the initiating window.

Owner and window selection: the extension stamps each session at creation with `owner` = the Tern pane id (`TERN_PANE`) and `window` = the Tern window key (`TERN_WINDOW_KEY`, `""` for the first window; both omitted outside Tern). Owner selection is window-scoped: the plugin prefers `session.owner` when it is a pane of the session's host and a block in this window's tabs; otherwise it falls back to the focused pane when it is an agent pane, else the first agent pane that `cx.session:pane(id)` resolves in this window, else any pane of that host (remote-host panes listed by `cx.session:panes()` are skipped — a browser block can only float over a block in this window's tabs).

Stability: auto-open is window-scoped — a session is auto-opened only in the window matching `session.window == cx:window_key()`, falling back to `session.owner` being a qualifying pane of the session's host in this window's tabs when `window` is absent; with neither known it never auto-opens (manual open still works). Sessions without `window`/`owner` are manual-only, so auto-open requires both halves updated (extension stamping `window`/`owner`, plugin matching them). Opening is deduplicated: before opening, the plugin lists this window's browser blocks and focuses an existing block for `/a/<id>/` instead of creating another, with a per-session in-flight guard preventing concurrent opens (poll vs. command), so one session has at most one block per window. Stale-block cleanup runs only when the ready-session set signature changes or after 3 consecutive polls where no host answered, rather than calling `browser {op:"blocks"}` on every 2 s poll.

`cx.browser` opens a Tern browser block anchored to the omp pane that initiated the session; the inline-in-transcript `web` node route is an experiment (see `docs/experiments.md`).
