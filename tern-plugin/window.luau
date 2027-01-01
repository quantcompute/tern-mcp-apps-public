--!strict
-- Tern window half for MCP Apps: finds ready app sessions on the omp
-- app-bridge host(s) and opens their shim URLs in Tern browser blocks.
--
-- Where the sessions come from:
--   * this machine: direct `tern.fetch` of http://127.0.0.1:<port>/apps (the
--     window half fetches from the machine showing the window);
--   * connected remote hosts: `cx.hosts:send(host.id, {op="fetch", ...})` asks
--     this plugin's host half (host.luau) installed on that host to fetch
--     http://127.0.0.1:<port>/apps from there, where omp and its extension
--     run. A remote session opens in a browser block owned by a pane of that
--     host, so the page loads that host's loopback.
--
-- Paths that open a block:
--   * auto:    poll `/apps`; a newly ready session opens over the pane that
--              initiated it (`session.owner`, the omp pane's `TERN_PANE`),
--              falling back to the focused/first agent pane of that host.
--              Auto-open happens only in the Tern window that initiated the
--              session: its omp process stamps `session.window` with the
--              window key (`TERN_WINDOW_KEY`), or, without it, the session's
--              `session.owner` must be the qualifying pane visible in this
--              window. Other windows leave the session for manual open.
--              `tern.kv` `auto_open = false` disables this.
--   * picker:  `MCP Apps: Pick…` lists every ready session (`cx:pick`).
--   * rows:    one palette row per ready session (`MCP Apps: Open <title> (id)`).
--   * manual:  `MCP Apps: Open` / `MCP Apps: Open Beside` (newest ready).
--
-- One block per session per window: opening a session that already has a
-- browser block for `/a/<id>/` focuses that block instead of opening another.
-- Blocks of sessions that are no longer ready are closed when the ready set
-- changes (or after several consecutive polls where no host answered).
--
-- Callback discipline: every fetch / browser / timer / pick / hosts:send
-- callback receives a fresh `cx` that is valid only during that callback.
-- Never reuse a `cx` captured by an earlier command or callback.

local DEFAULT_BASE_URL = "http://127.0.0.1:17337"
local DEFAULT_PORT = 17337
local DEFAULT_WIDTH = 960
local DEFAULT_HEIGHT = 640
local POLL_MS = 2000
local HOST_FETCH_TIMEOUT_MS = 6000

type FetchJsonCb = (value: any, reason: string?, cx: WindowCx?) -> ()
type CollectCb = (entries: { { [string]: any } }, reason: string?, cx: WindowCx?) -> ()

-- Session state, refreshed on every `/apps` snapshot. Reset on plugin reload.
local session_list: { [string]: { [string]: any } } = {}
local session_order: { string } = {}
local registered_rows: { [string]: boolean } = {}
local seen: { [string]: boolean } = {}
-- Baseline per source: 0 is this machine, a number is a host id.
local baseline_done: { [number]: boolean } = {}
local poll_tick: TimerHandle? = nil
local poll_in_flight = false
-- Session ids with an `open_session` call in flight (poll and command racing).
local opening: { [string]: boolean } = {}
-- Signature of the last ready set cleaned up; cleanup runs only on change.
local last_ready_sig: string? = nil
-- Consecutive polls where no host answered, and how many trigger a cleanup.
-- `empty_cleaned` keeps the cleanup to once per outage instead of retrying
-- browser ops on every later poll while no host answers.
local empty_polls = 0
local empty_cleaned = false
local EMPTY_POLLS_TO_CLEAR = 3

local function base_url(): string
	local env = tern.getenv("APPBRIDGE_URL")
	if env ~= nil and env ~= "" then
		return env
	end
	local stored = tern.kv.get("base_url")
	if type(stored) == "string" and stored ~= "" then
		return stored
	end
	return DEFAULT_BASE_URL
end

local function base_port(): number
	local port = string.match(base_url(), "^https?://[^/]+:(%d+)")
	if port ~= nil then
		return tonumber(port) or DEFAULT_PORT
	end
	return DEFAULT_PORT
end

local function auto_open_enabled(): boolean
	return tern.kv.get("auto_open") ~= false
end

local function short_id(id: string): string
	return string.sub(id, 1, 8)
end

local function title_of(session: { [string]: any }): string
	local title = session.title
	if type(title) ~= "string" or title == "" then
		return "MCP App"
	end
	return title
end

local function fetch_json(path: string, cb: FetchJsonCb)
	local url = base_url() .. path
	tern.fetch(url, { timeout_ms = 4000 }, function(res: FetchResult, cx: WindowCx?)
		if res.error ~= nil then
			cb(nil, res.error, cx)
			return
		end
		if res.status ~= 200 then
			cb(nil, "HTTP " .. tostring(res.status), cx)
			return
		end
		local ok, decoded = pcall(function()
			return tern.json.decode(res.body)
		end)
		if not ok then
			cb(nil, "invalid JSON response", cx)
			return
		end
		cb(decoded, nil, cx)
	end)
end

-- Fetches `path` from this machine (directly) and from every connected remote
-- host (through this plugin's host half there). `entries` has one
-- `{ host_id = number?, host_name = string, value = decoded }` per source that
-- answered. The callback's `cx` is the fresh context of the last callback that
-- completed the collection.
local function collect_hosts(cx: WindowCx, path: string, cb: CollectCb)
	local entries: { { [string]: any } } = {}
	local outstanding = 0
	local finished = false
	local first_error: string? = nil

	local function finalize(cx_now: WindowCx?)
		if finished or outstanding > 0 then
			return
		end
		finished = true
		local reason: string? = if #entries == 0 then (first_error or "no host answered") else nil
		cb(entries, reason, cx_now)
	end

	-- This machine: direct fetch (no host half needed locally).
	outstanding += 1
	fetch_json(path, function(value: any, reason: string?, lcx: WindowCx?)
		outstanding -= 1
		if value ~= nil then
			entries[#entries + 1] = { host_id = nil, host_name = "this machine", value = value }
		elseif first_error == nil then
			first_error = reason
		end
		finalize(lcx)
	end)

	-- Connected remote hosts: ask this plugin's host half on each host.
	local port = base_port()
	local listed, hosts = pcall(function()
		return cx.hosts:list()
	end)
	if listed and type(hosts) == "table" then
		for _, host in hosts do
			if host.kind == "remote" and host.state == "connected" then
				outstanding += 1
				local host_id = host.id
				local host_name = if type(host.name) == "string" and host.name ~= "" then host.name else tostring(host_id)
				cx.hosts
					:send(host_id, { op = "fetch", port = port, path = path }, { timeout_ms = HOST_FETCH_TIMEOUT_MS })
					:next(function(answer: any, err: string?, hcx: WindowCx?)
						outstanding -= 1
						local decoded: any = nil
						local why: string? = err
						if why == nil then
							if type(answer) ~= "table" then
								why = "no answer"
							elseif answer.error ~= nil then
								why = tostring(answer.error)
							elseif answer.status == 200 and type(answer.body) == "string" then
								local ok, parsed = pcall(function()
									return tern.json.decode(answer.body)
								end)
								if ok then
									decoded = parsed
								else
									why = "invalid JSON response"
								end
							else
								why = "HTTP " .. tostring(answer.status)
							end
						end
						if decoded ~= nil then
							entries[#entries + 1] = { host_id = host_id, host_name = host_name, value = decoded }
						elseif first_error == nil then
							first_error = why
						end
						finalize(hcx)
					end)
			end
		end
	end

	finalize(nil)
end

-- Pane ids that are blocks in this window's tabs (tiled leaves and floats).
-- `cx.session:pane(id)` and `cx.session:panes()` also cover panes of sessions
-- attached from other hosts that are not shown here; the browser `open` op
-- rejects such an owner ("no block … in this window's tabs").
local function window_panes(cx: WindowCx): { [number]: boolean }
	local ids: { [number]: boolean } = {}
	local listed, tabs = pcall(function()
		return cx.session:tabs()
	end)
	if not listed or type(tabs) ~= "table" then
		return ids
	end
	for _, tab in tabs do
		if type(tab) == "table" and type(tab.id) == "number" then
			local layout = cx.session:layout(tab.id)
			if layout ~= nil then
				local stack: { any } = { layout.root }
				while #stack > 0 do
					local node = table.remove(stack)
					if type(node) == "table" then
						if type(node.pane) == "number" then
							ids[node.pane] = true
						end
						for key, child in pairs(node) do
							if type(child) == "table" and key ~= "pane" then
								stack[#stack + 1] = child
							end
						end
					end
				end
				if type(layout.floats) == "table" then
					for _, float in layout.floats do
						if type(float) == "table" and type(float.pane) == "number" then
							ids[float.pane] = true
						end
					end
				end
			end
		end
	end
	return ids
end

-- Owner pane for the floating browser block. `session._host_id` is nil for a
-- session of this machine; otherwise the pane must belong to that host so the
-- block opens and loads localhost there. `session.owner` (the initiating omp
-- pane's `TERN_PANE`) is preferred when it qualifies. Only panes that are
-- blocks in this window's tabs qualify (the browser op rejects anything else).
local function find_owner(cx: WindowCx, session: { [string]: any }): number?
	local host_id = session._host_id
	local visible = window_panes(cx)
	local focused = cx.session:focused()
	local hosts: { any } = {}
	local listed, listed_hosts = pcall(function()
		return cx.hosts:list()
	end)
	if listed and type(listed_hosts) == "table" then
		hosts = listed_hosts
	end

	local host: any = nil
	for _, candidate in hosts do
		if host_id ~= nil then
			if candidate.id == host_id then
				host = candidate
				break
			end
		elseif candidate.kind == "local" then
			host = candidate
		end
	end

	local candidates: { number } = {}
	local seen_ids: { [number]: boolean } = {}
	local function add(id: any)
		if type(id) == "number" and visible[id] and not seen_ids[id] then
			seen_ids[id] = true
			candidates[#candidates + 1] = id
		end
	end
	if host ~= nil and type(host.panes) == "table" then
		for _, id in host.panes do
			add(id)
		end
	end
	if #candidates == 0 then
		-- Older Tern without host.panes: fall back to this window's panes.
		for _, pane in cx.session:panes() do
			if pane.kind == "agent" then
				add(pane.pane)
			end
		end
	end

	local preferred = session.owner
	if type(preferred) == "number" and seen_ids[preferred] then
		return preferred
	end

	if focused ~= nil and seen_ids[focused] then
		local pane = cx.session:pane(focused)
		if pane ~= nil and pane.kind == "agent" then
			return focused
		end
	end
	local first_any: number? = nil
	for _, id in candidates do
		local pane = cx.session:pane(id)
		if pane ~= nil then
			if pane.kind == "agent" then
				return id
			end
			if first_any == nil then
				first_any = id
			end
		end
	end
	return first_any
end

-- This window's key, as `tern … --window KEY` takes it (`""` for the first
-- window). nil on an older Tern without `cx:window_key`.
local function current_window_key(cx: WindowCx): string?
	local ok, key = pcall(function()
		return cx:window_key()
	end)
	if ok and type(key) == "string" then
		return key
	end
	return nil
end

-- True only in the Tern window that initiated `session`: its omp process
-- stamped `session.window` with the window key (`TERN_WINDOW_KEY`), or, when
-- that is absent (older omp, or a Tern without `window_key()`),
-- `session.owner` is the qualifying pane of the session's host visible here.
-- Every other window leaves the session for manual open; a session with
-- neither is manual-open only.
local function auto_open_here(cx: WindowCx, session: { [string]: any }): boolean
	if type(session.window) == "string" then
		local key = current_window_key(cx)
		if key ~= nil then
			return key == session.window
		end
	end
	local owner = session.owner
	if owner ~= nil then
		return find_owner(cx, session) == owner
	end
	return false
end

-- Focus a browser block; focus is best-effort and never fails an open.
local function focus_block(cx: WindowCx, block: number)
	local focused, focus_err = pcall(function()
		cx.layout:focus(block)
	end)
	if not focused then
		tern.log.warn("MCP Apps: focus block failed", tostring(focus_err))
	end
end

local function sessions_of(value: any): { { [string]: any } }
	local out: { { [string]: any } } = {}
	if type(value) ~= "table" or type(value.sessions) ~= "table" then
		return out
	end
	for _, session in ipairs(value.sessions) do
		if type(session) == "table" and type(session.id) == "string" then
			out[#out + 1] = session
		end
	end
	return out
end

local function ready_of(sessions: { { [string]: any } }): { { [string]: any } }
	local out: { { [string]: any } } = {}
	for _, session in sessions do
		if session.status == "ready" and type(session.url) == "string" then
			out[#out + 1] = session
		end
	end
	return out
end

-- Merge every host's sessions into one oldest->newest list, tagging each
-- session with the host it came from (`_host_id`, `_host_name`).
local function merge_sessions(entries: { { [string]: any } }): { { [string]: any } }
	local merged: { { [string]: any } } = {}
	for _, entry in entries do
		for _, session in sessions_of(entry.value) do
			session._host_id = entry.host_id
			session._host_name = entry.host_name
			merged[#merged + 1] = session
		end
	end
	return merged
end

local function record_sessions(sessions: { { [string]: any } })
	local next_list: { [string]: { [string]: any } } = {}
	local next_order: { string } = {}
	for _, session in sessions do
		if type(session.id) == "string" then
			next_list[session.id] = session
			next_order[#next_order + 1] = session.id
		end
	end
	session_list = next_list
	session_order = next_order
end

-- Ready sessions from the last snapshot, newest first.
local function ready_newest_first(): { { [string]: any } }
	local out: { { [string]: any } } = {}
	for i = #session_order, 1, -1 do
		local session = session_list[session_order[i]]
		if session ~= nil and session.status == "ready" and type(session.url) == "string" then
			out[#out + 1] = session
		end
	end
	return out
end

local function host_tag(session: { [string]: any }): string
	if session._host_id == nil then
		return ""
	end
	return tostring(session._host_name or "remote") .. " · "
end

-- Open one session in a browser block, at most one block per session per
-- window: a block already showing `/a/<id>/` is focused instead of opening
-- another. The block floats over the pane that initiated the session —
-- `session.owner`, the omp pane's `TERN_PANE` — falling back to the
-- focused/first agent pane of that host, or docks beside the focused pane when
-- `beside` is true; the block is focused so the page gets keyboard/pointer
-- without a click. `quiet` (auto-open) suppresses toasts; failures still log.
-- `opening` folds a duplicate open that races an in-flight one into that open.
local function open_session(cx: WindowCx, session: { [string]: any }, beside: boolean, quiet: boolean?)
	local id: string = if type(session.id) == "string" then session.id else ""
	if id ~= "" and opening[id] then
		return
	end
	if id ~= "" then
		opening[id] = true
	end
	local function finish()
		if id ~= "" then
			opening[id] = nil
		end
	end
	local owner = find_owner(cx, session)
	if session._host_id ~= nil and owner == nil then
		tern.log.warn("MCP Apps: no pane of that host in this window", tostring(session._host_id), tostring(session.url))
		finish()
		if not quiet then
			cx:toast("error", "Could not open MCP App", "no pane of " .. tostring(session._host_name or "that host") .. " in this window")
		end
		return
	end
	local title = title_of(session)
	local needle = "/a/" .. id .. "/"
	cx.browser:call({ op = "blocks" }):next(function(result: BrowserResult?, err: string?, bcx: WindowCx?)
		if bcx == nil then
			tern.log.warn("MCP Apps: no window context in browser callback")
			finish()
			return
		end
		if err ~= nil or result == nil then
			tern.log.warn("MCP Apps: browser blocks failed", tostring(err))
			finish()
			if not quiet then
				bcx:toast("error", "Could not open MCP App", err or "no result")
			end
			return
		end
		local failure = result.error
		if failure ~= nil then
			tern.log.warn("MCP Apps: browser blocks failed", tostring(failure.kind), tostring(failure.message))
			finish()
			if not quiet then
				bcx:toast("error", "Could not open MCP App", failure.message)
			end
			return
		end
		local ok = result.ok
		local blocks = if type(ok) == "table" and type(ok.blocks) == "table" then ok.blocks else nil
		if blocks ~= nil and id ~= "" then
			for _, block in blocks do
				local url = block.url
				if type(url) == "string" and string.find(url, needle, 1, true) ~= nil and type(block.block) == "number" then
					focus_block(bcx, block.block)
					finish()
					if not quiet then
						bcx:toast("info", "MCP App is already open", title)
					end
					return
				end
			end
		end
		local op: { [string]: any } = { op = "open", url = session.url }
		if owner ~= nil then
			op.owner = owner
		end
		if beside then
			op.how = "beside"
		else
			op.corner = "br"
			op.width = DEFAULT_WIDTH
			op.height = DEFAULT_HEIGHT
		end
		local asked = string.format("url=%s owner=%s beside=%s", tostring(session.url), tostring(owner), tostring(beside))
		bcx.browser:call(op):next(function(open_result: BrowserResult?, open_err: string?, ocx: WindowCx?)
			finish()
			if ocx == nil then
				tern.log.warn("MCP Apps: no window context in browser callback")
				return
			end
			if open_err ~= nil or open_result == nil then
				tern.log.warn("MCP Apps: browser open failed", asked, tostring(open_err))
				if not quiet then
					ocx:toast("error", "Could not open MCP App", open_err or "no result")
				end
				return
			end
			local open_failure = open_result.error
			if open_failure ~= nil then
				tern.log.warn("MCP Apps: browser open error", asked, tostring(open_failure.kind), tostring(open_failure.message))
				if not quiet then
					ocx:toast("error", "Could not open MCP App", open_failure.message)
				end
				return
			end
			local open_ok = open_result.ok
			local block = if type(open_ok) == "table" then open_ok.block else nil
			if type(block) == "number" then
				focus_block(ocx, block)
			end
			if not quiet then
				ocx:toast("success", "Opened " .. title, session.url)
			end
		end)
	end)
end

-- One palette row per ready session (`MCP Apps: Open <title> (<short id>)`).
-- Registered once per session id; `available` hides a row once the session
-- leaves `/apps`, so closed sessions disappear from the palette.
local function register_session_rows(ready: { { [string]: any } })
	for _, session in ready do
		local id = session.id
		if not registered_rows[id] then
			registered_rows[id] = true
			local action_id = "session-" .. id
			local label = "MCP Apps: Open " .. host_tag(session) .. title_of(session) .. " (" .. short_id(id) .. ")"
			tern.command({
				id = action_id,
				title = label,
				icon = "sparkle",
				group = "MCP Apps",
				available = function(_cx: WindowCx): boolean
					local current = session_list[id]
					return current ~= nil and current.status == "ready"
				end,
				run = function(cx: WindowCx)
					local current = session_list[id]
					if current ~= nil and current.status == "ready" then
						open_session(cx, current, false)
					else
						cx:toast("info", "MCP App session is gone", short_id(id))
					end
				end,
			})
		end
	end
end

local function token_of(session: { [string]: any }): string?
	local url = session.url
	if type(url) ~= "string" then
		return nil
	end
	return string.match(url, "token=([0-9a-fA-F]+)")
end

-- Close every browser block showing this session (in this window, any host).
local function close_blocks_for(cx: WindowCx, session_id: string)
	cx.browser:call({ op = "blocks" }):next(function(result: BrowserResult?, err: string?, bcx: WindowCx?)
		if bcx == nil or err ~= nil or result == nil or result.error ~= nil then
			return
		end
		local ok = result.ok
		local blocks = if type(ok) == "table" and type(ok.blocks) == "table" then ok.blocks else nil
		if blocks == nil then
			return
		end
		local needle = "/a/" .. session_id .. "/"
		for _, block in blocks do
			local url = block.url
			if type(url) == "string" and string.find(url, needle, 1, true) ~= nil and type(block.block) == "number" then
				bcx.browser:call({ op = "close", block = block.block })
			end
		end
	end)
end

-- Ends a session on its host: local extension directly via
-- POST /a/<id>/close?token=…, or a remote host's host half (`op = "close"`).
local function close_session_on_host(
	cx: WindowCx,
	session: { [string]: any },
	cb: (ok: boolean, reason: string?, cx: WindowCx?) -> ()
)
	local id = session.id
	local token = token_of(session)
	if type(id) ~= "string" or token == nil then
		cb(false, "session has no id or token", cx)
		return
	end
	if session._host_id == nil then
		local url = "http://127.0.0.1:" .. tostring(base_port()) .. "/a/" .. id .. "/close?token=" .. token
		tern.fetch(url, { method = "POST", timeout_ms = 4000 }, function(res: FetchResult, fcx: WindowCx?)
			if res.error ~= nil then
				cb(false, res.error, fcx)
			elseif res.status ~= 200 then
				cb(false, "HTTP " .. tostring(res.status), fcx)
			else
				cb(true, nil, fcx)
			end
		end)
		return
	end
	cx.hosts
		:send(session._host_id, { op = "close", port = base_port(), id = id, token = token }, { timeout_ms = HOST_FETCH_TIMEOUT_MS })
		:next(function(answer: any, err: string?, hcx: WindowCx?)
			if err ~= nil then
				cb(false, err, hcx)
				return
			end
			if type(answer) ~= "table" then
				cb(false, "no answer", hcx)
				return
			end
			if answer.error ~= nil then
				cb(false, tostring(answer.error), hcx)
				return
			end
			if answer.status ~= 200 then
				cb(false, "HTTP " .. tostring(answer.status), hcx)
				return
			end
			cb(true, nil, hcx)
		end)
end

local function close_session_and_blocks(cx: WindowCx, session: { [string]: any })
	local id = session.id
	local title = title_of(session)
	close_session_on_host(cx, session, function(ok: boolean, reason: string?, fcx: WindowCx?)
		if fcx == nil then
			tern.log.warn("MCP Apps: no window context in close callback")
			return
		end
		if not ok then
			tern.log.warn("MCP Apps: close session failed", id, tostring(reason))
			fcx:toast("error", "Could not close " .. title, reason or "unknown error")
			return
		end
		fcx:toast("success", "Closed " .. title, short_id(id))
		close_blocks_for(fcx, id)
	end)
end

local function close_all_sessions(cx: WindowCx)
	local ready = ready_newest_first()
	if #ready == 0 then
		cx:toast("info", "No ready MCP App session", "")
		return
	end
	local remaining = #ready
	local closed = 0
	local failed = 0
	for _, session in ready do
		close_session_on_host(cx, session, function(ok: boolean, reason: string?, fcx: WindowCx?)
			remaining -= 1
			if ok then
				closed += 1
				if fcx ~= nil then
					close_blocks_for(fcx, session.id)
				end
			else
				failed += 1
				tern.log.warn("MCP Apps: close session failed", session.id, tostring(reason))
			end
			if remaining == 0 and fcx ~= nil then
				fcx:toast(
					if failed == 0 then "success" else "warning",
					"Closed " .. tostring(closed) .. " MCP App " .. (if closed == 1 then "session" else "sessions"),
					if failed > 0 then tostring(failed) .. " failed" else ""
				)
			end
		end)
	end
end

-- Refresh the session snapshot: collect every host's `/apps` and store it.
local function refresh_sessions(cx: WindowCx, cb: CollectCb)
	collect_hosts(cx, "/apps", function(entries, reason, fcx)
		if #entries > 0 then
			local merged = merge_sessions(entries)
			record_sessions(merged)
			register_session_rows(ready_of(merged))
		end
		cb(entries, reason, fcx)
	end)
end

local function open_app(cx: WindowCx, beside: boolean)
	refresh_sessions(cx, function(entries, reason, fcx)
		if fcx == nil then
			tern.log.warn("MCP Apps: no window context in fetch callback")
			return
		end
		if #entries == 0 then
			fcx:toast("error", "Could not read MCP Apps", reason or "no host answered")
			return
		end
		local ready = ready_of(merge_sessions(entries))
		if #ready == 0 then
			fcx:toast("info", "No ready MCP App session", "Start an MCP App from omp, then try again")
			return
		end
		open_session(fcx, ready[#ready], beside)
	end)
end

local function show_pick(cx: WindowCx, ready: { { [string]: any } }, mode: "open" | "close")
	if #ready == 0 then
		cx:toast("info", "No ready MCP App session", "Start an MCP App from omp, then try again")
		return
	end
	local items: { { [string]: any } } = {}
	for _, session in ready do
		items[#items + 1] = {
			label = host_tag(session) .. title_of(session),
			detail = short_id(session.id) .. " · " .. tostring(session.tool or ""),
			group = "MCP Apps",
			icon = "sparkle",
			id = session.id,
		}
	end
	local placeholder = if mode == "close" then "Close an MCP App session…" else "Pick an MCP App session…"
	cx:pick({ items = items, placeholder = placeholder, icon = "sparkle", action = mode }):next(function(item: any, _err: string?, pcx: WindowCx?)
		if pcx == nil then
			tern.log.warn("MCP Apps: no window context in pick callback")
			return
		end
		if type(item) ~= "table" or type(item.id) ~= "string" then
			return -- dismissed
		end
		local current = session_list[item.id]
		if current == nil or current.status ~= "ready" then
			pcx:toast("info", "MCP App session is gone", short_id(item.id))
			return
		end
		if mode == "close" then
			close_session_and_blocks(pcx, current)
		else
			open_session(pcx, current, false)
		end
	end)
end

local function open_pick(cx: WindowCx, mode: "open" | "close")
	local ready = ready_newest_first()
	if #ready > 0 then
		show_pick(cx, ready, mode)
		return
	end
	refresh_sessions(cx, function(entries, reason, fcx)
		if fcx == nil then
			tern.log.warn("MCP Apps: no window context in fetch callback")
			return
		end
		if #entries == 0 then
			fcx:toast("error", "Could not read MCP Apps", reason or "no host answered")
			return
		end
		local fresh = ready_of(merge_sessions(entries))
		local newest_first: { { [string]: any } } = {}
		for i = #fresh, 1, -1 do
			newest_first[#newest_first + 1] = fresh[i]
		end
		show_pick(fcx, newest_first, mode)
	end)
end

-- Stable signature of the ready set (sorted "<host_id>:<id>"; local sessions
-- use host 0), so stale-block cleanup runs only when the set changes.
local function ready_signature(ready_list: { { [string]: any } }): string
	local parts: { string } = {}
	for _, session in ready_list do
		local host_key = if session._host_id ~= nil then tostring(session._host_id) else "0"
		parts[#parts + 1] = host_key .. ":" .. tostring(session.id)
	end
	table.sort(parts)
	return table.concat(parts, ",")
end

-- Close browser blocks showing app sessions that are no longer ready (closed
-- by `/appbridge close`, `Close…`, or gone with a host restart).
local function close_stale_blocks(cx: WindowCx, ready_list: { { [string]: any } })
	local current_ready: { [string]: boolean } = {}
	for _, session in ready_list do
		current_ready[session.id] = true
	end
	cx.browser:call({ op = "blocks" }):next(function(result: BrowserResult?, err: string?, bcx: WindowCx?)
		if bcx == nil or err ~= nil or result == nil or result.error ~= nil then
			return
		end
		local ok = result.ok
		local blocks = if type(ok) == "table" and type(ok.blocks) == "table" then ok.blocks else nil
		if blocks == nil then
			return
		end
		for _, block in blocks do
			local url = block.url
			if type(url) == "string" and type(block.block) == "number" then
				local session_id = string.match(url, "/a/([0-9a-fA-F]+)/")
				if session_id ~= nil and not current_ready[session_id] then
					bcx.browser:call({ op = "close", block = block.block })
				end
			end
		end
	end)
end

-- Poll `/apps`; open the newest ready session that was not in the previous
-- snapshot, only in the window that initiated it (`auto_open_here`: its
-- `session.window` key, or `session.owner` when `window` is absent). A source's
-- first successful snapshot is only its baseline (so sessions that already
-- existed, or a host that just connected, are not opened). Blocks of sessions
-- that became closed (or vanished) are closed when the ready set changes, or
-- after a few consecutive empty polls (a dead extension/omp) — never on every
-- poll.
local function poll_once(cx: WindowCx)
	if poll_in_flight then
		return
	end
	poll_in_flight = true
	collect_hosts(cx, "/apps", function(entries, _reason, fcx)
		poll_in_flight = false
		if fcx == nil then
			return
		end
		if #entries == 0 then
			empty_polls += 1
			if empty_polls >= EMPTY_POLLS_TO_CLEAR and not empty_cleaned then
				empty_polls = 0
				empty_cleaned = true
				last_ready_sig = ""
				close_stale_blocks(fcx, {})
			end
			return
		end
		empty_polls = 0
		empty_cleaned = false
		local merged = merge_sessions(entries)
		record_sessions(merged)
		local ready_list = ready_of(merged)
		register_session_rows(ready_list)
		local signature = ready_signature(ready_list)
		if signature ~= last_ready_sig then
			last_ready_sig = signature
			close_stale_blocks(fcx, ready_list)
		end
		local fresh: { [string]: any }? = nil
		for _, entry in entries do
			local key: number = if entry.host_id ~= nil then entry.host_id else 0
			local entry_ready = ready_of(sessions_of(entry.value))
			if not baseline_done[key] then
				baseline_done[key] = true
				for _, session in entry_ready do
					seen[session.id] = true
				end
			else
				for _, session in entry_ready do
					if not seen[session.id] then
						seen[session.id] = true
						fresh = session
					end
				end
			end
		end
		if fresh ~= nil and auto_open_enabled() then
			if auto_open_here(fcx, fresh) then
				open_session(fcx, fresh, false, true)
			end
		end
	end)
end

-- One timer per plugin; restarted by the callback, cancelled on unload.
local function schedule_poll()
	if poll_tick ~= nil then
		return
	end
	poll_tick = tern.timer(POLL_MS, function(cx: WindowCx?)
		poll_tick = nil
		if cx ~= nil then
			poll_once(cx)
		end
		schedule_poll()
	end)
end

-- A plugin reload need not emit window_start, so commands also make sure the
-- poller runs.
local function ensure_polling(cx: WindowCx)
	if poll_tick == nil then
		schedule_poll()
		poll_once(cx)
	end
end

tern.on("window_start", function(cx: WindowCx)
	schedule_poll()
	poll_once(cx)
end)

tern.on("unload", function()
	if poll_tick ~= nil then
		poll_tick:cancel()
		poll_tick = nil
	end
end)

-- A plugin reload does not emit window_start on an existing window; starting
-- the timer at load (and in commands as a fallback) keeps auto-open alive.
schedule_poll()

tern.command({
	id = "open",
	title = "MCP Apps: Open",
	icon = "sparkle",
	group = "MCP Apps",
	run = function(cx: WindowCx)
		ensure_polling(cx)
		open_app(cx, false)
	end,
})

tern.command({
	id = "open-beside",
	title = "MCP Apps: Open Beside",
	icon = "sparkle",
	group = "MCP Apps",
	run = function(cx: WindowCx)
		ensure_polling(cx)
		open_app(cx, true)
	end,
})

tern.command({
	id = "pick",
	title = "MCP Apps: Pick…",
	icon = "sparkle",
	group = "MCP Apps",
	run = function(cx: WindowCx)
		ensure_polling(cx)
		open_pick(cx, "open")
	end,
})

tern.command({
	id = "close",
	title = "MCP Apps: Close…",
	icon = "sparkle",
	group = "MCP Apps",
	run = function(cx: WindowCx)
		ensure_polling(cx)
		open_pick(cx, "close")
	end,
})

tern.command({
	id = "close-all",
	title = "MCP Apps: Close All",
	icon = "sparkle",
	group = "MCP Apps",
	run = function(cx: WindowCx)
		ensure_polling(cx)
		close_all_sessions(cx)
	end,
})

tern.command({
	id = "status",
	title = "MCP Apps: Status",
	icon = "sparkle",
	group = "MCP Apps",
	run = function(cx: WindowCx)
		ensure_polling(cx)
		local url = base_url()
		collect_hosts(cx, "/health", function(entries, reason, fcx)
			if fcx == nil then
				tern.log.warn("MCP Apps: no window context in status callback")
				return
			end
			if #entries == 0 then
				fcx:toast("error", "MCP Apps host unreachable", url .. ": " .. (reason or "no host answered"))
				return
			end
			local lines: { string } = {}
			local all_ok = true
			for _, entry in entries do
				local value = entry.value
				if type(value) == "table" and value.ok == true then
					local name = if type(value.name) == "string" and value.name ~= "" then value.name else "appbridge"
					local sessions = if type(value.sessions) == "number" then value.sessions else 0
					lines[#lines + 1] = entry.host_name .. ": " .. name .. ", " .. tostring(sessions) .. " sessions"
				else
					all_ok = false
					lines[#lines + 1] = entry.host_name .. ": unhealthy"
				end
			end
			fcx:toast(if all_ok then "success" else "warning", "MCP Apps hosts", table.concat(lines, " · "))
		end)
	end,
})
