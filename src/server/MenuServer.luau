--!strict
-- Phase 7: main menu, parties and matchmaking, server side.
-- Rules (settings, parties, packing the queue) live in src/shared/Lobby.luau.
--
-- Every server has one role, picked at start:
--   "hub"    a public server of the published game. Players sit in the main
--            menu. Single player reserves a server of this same place and
--            teleports the player (and their party) there. Multiplayer puts
--            the party in a queue shared by every hub (MemoryStoreService);
--            whichever hub holds the matchmaking lock packs parties into
--            matches (Lobby.formMatches), reserves a server and tells every
--            hub (MessagingService) whom to teleport there.
--   "match"  a reserved server made by a hub. Reads its settings
--            (MemoryStore, keyed by PrivateServerId; teleport data as a
--            fallback) and plays rounds with them. Empty player slots become
--            stand-in bots when play starts. The MENU button teleports a
--            player back to a hub.
--   "local"  Studio and private (VIP) servers: no teleports. The menu shows
--            while no match runs; Single player starts the match right here
--            and Multiplayer runs the queue inside this server (bots fill
--            after Config.Lobby.StudioFillSeconds). Everyone in the server
--            plays in that match.
--
-- Menu remote (RemoteEvent in SporefallNet):
--   client -> server ("solo", settings) | ("queue") | ("cancel")
--                    | ("invite", userId) | ("accept", leaderUserId)
--                    | ("decline", leaderUserId) | ("leave") | ("kick", userId)
--                    | ("menu")  back to the main menu
--   server -> client  state table, see stateFor()

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local HttpService = game:GetService("HttpService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local Lobby = require(Shared:WaitForChild("Lobby"))

local CFG: any = Config
local L: any = CFG.Lobby or {}

local MenuServer = {}

type Context = {
	net: Folder,
	getPhase: () -> string,
	hostPlayer: () -> Player?,
	-- Start a match in this server with these settings (local role, or the
	-- match role once its settings are known).
	startMatch: (Lobby.Settings) -> (),
	-- Drop the running match; the server goes back to waiting (local role).
	abandon: () -> (),
	notice: (Player, string, string) -> (),
}

local ctx: Context = nil :: any
local role = "local"
local current: Lobby.Settings? = nil -- settings of the match in this server
local settingsReady = false
local parties = Lobby.newParties(Config)
local remote: RemoteEvent = nil :: any
local busy: { [number]: string } = {} -- userId -> "teleporting" while a teleport is under way
local dirty = true

-- Queue (this server's parties): leader userId -> entry
type Queued = { key: string, at: number, users: { number } }
local queued: { [number]: Queued } = {}
local lastRange: { any } = {} -- the shared queue as last read (hub)
local handled: { [string]: boolean } = {} -- match codes already acted on

----------------------------------------------------------------------------
-- Services (pcall-wrapped: unpublished places have none of them)

local function service(name: string): any
	local ok, s = pcall(function()
		return game:GetService(name :: any)
	end)
	return if ok then s else nil
end
local TeleportService = service("TeleportService")
local MemoryStoreService = service("MemoryStoreService")
local MessagingService = service("MessagingService")

local function sortedMap(name: string): any
	if not MemoryStoreService then
		return nil
	end
	local ok, m = pcall(function()
		return MemoryStoreService:GetSortedMap(name)
	end)
	return if ok then m else nil
end
local queueMap = sortedMap("SporefallQueue")
local lockMap = sortedMap("SporefallMatchmaker")
local settingsMap = sortedMap("SporefallMatchSettings")

local TOPIC = "SporefallMatch"

----------------------------------------------------------------------------
-- Role

local function pickRole(): string
	if RunService:IsStudio() then
		return "local"
	end
	if game.PrivateServerId ~= "" then
		if game.PrivateServerOwnerId == 0 then
			return "match" -- reserved by a hub
		end
		return "local" -- a VIP server: friends play together here
	end
	return "hub"
end

function MenuServer.role(): string
	return role
end

-- May the match flow leave "waiting" on its own? Only in match servers once
-- their settings are known; elsewhere the menu starts matches.
function MenuServer.autoStart(): boolean
	return role == "match" and settingsReady
end

-- The settings for the next match (nil: Config defaults).
function MenuServer.current(): Lobby.Settings?
	return current
end

-- How many stand-in bots to add when play starts.
function MenuServer.standIns(humansPresent: number): number
	if not current then
		return 0
	end
	return Lobby.standInCount(current, humansPresent)
end

----------------------------------------------------------------------------
-- State for one client

local function nameOf(userId: number): string
	local plr = Players:GetPlayerByUserId(userId)
	return if plr then plr.Name else ("#" .. userId)
end

local function menuOpen(): boolean
	if role == "hub" then
		return true
	elseif role == "match" then
		return false
	end
	return ctx.getPhase() == "waiting"
end

local function fillSeconds(): number
	return if role == "hub" then (L.FillSeconds or 45) else (L.StudioFillSeconds or L.FillSeconds or 45)
end

local function cfgForQueue(): any
	-- Lobby.formMatches reads Config.Lobby.FillSeconds; local servers use the Studio value
	local c = table.clone(CFG)
	c.Lobby = table.clone(L)
	c.Lobby.FillSeconds = fillSeconds()
	return c
end

-- The shared queue as Lobby entries.
local function entriesNow(): { Lobby.Entry }
	local out: { Lobby.Entry } = {}
	if role == "hub" then
		for _, item in lastRange do
			local v = item.value
			if type(v) == "table" and type(v.size) == "number" and type(v.at) == "number" then
				table.insert(out, { key = item.key, size = v.size, at = v.at })
			end
		end
		-- our own parties, in case the last read is older than their entry
		for _, q in queued do
			local seen = false
			for _, e in out do
				if e.key == q.key then
					seen = true
				end
			end
			if not seen then
				table.insert(out, { key = q.key, size = #q.users, at = q.at })
			end
		end
	else
		for _, q in queued do
			table.insert(out, { key = q.key, size = #q.users, at = q.at })
		end
	end
	return out
end

local function stateFor(plr: Player): any
	local uid = plr.UserId
	local leader, members = Lobby.partyOf(parties, uid)
	local party = {}
	for _, u in members do
		table.insert(party, { id = u, name = nameOf(u) })
	end
	local invites = {}
	for _, from in Lobby.invitesFor(parties, uid, os.time()) do
		table.insert(invites, { leader = from, name = nameOf(from) })
	end
	local others = {}
	for _, p in Players:GetPlayers() do
		if not table.find(members, p.UserId) then
			table.insert(others, { id = p.UserId, name = p.Name })
		end
	end
	local queue = nil
	local q = queued[leader]
	if q then
		local found, fillIn = Lobby.queueStatus(entriesNow(), q.key, os.time(), cfgForQueue())
		queue = {
			since = os.time() - q.at,
			found = math.max(found, #q.users),
			slots = L.Slots or 8,
			fillIn = fillIn,
		}
	end
	return {
		role = role,
		open = menuOpen(),
		phase = ctx.getPhase(),
		studio = RunService:IsStudio(),
		leader = leader,
		party = party,
		invites = invites,
		others = others,
		queue = queue,
		busy = busy[uid],
		maxParty = parties.maxSize,
		host = (function()
			local h = ctx.hostPlayer()
			return if h then h.UserId else nil
		end)(),
	}
end

local function push()
	dirty = false
	for _, plr in Players:GetPlayers() do
		remote:FireClient(plr, stateFor(plr))
	end
end

----------------------------------------------------------------------------
-- Teleports (hub -> reserved server, match -> hub)

-- A new reserved server: TeleportOptions.ReservedServerId is a GUID we make
-- up; the first teleport with it creates the server, and inside that server
-- game.PrivateServerId equals it (so it can look up its settings).
-- (The older ReserveServer / ReservedServerAccessCode API is deprecated.)
local function reserve(): string?
	if not TeleportService or game.PlaceId == 0 then
		return nil -- unpublished place: nothing to teleport to
	end
	return HttpService:GenerateGUID(false)
end

local function teleport(list: { Player }, code: string?, data: any, onFail: (() -> ())?)
	if not TeleportService or #list == 0 then
		return
	end
	for _, p in list do
		busy[p.UserId] = "teleporting"
	end
	dirty = true
	task.spawn(function()
		local ok, err = pcall(function()
			local opts = Instance.new("TeleportOptions")
			if code then
				opts.ReservedServerId = code
			end
			if data then
				opts:SetTeleportData(data)
			end
			TeleportService:TeleportAsync(game.PlaceId, list, opts)
		end)
		if not ok then
			warn("[Sporefall] teleport failed:", err)
			for _, p in list do
				busy[p.UserId] = nil
			end
			dirty = true
			if onFail then
				onFail()
				return
			end
			for _, p in list do
				if p.Parent == Players then
					ctx.notice(p, "Teleport failed, try again", "bad")
				end
			end
		end
	end)
end

-- Players of these user ids that are in this server.
local function present(users: { number }): { Player }
	local out = {}
	for _, u in users do
		local p = Players:GetPlayerByUserId(u)
		if p then
			table.insert(out, p)
		end
	end
	return out
end

----------------------------------------------------------------------------
-- Queue

local function dequeueLocal(leader: number)
	local q = queued[leader]
	if not q then
		return
	end
	queued[leader] = nil
	dirty = true
	if role == "hub" and queueMap then
		task.spawn(pcall, function()
			queueMap:RemoveAsync(q.key)
		end)
	end
end

local function writeEntry(q: Queued)
	if role ~= "hub" or not queueMap then
		return
	end
	task.spawn(pcall, function()
		queueMap:SetAsync(q.key, {
			size = #q.users,
			at = q.at,
			job = game.JobId,
			users = q.users,
		}, L.QueueEntrySeconds or 60)
	end)
end

-- A match was formed somewhere: teleport whoever of `users` is here.
local function onMatchFormed(code: string, users: { number }, settings: any)
	if handled[code] then
		return
	end
	handled[code] = true
	for leader, q in queued do
		for _, u in q.users do
			if table.find(users, u) then
				queued[leader] = nil
				break
			end
		end
	end
	teleport(present(users), code, { sporefall = settings })
	dirty = true
end

local function tryLock(): boolean
	if not lockMap then
		return false
	end
	local ok, res = pcall(function()
		return lockMap:UpdateAsync("lock", function(old: any)
			local now = os.time()
			if old == nil or type(old) ~= "table" or (old.untilAt or 0) < now or old.job == game.JobId then
				return { job = game.JobId, untilAt = now + 6 }
			end
			return nil :: any
		end, 10)
	end)
	return ok and type(res) == "table" and res.job == game.JobId
end

-- Hub: read the shared queue; if we hold the lock, start every match that may start.
local function hubMatchmake()
	if not queueMap then
		return
	end
	local ok, range = pcall(function()
		return queueMap:GetRangeAsync(Enum.SortDirection.Ascending, 200)
	end)
	if ok and type(range) == "table" then
		lastRange = range
	end
	if not tryLock() then
		return
	end
	local users: { [string]: { number } } = {}
	for _, item in lastRange do
		if type(item.value) == "table" and type(item.value.users) == "table" then
			users[item.key] = item.value.users
		end
	end
	local groups = Lobby.formMatches(entriesNow(), os.time(), cfgForQueue())
	for _, g in groups do
		local all: { number } = {}
		for _, e in g.entries do
			local known: { number } = users[e.key] or {}
			for _, u in known do
				table.insert(all, u)
			end
			-- our own parties are always known
			for _, q in queued do
				if q.key == e.key then
					for _, u in q.users do
						if not table.find(all, u) then
							table.insert(all, u)
						end
					end
				end
			end
		end
		local code = reserve()
		if not code then
			return
		end
		local settings = Lobby.multiSettings(g.humans, Config)
		if settingsMap then
			pcall(function()
				settingsMap:SetAsync(code, settings, 3600)
			end)
		end
		for _, e in g.entries do
			pcall(function()
				queueMap:RemoveAsync(e.key)
			end)
		end
		if MessagingService then
			pcall(function()
				MessagingService:PublishAsync(TOPIC, { code = code, users = all, settings = settings })
			end)
		end
		onMatchFormed(code, all, settings) -- in case our own message does not come back
	end
end

-- Local role: the queue lives in this server; one match at a time.
local function localMatchmake()
	if ctx.getPhase() ~= "waiting" then
		return
	end
	local groups = Lobby.formMatches(entriesNow(), os.time(), cfgForQueue())
	local g = groups[1]
	if not g then
		return
	end
	queued = {}
	-- everyone in this server plays (Studio / private server)
	current = Lobby.multiSettings(math.max(g.humans, #Players:GetPlayers()), Config)
	ctx.startMatch(current)
	dirty = true
end

----------------------------------------------------------------------------
-- Actions

local function canAct(plr: Player): boolean
	return busy[plr.UserId] == nil
end

local function startSolo(plr: Player, raw: any)
	local settings = Lobby.cleanSolo(raw, Config)
	local leader, members = Lobby.partyOf(parties, plr.UserId)
	if leader ~= plr.UserId then
		ctx.notice(plr, "Only your party leader can start a match", "bad")
		return
	end
	if queued[leader] then
		dequeueLocal(leader)
	end
	settings.humans = #members
	local function playHere()
		if ctx.getPhase() ~= "waiting" then
			ctx.notice(plr, "A match is already running in this server", "bad")
			return
		end
		queued = {}
		current = settings
		ctx.startMatch(settings)
		dirty = true
	end
	-- Can't teleport (unpublished place, teleports off): a player alone in
	-- the server plays right here instead.
	local function fallback()
		if #Players:GetPlayers() == 1 then
			role = "local"
			ctx.notice(plr, "Couldn't open a private server, playing here instead", "info")
			playHere()
		else
			ctx.notice(plr, "Couldn't open a server, try again in a moment", "bad")
		end
	end
	if role == "hub" then
		local code = reserve()
		if not code then
			fallback()
			return
		end
		if settingsMap then
			pcall(function()
				settingsMap:SetAsync(code, settings, 3600)
			end)
		end
		teleport(present(members), code, { sporefall = settings }, fallback)
		return
	end
	playHere()
end

local function enqueue(plr: Player)
	local leader, members = Lobby.partyOf(parties, plr.UserId)
	if leader ~= plr.UserId then
		ctx.notice(plr, "Only your party leader can search for a match", "bad")
		return
	end
	if queued[leader] then
		return
	end
	if role == "local" and ctx.getPhase() ~= "waiting" then
		ctx.notice(plr, "A match is already running in this server", "bad")
		return
	end
	local q = { key = game.JobId .. ":" .. leader .. ":" .. HttpService:GenerateGUID(false):sub(1, 8), at = os.time(), users = members }
	queued[leader] = q
	writeEntry(q)
	dirty = true
end

local function onMenuButton(plr: Player)
	if role == "match" then
		teleport({ plr }, nil, nil) -- a public server of this place = a hub
	elseif role == "local" then
		local phase = ctx.getPhase()
		if phase == "waiting" then
			return
		end
		if plr ~= ctx.hostPlayer() and #Players:GetPlayers() > 1 then
			ctx.notice(plr, "Only the host can end the match for everyone", "bad")
			return
		end
		ctx.abandon()
		dirty = true
	end
end

type Bucket = { t: number, at: number }
local buckets: { [Player]: Bucket } = {}
local function allow(plr: Player): boolean
	local now = os.clock()
	local b: Bucket = buckets[plr] or { t = 8, at = now }
	b.t = math.min(8, b.t + (now - b.at) * 4)
	b.at = now
	buckets[plr] = b
	if b.t < 1 then
		return false
	end
	b.t -= 1
	return true
end

local function onEvent(plr: Player, op: any, a: any)
	if type(op) ~= "string" or not allow(plr) then
		return
	end
	local uid = plr.UserId
	local now = os.time()
	if op == "menu" then
		onMenuButton(plr)
		return
	end
	if not menuOpen() or not canAct(plr) then
		return
	end
	if op == "solo" then
		startSolo(plr, a)
	elseif op == "queue" then
		enqueue(plr)
	elseif op == "cancel" then
		local leader = Lobby.partyOf(parties, uid)
		dequeueLocal(leader)
	elseif op == "invite" and type(a) == "number" then
		local target = Players:GetPlayerByUserId(a)
		if not target then
			return
		end
		local ok, why = Lobby.invite(parties, uid, a, now)
		if ok then
			ctx.notice(target, plr.Name .. " invited you to their party", "info")
			ctx.notice(plr, "Invite sent to " .. target.Name, "good")
		else
			ctx.notice(plr, why or "Can't invite", "bad")
		end
	elseif op == "accept" and type(a) == "number" then
		local oldLeader = Lobby.partyOf(parties, uid)
		dequeueLocal(oldLeader)
		local ok, why = Lobby.accept(parties, uid, a, now)
		if ok then
			local leader = Lobby.partyOf(parties, uid)
			dequeueLocal(leader) -- the party changed: search again
		else
			ctx.notice(plr, why or "Can't join", "bad")
		end
	elseif op == "decline" and type(a) == "number" then
		local inv = parties.invites[uid]
		if inv then
			inv[a] = nil
		end
	elseif op == "leave" then
		local leader = Lobby.partyOf(parties, uid)
		dequeueLocal(leader)
		Lobby.leave(parties, uid)
	elseif op == "kick" and type(a) == "number" then
		dequeueLocal(uid)
		Lobby.kick(parties, uid, a)
	end
	dirty = true
end

----------------------------------------------------------------------------
-- Match role: read the settings this server was reserved with.

local function loadMatchSettings()
	local s: Lobby.Settings? = nil
	if settingsMap then
		for _ = 1, 3 do
			local ok, v = pcall(function()
				return settingsMap:GetAsync(game.PrivateServerId)
			end)
			if ok and v then
				s = Lobby.cleanAny(v, Config)
				break
			end
			task.wait(1)
		end
	end
	if not s then
		-- fallback: the teleport data of the first player to arrive
		while #Players:GetPlayers() == 0 do
			task.wait(0.5)
		end
		local plr = Players:GetPlayers()[1]
		local ok, join = pcall(function()
			return plr:GetJoinData()
		end)
		local td: any = ok and type(join) == "table" and (join :: any).TeleportData
		s = Lobby.cleanAny(type(td) == "table" and td.sporefall, Config)
	end
	current = s or Lobby.multiSettings(#Players:GetPlayers(), Config)
	settingsReady = true
	ctx.startMatch(current :: Lobby.Settings)
	dirty = true
end

----------------------------------------------------------------------------

function MenuServer.init(c: Context)
	ctx = c
	role = pickRole()
	remote = Instance.new("RemoteEvent")
	remote.Name = "Menu"
	remote.Parent = c.net
	remote.OnServerEvent:Connect(onEvent)
	print("[Sporefall] server role:", role)

	Players.PlayerAdded:Connect(function()
		dirty = true
	end)
	Players.PlayerRemoving:Connect(function(plr)
		local leader = Lobby.partyOf(parties, plr.UserId)
		dequeueLocal(leader)
		Lobby.forget(parties, plr.UserId)
		busy[plr.UserId] = nil
		buckets[plr] = nil
		dirty = true
	end)

	if TeleportService then
		TeleportService.TeleportInitFailed:Connect(function(plr: Player, result: any, msg: string)
			busy[plr.UserId] = nil
			ctx.notice(plr, "Teleport failed: " .. tostring(msg), "bad")
			dirty = true
		end)
	end

	if role == "hub" and MessagingService then
		task.spawn(function()
			local ok, err = pcall(function()
				MessagingService:SubscribeAsync(TOPIC, function(msg: any)
					local d = msg and msg.Data
					if type(d) == "table" and type(d.code) == "string" and type(d.users) == "table" then
						onMatchFormed(d.code, d.users, d.settings)
					end
				end)
			end)
			if not ok then
				warn("[Sporefall] matchmaking messages unavailable:", err)
			end
		end)
	end

	if role == "match" then
		task.spawn(loadMatchSettings)
	end

	-- Matchmaking loop + state pushes.
	task.spawn(function()
		local lastPhase = ""
		local lastRefresh = os.clock()
		local nextMM = 0
		while true do
			task.wait(0.5)
			local phase = ctx.getPhase()
			if phase ~= lastPhase then
				lastPhase = phase
				dirty = true
			end
			local anyQueued = (next(queued)) ~= nil
			if anyQueued and os.clock() >= nextMM then
				nextMM = os.clock() + (L.MatchmakerSeconds or 2)
				if role == "hub" then
					local okMM, errMM = pcall(hubMatchmake)
					if not okMM then
						warn("[Sporefall] matchmaking:", errMM)
					end
				else
					localMatchmake()
				end
				dirty = true
			end
			if anyQueued and os.clock() - lastRefresh > (L.QueueEntrySeconds or 60) / 3 then
				lastRefresh = os.clock()
				for _, q in queued do
					writeEntry(q)
				end
			end
			if dirty or anyQueued then
				push()
			end
		end
	end)
end

-- The match flow left "waiting" (or came back to it): refresh menus soon.
function MenuServer.changed()
	dirty = true
end

return MenuServer
