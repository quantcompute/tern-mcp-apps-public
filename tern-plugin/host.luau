--!strict
-- Tern host half for MCP Apps.
--
-- The omp extension binds its app-bridge host on 127.0.0.1:<port> on the
-- machine where omp runs. A Tern window half fetches from the machine showing
-- the window, so on a Tern remote host it cannot reach the extension; this
-- host half runs in the remote host's daemon and fetches the loopback there on
-- the window half's behalf (`cx.hosts:send`, see window.luau).
--
-- Install the plugin on the remote host too (`tern plugin install` in a pane
-- on that host); the window half stays on the machine showing the window.
-- Only `/apps` and `/health` are fetchable, and only from loopback.

local DEFAULT_PORT = 17337
local MAX_BODY = 4 * 1024 * 1024
local ALLOWED_PATHS = { ["/apps"] = true, ["/health"] = true }
local HEX = "^%x+$"

local function allowed_path(path: any): boolean
	return type(path) == "string" and ALLOWED_PATHS[path] == true
end

local function allowed_port(port: any): number
	if type(port) == "number" and port >= 1 and port <= 65535 and port == math.floor(port) then
		return port
	end
	return DEFAULT_PORT
end

tern.on("message", function(ev, _cx)
	local data = ev.data
	if type(data) ~= "table" then
		return { error = "bad request" }
	end
	if data.op ~= "fetch" then
		return { error = "unknown op" }
	end
	if not allowed_path(data.path) then
		return { error = "path not allowed" }
	end
	local url = "http://127.0.0.1:" .. tostring(allowed_port(data.port)) .. data.path
	tern.fetch(url, { timeout_ms = 4000 }, function(res: FetchResult, _fcx)
		ev:reply({
			status = res.status,
			error = res.error,
			body = if type(res.body) == "string" and #res.body <= MAX_BODY then res.body else "",
		})
	end)
	return nil
end)

-- Ends a ready session on the extension that runs on this machine:
-- POST /a/<id>/close?token=<token>. The window half passes the id and token
-- from the session URL it read from `/apps`; both must be plain hex.
tern.on("message", function(ev, _cx)
	local data = ev.data
	if type(data) ~= "table" or data.op ~= "close" then
		return nil
	end
	if type(data.id) ~= "string" or string.match(data.id, HEX) == nil or type(data.token) ~= "string" or string.match(data.token, HEX) == nil then
		return { error = "bad session id or token" }
	end
	local url = "http://127.0.0.1:"
		.. tostring(allowed_port(data.port))
		.. "/a/"
		.. data.id
		.. "/close?token="
		.. data.token
	tern.fetch(url, { method = "POST", timeout_ms = 4000 }, function(res: FetchResult, _fcx)
		ev:reply({
			status = res.status,
			error = res.error,
			body = if type(res.body) == "string" and #res.body <= MAX_BODY then res.body else "",
		})
	end)
	return nil
end)
