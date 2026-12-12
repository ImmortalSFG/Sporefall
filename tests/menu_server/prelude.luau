-- Mocked Roblox for MenuServer (tests/menu_server: tools/make_menu_test.py joins these with MenuServer.luau)
local realRequire = require
local Config = realRequire("../src/shared/Config")
local Lobby = realRequire("../src/shared/Lobby")

local passed, failed = 0, 0
local function check(name, ok, detail)
	if ok then passed += 1; print("PASS " .. name) else failed += 1; print("FAIL " .. name .. (if detail then ": " .. tostring(detail) else "")) end
end

local function signal()
	local s = { fns = {} }
	function s:Connect(f) table.insert(self.fns, f); return { Disconnect = function() end } end
	function s:Fire(...) for _, f in self.fns do f(...) end end
	return s
end

-- virtual clock + scheduler
local now = 1000
local sched = {}
local fakeTask = {}
function fakeTask.spawn(f, ...)
	local co = coroutine.create(f)
	local ok, err = coroutine.resume(co, ...)
	if not ok then error(err) end
	return co
end
function fakeTask.wait(t)
	local co = coroutine.running()
	table.insert(sched, { co = co, at = now + (t or 0) })
	return coroutine.yield()
end
function fakeTask.delay(t, f) table.insert(sched, { co = coroutine.create(f), at = now + t }) end
local function advance(dt)
	local target = now + dt
	while true do
		local best, bi = nil, nil
		for i, e in sched do
			if e.at <= target and (not best or e.at < best.at) then best, bi = e, i end
		end
		if not best then break end
		table.remove(sched, bi)
		now = math.max(now, best.at)
		local ok, err = coroutine.resume(best.co)
		if not ok then error(err) end
	end
	now = target
end
local fakeOs = { clock = function() return now end, time = function() return math.floor(now) end }

local function makeWorld(opts)
	local Players = { list = {}, PlayerAdded = signal(), PlayerRemoving = signal() }
	function Players:GetPlayers() return table.clone(self.list) end
	function Players:GetPlayerByUserId(u) for _, p in self.list do if p.UserId == u then return p end end return nil end
	local fired = {}
	local function remote()
		local r = { OnServerEvent = signal() }
		function r:FireClient(p, s) fired[p.UserId] = s end
		return r
	end
	local services = opts.services or {}
	local base = {
		Players = Players,
		RunService = { IsStudio = function() return opts.studio end },
		HttpService = { n = 0, GenerateGUID = function(self) self.n += 1; return "guid-" .. self.n .. "-xxxxxxxx" end },
		ReplicatedStorage = { WaitForChild = function(_, n) return { WaitForChild = function(_, m) return m end } end },
	}
	for k, v in base do services[k] = services[k] or v end
	services.Players = Players
	services.RunService = base.RunService
	local game = {
		PrivateServerId = opts.psid or "",
		PrivateServerOwnerId = opts.owner or 0,
		PlaceId = opts.placeId or 0,
		JobId = "job-1",
	}
	function game:GetService(n)
		local s = services[n]
		if not s then error("no service " .. n) end
		return s
	end
	local function fakeRequire(x)
		if x == "Config" then return Config elseif x == "Lobby" then return Lobby end
		error("unexpected require " .. tostring(x))
	end
	local made = {}
	local Instance = { new = function(cls)
		if cls == "RemoteEvent" then local r = remote(); table.insert(made, r); return r end
		if cls == "TeleportOptions" then
			local o = {}
			function o:SetTeleportData(d) self.data = d end
			return o
		end
		return {}
	end }
	local function join(uid, name, td)
		local p = { UserId = uid, Name = name, Parent = Players }
		function p:GetJoinData() return { TeleportData = td } end
		table.insert(Players.list, p)
		Players.PlayerAdded:Fire(p)
		return p
	end
	local function leave(p)
		Players.PlayerRemoving:Fire(p)
		table.remove(Players.list, table.find(Players.list, p))
		p.Parent = nil
	end
	local function send(p, op, a) made[1].OnServerEvent:Fire(p, op, a) end
	return { game = game, require = fakeRequire, Instance = Instance, Players = Players, fired = fired, join = join, leave = leave, send = send }
end

-- Shared cloud services for several hubs: MemoryStore sorted maps, MessagingService, TeleportService
local function makeCloud()
	local maps = {}
	local function sortedMap(name)
		if maps[name] then return maps[name] end
		local m = { data = {} }
		function m:SetAsync(k, v, exp) self.data[k] = { v = v, exp = now + exp } return true end
		function m:GetAsync(k) local e = self.data[k]; if e and e.exp > now then return e.v end return nil end
		function m:RemoveAsync(k) self.data[k] = nil end
		function m:UpdateAsync(k, f, exp)
			local nv = f(self:GetAsync(k))
			if nv == nil then return nil end
			self.data[k] = { v = nv, exp = now + exp }
			return nv
		end
		function m:GetRangeAsync(dir, count)
			local out = {}
			for k, e in self.data do if e.exp > now then table.insert(out, { key = k, value = e.v }) end end
			table.sort(out, function(a, b) return a.key < b.key end)
			return out
		end
		maps[name] = m
		return m
	end
	local subs = {}
	local teleports = {}
	local cloud = { maps = maps, teleports = teleports }
	cloud.MemoryStoreService = { GetSortedMap = function(_, n) return sortedMap(n) end }
	cloud.MessagingService = {
		SubscribeAsync = function(_, topic, f) table.insert(subs, f) end,
		PublishAsync = function(_, topic, data) for _, f in subs do f({ Data = data }) end end,
	}
	cloud.TeleportService = {
		TeleportInitFailed = signal(),
		TeleportAsync = function(_, placeId, players, opts)
			table.insert(teleports, { placeId = placeId, players = players, id = opts and opts.ReservedServerId, data = opts and opts.data })
		end,
	}
	return cloud
end
