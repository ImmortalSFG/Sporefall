--!strict
-- Sporefall server: owns the one authoritative Sim, runs it on a fixed step,
-- validates player actions and streams tile changes to every client.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
-- Maps: Config.Maps lists the playable maps (module names in Shared). The
-- host picks one before a match; ReplicatedStorage's "SporefallMap"
-- attribute tells clients which module to draw (they reload when it changes).
local MAPS: { { module: string, name: string } } = if type(Config.Maps) == "table" and #Config.Maps > 0
	then Config.Maps
	else { { module = "WorldMap", name = "World" } }
local mapIndex = 1
local function loadMap(k: number): any
	local mod = Shared:WaitForChild(MAPS[k].module, 10)
	assert(mod and mod:IsA("ModuleScript"), "map module missing: " .. MAPS[k].module)
	return require(mod) :: any
end
local WorldMap = loadMap(mapIndex)
ReplicatedStorage:SetAttribute("SporefallMap", MAPS[mapIndex].module)
local pendingMap: number? = nil -- the host's pick, applied by the match flow
local pendingMapAt = 0 -- os.clock() of the last pick: wait a moment so clicking through maps is cheap
local sendMatch: (Player?) -> () -- defined with the match flow below
local Sim = require(Shared:WaitForChild("Sim"))
local Bots = require(Shared:WaitForChild("Bots"))
local Labels = require(Shared:WaitForChild("Labels"))
local Match = require(Shared:WaitForChild("Match"))
local Flags = require(Shared:WaitForChild("Flags"))
local WorldEvents = require(Shared:WaitForChild("WorldEvents"))
local Extras = require(script.Parent:WaitForChild("ExtrasServer")) -- recall, aid, emotes, teams, ships, hyphae
local Cosmetics = require(script.Parent:WaitForChild("CosmeticsServer")) -- Phase 6: territory skins (cosmetic only)
local ReplayServer = require(script.Parent:WaitForChild("ReplayServer")) -- phase 6: match replays
local Menu = require(script.Parent:WaitForChild("MenuServer")) -- phase 7: main menu, parties, matchmaking
local Lobby = require(Shared:WaitForChild("Lobby"))
local MarketplaceService = game:GetService("MarketplaceService")
local DataStoreService = game:GetService("DataStoreService")

-- The game is a 2D map; nobody needs a character walking around.
Players.CharacterAutoLoads = false

local sim = Sim.new(WorldMap, Config, Config.Seed)
local TILE_COUNT = sim.width * sim.height -- reassigned when the map changes
local LAND_TILES = Match.landTiles(sim)

-- Wild colonies take ids from MaxPlayers downward; players take free ids from 1 up.
local bots = Bots.new(sim, Config)
local botCount = bots:spawnAll(Config.BotCount or 0)
print(string.format("[Sporefall] spawned %d wild colonies", botCount))
sim:seaComponentAt(0) -- build the sea map now, not in the first raft's tick
local labels = Labels.new(sim)
local worldEvents = WorldEvents.new(sim, Config, LAND_TILES, Config.Seed)
local hivefallCredits: { [number]: number } = {} -- userId -> banked Hivefall strikes
local hivefallPrompted: { [Player]: number } = {} -- purchase prompt open since

-- Match flow (phase 5):
--   "waiting"      no players in the server; the map sits frozen
--   "germination"  GerminationSeconds to plant a colony (the map is frozen);
--                  ends early once every player has planted; latecomers are
--                  planted at a random spot
--   "playing"      the sim runs; checked once a second for a winner (Match.check)
--   "ended"        win screen for EndScreenSeconds, then a fresh match
-- `started` is true only while playing (Stats arg 13).
local phase = "waiting"
local phaseLeft = 0 -- seconds left in germination / ended
local started = false
local matchNumber = 1
local matchClock = 0 -- real seconds of play this match
local anyHumanEver = false
local result: Match.Result? = nil
local finalStandings: { Match.Standing }? = nil
local nextWinCheck = 0
local debugSpores: { [number]: boolean } = {}
local debugNutrients: { [number]: boolean } = {}

----------------------------------------------------------------------------
-- Remotes

local net = Instance.new("Folder")
net.Name = "SporefallNet"

local GetSnapshot = Instance.new("RemoteFunction")
GetSnapshot.Name = "GetSnapshot"
GetSnapshot.Parent = net

local TileDelta = Instance.new("RemoteEvent")
TileDelta.Name = "TileDelta"
TileDelta.Parent = net

local Stats = Instance.new("RemoteEvent")
Stats.Name = "Stats"
Stats.Parent = net

local Action = Instance.new("RemoteEvent")
Action.Name = "Action"
Action.Parent = net

-- Phase 3: every growth as { tile, kind, level, owner } whenever any changes.
local Growths = Instance.new("RemoteEvent")
Growths.Name = "Growths"
Growths.Parent = net

-- Phase 3: rafts and Drift Pods in flight, { id, owner, x, y, kind, spores? }.
local Bombs = Instance.new("RemoteEvent")
Bombs.Name = "Bombs"
Bombs.Parent = net

local Blasts = Instance.new("RemoteEvent")
Blasts.Name = "Blasts"
Blasts.Parent = net

local Rafts = Instance.new("RemoteEvent")
Rafts.Name = "Rafts"
Rafts.Parent = net

-- Colony names, { [tostring(id)] = name } for every current colony, sent to
-- everyone whenever a colony joins or leaves (string keys survive remotes).
local LabelsEvent = Instance.new("RemoteEvent")
LabelsEvent.Name = "Labels"
LabelsEvent.Parent = net

local Names = Instance.new("RemoteEvent")
Names.Name = "Names"
Names.Parent = net

-- Phase 5: match phase / timer / host / result (see sendMatch) and each
-- player's Symbiosis pacts (see sendPacts).
local MatchEvent = Instance.new("RemoteEvent")
MatchEvent.Name = "Match"
MatchEvent.Parent = net

local Pacts = Instance.new("RemoteEvent")
Pacts.Name = "Pacts"
Pacts.Parent = net

-- Buildings under construction: { {tile, kind, owner, progress 0..1, upgrade} },
-- on every change and twice a second while any is being built.
local ConstructionEvent = Instance.new("RemoteEvent")
ConstructionEvent.Name = "Construction"
ConstructionEvent.Parent = net

-- Every colony's flag code, { [tostring(id)] = code } (see Flags.luau), on any change.
local FlagsEvent = Instance.new("RemoteEvent")
FlagsEvent.Name = "Flags"
FlagsEvent.Parent = net

-- Short messages for one player: (text, kind) with kind "info" | "good" | "bad".
local Notice = Instance.new("RemoteEvent")
Notice.Name = "Notice"
Notice.Parent = net

net.Parent = ReplicatedStorage

----------------------------------------------------------------------------
-- Player ids and names

-- Every current colony's name (players: their Roblox username; wild
-- colonies: their country), keyed by tostring(id).
local function namesMap(): { [string]: string }
	return sim:namesMap()
end

----------------------------------------------------------------------------
-- Flags (cosmetic only). Wild colonies fly their country's flag. Players
-- fly a free Sporefall flag, or any country flag once they own the World
-- Flags game pass (Config.FlagPassId; in Studio with id 0 everything is
-- unlocked for testing). A player's pick is saved per Roblox account.

local flagStore = (function()
	local ok, store = pcall(function()
		return DataStoreService:GetDataStore("SporefallFlags")
	end)
	return if ok then store else nil
end)()
local chosenFlag: { [number]: string } = {} -- userId -> flag code
local passOwned: { [number]: boolean } = {} -- userId -> owns the World Flags pass

local function flagPassId(): number
	local id = Config.FlagPassId
	return if type(id) == "number" then id else 0
end

local function ownsPass(plr: Player): boolean
	if passOwned[plr.UserId] ~= nil then
		return passOwned[plr.UserId]
	end
	local owned = false
	if flagPassId() > 0 then
		local ok, res = pcall(function()
			return MarketplaceService:UserOwnsGamePassAsync(plr.UserId, flagPassId())
		end)
		owned = ok and res == true
	else
		owned = RunService:IsStudio() -- no pass set up yet: unlocked only for testing in Studio
	end
	passOwned[plr.UserId] = owned
	plr:SetAttribute("SporefallFlagPass", owned)
	return owned
end

local function canFly(plr: Player, code: string): boolean
	return Flags.Data[code] ~= nil and (Flags.isFree(code) or ownsPass(plr))
end

local playerOfIdRef: { [number]: Player } = {} -- set below (playerOfId)

local function flagsMap(): { [string]: string }
	local out: { [string]: string } = {}
	for id, p in sim.players do
		local code: string? = nil
		if p.isBot then
			code = Flags.Country[p.name]
		else
			local plr = playerOfIdRef[id]
			code = if plr then chosenFlag[plr.UserId] else nil
			code = code or Flags.Default
		end
		if code then
			out[tostring(id)] = code
		end
	end
	return out
end

local function loadFlag(plr: Player)
	if chosenFlag[plr.UserId] or not flagStore then
		return
	end
	local ok, code = pcall(function()
		return (flagStore :: DataStore):GetAsync(tostring(plr.UserId))
	end)
	if ok and type(code) == "string" and canFly(plr, code) then
		chosenFlag[plr.UserId] = code
	end
end

local function broadcastNames()
	Names:FireAllClients(namesMap())
	FlagsEvent:FireAllClients(flagsMap())
	Cosmetics.broadcast() -- Phase 6: colony ids may have changed
end

local idOf: { [Player]: number } = {}
local playerOfId: { [number]: Player } = playerOfIdRef

-- The host is whoever has been in the server longest; only they may change the speed.
local joinOrder: { Player } = {}
local function hostPlayer(): Player?
	return joinOrder[1]
end

local function assignId(plr: Player): number?
	local existing = idOf[plr]
	if existing then
		return existing
	end
	if plr.Parent ~= Players then
		return nil -- already left
	end
	for id = 1, Config.MaxPlayers do
		if not playerOfId[id] and not sim.players[id] then -- skip ids held by wild colonies
			idOf[plr] = id
			playerOfId[id] = plr
			sim:addPlayer(id, plr.Name) -- the Roblox username (gamer tag)
			broadcastNames()
			return id
		end
	end
	warn("[Sporefall] no free colony id for", plr.Name, "- spectating")
	return nil
end

local function releaseId(plr: Player)
	local id = idOf[plr]
	if not id then
		return
	end
	idOf[plr] = nil
	playerOfId[id] = nil
	debugSpores[id] = nil
	debugNutrients[id] = nil
	Extras.playerLeft(id)
	sim:removePlayer(id)
	broadcastNames()
end

----------------------------------------------------------------------------
-- Actions: validated on arrival, queued, applied at the start of the next tick
-- so every change belongs to a numbered tick.

type QueuedAction = { id: number, kind: string, tile: number, share: number, growth: string? }

local queue: { QueuedAction } = {}
local handlePact: (number, number, number) -> () -- defined above step()

local RATE_PER_SECOND = 10
local BURST = 10
-- Rafts also have their own, slower bucket: each one runs a sea path search
-- (up to RaftMaxSearch A* nodes, tens of ms on the 1000 x 400 map) even when
-- it fails, so a client must not be able to spam them.
local RAFT_RATE_PER_SECOND = 1
local RAFT_BURST = 3
type Bucket = { tokens: number, last: number }
local buckets: { [Player]: Bucket } = {}
local raftBuckets: { [Player]: Bucket } = {}

local function take(store: { [Player]: Bucket }, plr: Player, rate: number, burst: number): boolean
	local now = os.clock()
	local b = store[plr]
	if not b then
		b = { tokens = burst, last = now }
		store[plr] = b
	end
	b.tokens = math.min(burst, b.tokens + (now - b.last) * rate)
	b.last = now
	if b.tokens < 1 then
		return false
	end
	b.tokens -= 1
	return true
end

local function allowAction(plr: Player): boolean
	return take(buckets, plr, RATE_PER_SECOND, BURST)
end

local function isFiniteNumber(v: any): boolean
	return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

-- A small whole number (colony ids, pact ops).
local function op_ok(v: any): boolean
	return isFiniteNumber(v) and v % 1 == 0 and v >= 0 and v <= 255
end

-- Current game speed (one of Config.SpeedOptions): ticks run TickSeconds / speed apart.
local gameSpeed = if Sim.isValidSpeed(Config, Config.DefaultSpeed) then Config.DefaultSpeed else 1

Action.OnServerEvent:Connect(function(plr: Player, kind: any, tileIndex: any, share: any, extra: any)
	local id = idOf[plr]
	if not id then
		return
	end
	if Extras.onAction(plr, id, kind, tileIndex, share, extra) then
		return
	end
	if kind == "debug" then
		-- Action("debug", which, on): Studio-only test cheats. Ignored on live servers.
		if RunService:IsStudio() and Config.DebugTools ~= false and (tileIndex == 1 or tileIndex == 2) then
			local t = if tileIndex == 1 then debugSpores else debugNutrients
			t[id] = if share == 1 then true else nil
		end
		return
	end
	if kind == "speed" then
		-- Action("speed", speedValue): tileIndex carries the speed multiplier.
		-- Host only (Config.HostOnlySpeed), except in Studio.
		if Config.HostOnlySpeed ~= false and plr ~= hostPlayer() and not RunService:IsStudio() then
			Notice:FireClient(plr, "Only the host can change the speed", "bad")
			return
		end
		if Sim.isValidSpeed(Config, tileIndex) and allowAction(plr) then
			gameSpeed = tileIndex
		end
		return
	end
	if kind == "map" then
		-- Action("map", mapIndex): host only (or Studio), before a match or on
		-- the win screen. Waiting / planting restarts at once on the new map;
		-- on the win screen it is used for the next match.
		if plr ~= hostPlayer() and not RunService:IsStudio() then
			Notice:FireClient(plr, "Only the host can pick the map", "bad")
			return
		end
		if not (isFiniteNumber(tileIndex) and tileIndex % 1 == 0 and MAPS[tileIndex]) or not allowAction(plr) then
			return
		end
		if phase == "playing" then
			Notice:FireClient(plr, "Pick the map before the match starts", "bad")
			return
		end
		pendingMap = tileIndex
		pendingMapAt = os.clock()
		sendMatch(nil)
		return
	end
	if kind == "flag" then
		-- Action("flag", orderIndex): fly Flags.Order[orderIndex] (free, or with the pass).
		local code = if op_ok(tileIndex) then Flags.Order[tileIndex] else nil
		if code and allowAction(plr) then
			task.spawn(function()
				if canFly(plr, code) then
					chosenFlag[plr.UserId] = code
					broadcastNames()
					if flagStore then
						pcall(function()
							(flagStore :: DataStore):SetAsync(tostring(plr.UserId), code)
						end)
					end
				else
					Notice:FireClient(plr, "That flag needs the World Flags pass", "bad")
				end
			end)
		end
		return
	end
	if kind == "pact" then
		-- Action("pact", colonyId, op): op 1 = request / accept, 2 = decline, 3 = break.
		if (op_ok(tileIndex) and op_ok(share)) and allowAction(plr) then
			table.insert(queue, { id = id, kind = "pact", tile = tileIndex, share = share })
		end
		return
	end
	if kind == "respawn" then
		-- Action("respawn", tile, 0): a wiped-out colony plants again while
		-- playing, at tile if it is neutral land, otherwise at a random spot.
		if phase == "playing" and allowAction(plr) then
			local t = if isFiniteNumber(tileIndex) and tileIndex % 1 == 0 and tileIndex >= 0 and tileIndex < TILE_COUNT
				then tileIndex
				else -1
			table.insert(queue, { id = id, kind = "respawn", tile = t, share = 0 })
		end
		return
	end
	if phase == "ended" or phase == "waiting" then
		return
	end
	if phase == "germination" and (kind :: any) ~= "spawn" then
		return -- only planting while the map is frozen
	end
	if kind ~= "spawn" and kind ~= "attack" and kind ~= "build" and kind ~= "raft" and kind ~= "launch" then
		return
	end
	if not isFiniteNumber(tileIndex) or tileIndex % 1 ~= 0 or tileIndex < 0 or tileIndex >= TILE_COUNT then
		return
	end
	local s = Config.DefaultSend
	local growth: string? = nil
	if kind == "attack" or kind == "raft" then
		if not isFiniteNumber(share) then
			return
		end
		s = math.clamp(share, 0, 1)
	elseif kind == "build" then
		-- Action("build", tile, kindIndex): the third argument indexes GrowthOrder.
		if not isFiniteNumber(share) or share % 1 ~= 0 then
			return
		end
		growth = Config.GrowthOrder[share]
		if not growth then
			return
		end
	elseif kind == "launch" then
		-- Action("launch", tile, weaponIndex): the third argument indexes WeaponOrder.
		if not isFiniteNumber(share) or share % 1 ~= 0 then
			return
		end
		growth = Config.WeaponOrder and Config.WeaponOrder[share]
		if not growth then
			return
		end
	end
	if not allowAction(plr) then
		return
	end
	if kind == "raft" and not take(raftBuckets, plr, RAFT_RATE_PER_SECOND, RAFT_BURST) then
		return
	end
	table.insert(queue, { id = id, kind = kind, tile = tileIndex, share = s, growth = growth })
end)

GetSnapshot.OnServerInvoke = function(plr: Player)
	local id = assignId(plr)
	-- 3rd: the owner grid run-length encoded (Sim.snapshotRLE: 5-byte records
	-- u8 owner, u32 run length; decode with Sim.decodeRLE). 5th: the tick this
	-- snapshot belongs to, so the client can drop deltas it queued before the
	-- snapshot arrived. 6th: every growth. 7th: colony names (as the Names remote).
	return sim.width, sim.height, sim:snapshotRLE(), id, sim.tickCount, sim:growthsSnapshot(), namesMap()
end

local sendPacts: () -> ()

local function onJoin(plr: Player)
	if not table.find(joinOrder, plr) then
		table.insert(joinOrder, plr)
	end
	task.spawn(function()
		ownsPass(plr)
		loadFlag(plr)
		broadcastNames()
	end)
	assignId(plr)
	Growths:FireClient(plr, sim:growthsSnapshot())
	FlagsEvent:FireClient(plr, flagsMap())
	Extras.playerJoined(plr)
	Cosmetics.playerJoined(plr)
	if phase == "waiting" and Menu.autoStart() then -- phase 7: elsewhere the main menu starts matches
		phase = "germination"
		phaseLeft = Config.GerminationSeconds or 30
	end
	sendMatch(nil) -- the host may have changed, and the new player needs the phase
	sendPacts()
end

Players.PlayerRemoving:Connect(function(plr)
	buckets[plr] = nil
	raftBuckets[plr] = nil
	local k = table.find(joinOrder, plr)
	if k then
		table.remove(joinOrder, k)
	end
	releaseId(plr)
	Cosmetics.playerLeft(plr)
	chosenFlag[plr.UserId] = nil
	passOwned[plr.UserId] = nil
	hivefallCredits[plr.UserId] = nil
	hivefallPrompted[plr] = nil
	sendMatch(nil)
end)

-- Buying the World Flags pass in game unlocks every flag at once.
MarketplaceService.PromptGamePassPurchaseFinished:Connect(function(plr: Player, passId: number, bought: boolean)
	if bought and passId == flagPassId() then
		passOwned[plr.UserId] = true
		plr:SetAttribute("SporefallFlagPass", true)
		Notice:FireClient(plr, "World Flags unlocked! Pick one in the FLAG menu", "good")
	end
end)

----------------------------------------------------------------------------
-- Fixed-step loop

local lastBoardTime = -math.huge

-- Sent once per frame that advanced the sim (not per tick, so 5x speed does
-- not multiply network traffic).
local function sendStats()
	-- Leaderboard: top 8 colonies by tiles, about once per real second (nil otherwise).
	local now = os.clock()
	local colonies = nil
	if now - lastBoardTime >= 1 then
		lastBoardTime = now
		colonies = sim:topColonies(8)
	end
	-- Rates per real second at the current game speed.
	local perSecond = gameSpeed / Config.TickSeconds
	for id, plr in playerOfId do
		local p = sim.players[id]
		if p then
			Stats:FireClient(
				plr,
				math.floor(p.spores),
				sim:sporeCap(p),
				p.tiles,
				math.floor(sim:sporesInFlight(id)),
				p.spawned,
				p.alive,
				id,
				math.floor(p.nutrients),
				colonies,
				gameSpeed,
				sim:netRegrowth(p) * perSecond, -- 11: sporesPerSecond
				sim:income(p) * perSecond, -- 12: nutrientsPerSecond (land income; trade comes on top)
				started, -- 13: true only while the match is being played (phase 5)
				sim:attacksOf(id), -- 14: your attacks { target, spores, enemy } for the battle indicator
				sim:incomingSpores(id) -- 15: spores invading you (land attacks + rafts), for the warning border
			)
		end
	end
end

-- Studio-only cheats (see Action "debug"): colonies that never run out.
local DEBUG_AMOUNT = 1e6
local function applyDebug()
	for id in debugSpores do
		local p = sim.players[id]
		if p then
			p.spores = math.max(p.spores, DEBUG_AMOUNT)
		end
	end
	for id in debugNutrients do
		local p = sim.players[id]
		if p then
			p.nutrients = math.max(p.nutrients, DEBUG_AMOUNT)
		end
	end
end

-- Symbiosis (Action "pact"): op 1 = request / accept, 2 = decline, 3 = break.
-- Wild colonies answer a request on the spot (Bots.answerPact).
local function colonyName(id: number): string
	local p = sim.players[id]
	return if p then p.name else "?"
end

local function notify(id: number, text: string, kind: string)
	local plr = playerOfId[id]
	if plr then
		Notice:FireClient(plr, text, kind)
	end
end

ReplayServer.init(net) -- phase 6: GetReplay RemoteFunction

Extras.init({
	net = net,
	getSim = function()
		return sim
	end,
	getPhase = function()
		return phase
	end,
	playerOfId = playerOfId,
	idOf = idOf,
	hostPlayer = hostPlayer,
	notify = notify,
	allow = allowAction,
	getBots = function() -- phase 6: difficulty and Sporeships for the wild colonies
		return bots
	end,
})
-- Phase 6: territory skins and border effects (src/server/CosmeticsServer.luau).
Cosmetics.init({
	net = net,
	idOf = idOf,
	notice = function(plr: Player, text: string, kind: string)
		Notice:FireClient(plr, text, kind)
	end,
})

handlePact = function(id: number, other: number, op: number)
	if phase ~= "playing" or not sim.players[other] then
		return
	end
	if op == 1 then
		local res, why = sim:requestPact(id, other)
		if res == "formed" then
			bots:adjustMood(other, id, Config.MoodPactBonus or 30)
			notify(id, "Symbiosis with " .. colonyName(other), "good")
			notify(other, "Symbiosis with " .. colonyName(id), "good")
		elseif res == "sent" then
			local target = sim.players[other]
			if target and target.isBot then
				if bots:answerPact(other, id) then
					sim:requestPact(other, id)
					bots:adjustMood(other, id, Config.MoodPactBonus or 30)
					notify(id, colonyName(other) .. " accepted Symbiosis", "good")
				else
					sim:declinePact(other, id)
					notify(id, colonyName(other) .. " refused Symbiosis", "bad")
				end
			else
				notify(id, "Symbiosis request sent to " .. colonyName(other), "info")
				notify(other, colonyName(id) .. " asks for Symbiosis", "info")
			end
		elseif why == "dead" then
			notify(id, "Plant your colony first", "bad")
		end
	elseif op == 2 then
		if sim:declinePact(id, other) then
			notify(other, colonyName(id) .. " refused Symbiosis", "bad")
		end
	elseif op == 3 then
		if sim:breakPact(id, other) then
			bots:onBetrayal(id, other)
			notify(id, "You broke the pact: you are a PARASITE", "bad")
			notify(other, colonyName(id) .. " betrayed you!", "bad")
		end
	end
end

-- Action "respawn": a colony that was planted and wiped out plants again
-- (fresh spores and nutrients, no pacts or buildings), only while playing.
local function handleRespawn(id: number, tile: number)
	local p = sim.players[id]
	if phase ~= "playing" or not p or not p.spawned or (p.alive and p.tiles > 0) then
		return
	end
	if tile < 0 or tile >= TILE_COUNT or sim:ownerAt(tile) ~= Sim.NEUTRAL then
		tile = Match.autoSpawnTile(sim, Config.AutoSpawnDistance)
	end
	if tile >= 0 and sim:respawnPlayer(id, tile) then
		notify(id, "Your colony sprouts again!", "good")
	else
		notify(id, "No room to replant here, try another spot", "bad")
	end
end

----------------------------------------------------------------------------
-- World events (WorldEvents.luau): Antifungal Rain and the Hivefall strike.
--
-- WorldEvent remote, to each player about once a second and on every change:
-- WorldEvents.state() with times converted to real seconds (game seconds /
-- speed). Hivefall remote, client -> server: a request to buy / launch.

local WorldEventRemote = Instance.new("RemoteEvent")
WorldEventRemote.Name = "WorldEvent"
WorldEventRemote.Parent = net
local HivefallRemote = Instance.new("RemoteEvent")
HivefallRemote.Name = "Hivefall"
HivefallRemote.Parent = net

local lastWorldSend = -math.huge
local function sendWorld()
	lastWorldSend = os.clock()
	for plr, id in idOf do
		local st = worldEvents:state(id)
		st.rainLeft /= gameSpeed
		st.hivefallLeft /= gameSpeed
		st.frostLeft /= gameSpeed -- Phase 6 Frost Season
		st.frostDuration /= gameSpeed
		st.frostElapsed /= gameSpeed
		st.playing = phase == "playing"
		st.credits = hivefallCredits[plr.UserId] or 0
		WorldEventRemote:FireClient(plr, st)
	end
end

local function labelPositions(): { [number]: { x: number, y: number } }
	local out = {}
	for _, l in labels:list() do
		out[l.id] = { x = l.x, y = l.y }
	end
	return out
end

-- Called after every sim tick.
local function tickWorld()
	if worldEvents:tick(Config.TickSeconds, labelPositions) then
		sendWorld()
	end
	for _, m in worldEvents:takeMessages() do
		if m.to then
			notify(m.to, m.text, m.kind)
		else
			Notice:FireAllClients(m.text, m.kind)
		end
	end
	for _, b in worldEvents:takeBlasts() do
		Blasts:FireAllClients({ x = b.x, y = b.y, radius = 14, kind = "hivefall", intercepted = false })
	end
end

local function hivefallProductId(): number
	local id = (Config.Hivefall :: any).ProductId
	return if type(id) == "number" then id else 0
end

local function isPrivateServer(): boolean
	return game.PrivateServerId ~= "" and game.PrivateServerOwnerId ~= 0
end

local hivefallStore = (function()
	local ok, store = pcall(function()
		return DataStoreService:GetDataStore("SporefallHivefall")
	end)
	return if ok then store else nil
end)()

-- Paid strikes that could not fire when bought (the match ended, someone
-- else's was falling...) are banked per account and used free next time.
local function saveCredits(plr: Player)
	if hivefallStore then
		local n = hivefallCredits[plr.UserId] or 0
		task.spawn(pcall, function()
			(hivefallStore :: DataStore):SetAsync(tostring(plr.UserId), n)
		end)
	end
end

local function loadCredits(plr: Player)
	if hivefallCredits[plr.UserId] ~= nil or not hivefallStore then
		return
	end
	local ok, n = pcall(function()
		return (hivefallStore :: DataStore):GetAsync(tostring(plr.UserId))
	end)
	hivefallCredits[plr.UserId] = if ok and type(n) == "number" then n else 0
end

local function tryLaunchHivefall(plr: Player): (boolean, string?)
	local id = idOf[plr]
	if phase ~= "playing" or not id then
		return false, "Hivefall can only fall during a match"
	end
	local ok, why = worldEvents:canHivefall(id, isPrivateServer())
	if not ok then
		return false, why
	end
	worldEvents:launchHivefall(id, plr.Name)
	sendWorld()
	return true, nil
end

HivefallRemote.OnServerEvent:Connect(function(plr: Player)
	if not allowAction(plr) then
		return
	end
	local id = idOf[plr]
	local ok, why = false, nil
	if phase == "playing" and id then
		ok, why = worldEvents:canHivefall(id, isPrivateServer())
	else
		why = "Hivefall can only fall during a match"
	end
	if not ok then
		Notice:FireClient(plr, why or "Hivefall is locked", "bad")
		return
	end
	loadCredits(plr)
	if (hivefallCredits[plr.UserId] or 0) > 0 then
		hivefallCredits[plr.UserId] -= 1
		saveCredits(plr)
		tryLaunchHivefall(plr)
	elseif hivefallProductId() > 0 then
		hivefallPrompted[plr] = os.clock()
		MarketplaceService:PromptProductPurchase(plr, hivefallProductId())
	elseif RunService:IsStudio() then
		tryLaunchHivefall(plr) -- no product yet: free in Studio for testing
	else
		Notice:FireClient(plr, "Hivefall is not set up yet", "bad")
	end
end)

-- The one ProcessReceipt for the whole game (Roblox allows only one): add
-- other developer products here.
local grantedReceipts: { [string]: boolean } = {}
MarketplaceService.ProcessReceipt = function(info: any)
	if grantedReceipts[info.PurchaseId] then
		return Enum.ProductPurchaseDecision.PurchaseGranted
	end
	local plr = Players:GetPlayerByUserId(info.PlayerId)
	if not plr then
		return Enum.ProductPurchaseDecision.NotProcessedYet -- Roblox retries when they come back
	end
	if info.ProductId == hivefallProductId() then
		hivefallPrompted[plr] = nil
		local ok, why = tryLaunchHivefall(plr)
		if not ok then
			loadCredits(plr)
			hivefallCredits[plr.UserId] = (hivefallCredits[plr.UserId] or 0) + 1
			saveCredits(plr)
			Notice:FireClient(plr, (why or "Hivefall could not fall") .. ": saved, press HIVEFALL later", "info")
			sendWorld()
		end
		grantedReceipts[info.PurchaseId] = true
		return Enum.ProductPurchaseDecision.PurchaseGranted
	end
	-- Phase 6: territory skin / border effect developer products.
	local cosmetic = Cosmetics.processReceipt(info, plr)
	if cosmetic ~= nil then
		if cosmetic then
			grantedReceipts[info.PurchaseId] = true
			return Enum.ProductPurchaseDecision.PurchaseGranted
		end
		return Enum.ProductPurchaseDecision.NotProcessedYet
	end
	return Enum.ProductPurchaseDecision.NotProcessedYet
end

local function step()
	applyDebug()
	local actions = queue
	queue = {}
	for _, a in actions do
		if sim.players[a.id] then -- player may have left since queueing
			if a.kind == "spawn" then
				local p = sim.players[a.id]
				if p and p.spawned and phase == "germination" and sim:ownerAt(a.tile) == Sim.NEUTRAL then
					-- While germinating you may move your colony: clear the old patch first.
					local list = p.tileList
					while #list > 0 do
						sim:setOwner(list[#list], Sim.NEUTRAL)
					end
					p.spawned = false
				end
				sim:spawn(a.id, a.tile)
				if p and p.spawned and not p.isBot then
					anyHumanEver = true
				end
			elseif a.kind == "respawn" then
				handleRespawn(a.id, a.tile)
			elseif a.kind == "pact" then
				handlePact(a.id, a.tile, a.share)
			elseif a.kind == "launch" then
				sim:launch(a.id, a.tile, a.growth :: string)
			elseif a.kind == "build" then
				sim:build(a.id, a.tile, a.growth :: string)
			elseif a.kind == "raft" then
				sim:raft(a.id, a.tile, a.share)
			else
				sim:attack(a.id, a.tile, a.share)
			end
		end
	end

	Extras.beforeTick()

	if not started then
		return -- frozen outside the playing phase
	end
	bots:tick()
	sim:tick()
	tickWorld()
	Extras.afterTick()
	ReplayServer.observe(sim) -- phase 6
end

-- Changes from every tick of a frame go out as one delta (the change log
-- holds each changed tile once, with its latest owner), tagged with the
-- latest tick.
local lastConstructionSend = -math.huge
local function flush()
	local changes = sim:takeChanges()
	if changes then
		TileDelta:FireAllClients(changes, sim.tickCount)
	end
	for _, ev in sim:takeBlasts() do
		Blasts:FireAllClients(ev)
	end
	if sim:takeGrowthsChanged() then
		Growths:FireAllClients(sim:growthsSnapshot())
	end
	if sim:takePactsChanged() then
		sendPacts()
	end
	for _, c in sim:takeConquests() do
		notify(
			c.winner,
			string.format("You conquered %s! +%d nutrients", colonyName(c.loser), c.bonus + c.loot),
			"good"
		)
		notify(c.loser, string.format("%s wiped out your colony", colonyName(c.winner)), "bad")
	end
	local now = os.clock()
	if sim:takeConstructionChanged() or (#sim.construction > 0 and now - lastConstructionSend >= 0.5) then
		lastConstructionSend = now
		ConstructionEvent:FireAllClients(sim:constructionSnapshot())
	end
	Extras.flush()
	sendStats()
end

-- Rafts go out at most RAFT_SENDS_PER_SECOND times a second while any is
-- at sea (positions interpolated between ticks), then one empty list when
-- the last lands.
local RAFT_SENDS_PER_SECOND = 10
local raftsActive = false
local lastRaftSend = -math.huge
local function sendRafts(alpha: number)
	local now = os.clock()
	if now - lastRaftSend < 1 / RAFT_SENDS_PER_SECOND then
		return
	end
	if #sim.rafts > 0 then
		raftsActive = true
		lastRaftSend = now
		Rafts:FireAllClients(sim:raftsSnapshot(alpha))
	elseif raftsActive then
		raftsActive = false
		lastRaftSend = now
		Rafts:FireAllClients({})
	end
end

-- Bombs in flight at most 10 times a second, then one empty list.
local bombsActive = false
local lastBombSend = -math.huge
local function sendBombs(alpha: number)
	local now = os.clock()
	if now - lastBombSend < 0.1 then
		return
	end
	local list = sim:bombsSnapshot(alpha)
	if #list > 0 then
		bombsActive = true
		lastBombSend = now
		Bombs:FireAllClients(list)
	elseif bombsActive then
		bombsActive = false
		lastBombSend = now
		Bombs:FireAllClients({})
	end
end

-- Colony name labels about twice a second (always, so names show before the start).
local lastLabelSend = -math.huge
local function sendLabels()
	local now = os.clock()
	if now - lastLabelSend < 0.5 then
		return
	end
	lastLabelSend = now
	labels:update()
	LabelsEvent:FireAllClients(labels:list())
end

----------------------------------------------------------------------------
-- Match flow (phase 5)

-- Match remote, to everyone on every phase change and about once a second:
-- { phase, timeLeft, match, hostId, hostName, elapsed, hostOnlySpeed,
-- colonies = { {id, name, tiles} }, result? } where result
-- (only when phase == "ended") is { winner, winners, reason, winnerName,
-- standings = { {id, name, tiles, alive, bot, place} } } (top 10 + every player).
local lastMatchSend = -math.huge
sendMatch = function(plr: Player?)
	lastMatchSend = os.clock()
	local host = hostPlayer()
	local msg: { [string]: any } = {
		phase = phase,
		timeLeft = math.max(0, math.ceil(phaseLeft)),
		match = matchNumber,
		hostId = if host then idOf[host] else nil,
		hostName = if host then host.Name else nil,
		elapsed = math.floor(matchClock),
		hostOnlySpeed = Config.HostOnlySpeed ~= false,
		map = mapIndex,
		nextMap = pendingMap,
		colonies = (function()
			-- every living colony { id, name, tiles, spores, nutrients, bot, personality? }, biggest first
			local list: { any } = sim:topColonies(Config.MaxPlayers)
			for _, c in list do
				local b = bots.byId[c.id]
				if b then
					c.personality = b.personality
				end
			end
			return list
		end)(),
		landTiles = LAND_TILES,
	}
	if phase == "ended" and result then
		msg.result = {
			winner = result.winner,
			winners = result.winners,
			reason = result.reason,
			winnerName = if finalStandings then (function()
				for _, st in finalStandings do
					if st.id == result.winner then
						return st.name
					end
				end
				return "?"
			end)() else "?",
			standings = if finalStandings then Match.summary(finalStandings, 10) else {},
		}
	end
	if plr then
		MatchEvent:FireClient(plr, msg)
	else
		MatchEvent:FireAllClients(msg)
	end
end

-- Pacts remote, to each player: { allies, incoming, outgoing, parasites }
-- (id lists; parasites = { [tostring(id)] = seconds left }), on every change.
sendPacts = function()
	local parasites = sim:parasites()
	for id, plr in playerOfId do
		local mine = sim:pactsOf(id)
		Pacts:FireClient(plr, {
			allies = mine.allies,
			incoming = mine.incoming,
			outgoing = mine.outgoing,
			parasites = parasites,
			moods = bots:moodsFor(id), -- { [tostring(botId)] = -100..100 }
		})
	end
end

local function humansInServer(): number
	local n = 0
	for _ in playerOfId do
		n += 1
	end
	return n
end

local function allHumansPlanted(): boolean
	for id in playerOfId do
		local p = sim.players[id]
		if p and not p.spawned then
			return false
		end
	end
	return true
end

-- Everything that differs between two owner grids, as TileDelta buffers of
-- at most DIFF_CHUNK tiles each (a big winner can mean ~100k changed tiles;
-- smaller remotes arrive more smoothly).
local DIFF_CHUNK = 20000
local function gridDiff(old: buffer, new: buffer): { buffer }
	local changed = {}
	for i = 0, buffer.len(new) - 1 do
		if buffer.readu8(old, i) ~= buffer.readu8(new, i) then
			table.insert(changed, i)
		end
	end
	local out = {}
	for first = 1, #changed, DIFF_CHUNK do
		local n = math.min(DIFF_CHUNK, #changed - first + 1)
		local b = buffer.create(n * 5)
		for k = 0, n - 1 do
			local i = changed[first + k]
			buffer.writeu32(b, k * 5, i)
			buffer.writeu8(b, k * 5 + 4, buffer.readu8(new, i))
		end
		table.insert(out, b)
	end
	return out
end

-- Fresh world: new Sim and wild colonies, every player keeps their colony id
-- but starts unplanted. Clients get the change as one TileDelta plus fresh
-- Growths / Names / Rafts / Bombs, so they need no new snapshot.
local forceStart = false -- phase 7: the main menu asked for this match
local function newMatch()
	matchNumber += 1
	local old = sim
	local mapChanged = pendingMap ~= nil and pendingMap ~= mapIndex
	if mapChanged then
		mapIndex = pendingMap :: number
		WorldMap = loadMap(mapIndex)
	end
	pendingMap = nil
	sim = Sim.new(WorldMap, Config, (Config.Seed or 1) + matchNumber * 7919)
	if not mapChanged then
		-- Water never changes on one map: keep the sea caches.
		sim.seaComp = old.seaComp
		sim.seasAt = old.seasAt
		sim.pathCache = old.pathCache
		sim.pathCacheSize = old.pathCacheSize
	else
		TILE_COUNT = sim.width * sim.height
		LAND_TILES = Match.landTiles(sim)
		sim:seaComponentAt(0)
	end
	sim.tickCount = old.tickCount -- keeps TileDelta tick tags increasing for clients
	sim.graceTicks += sim.tickCount
	for id, plr in playerOfId do
		sim:addPlayer(id, plr.Name)
	end
	-- Phase 7: the main menu's settings (single player sliders / matchmaking)
	local settings = Menu.current()
	if settings then
		Extras.setDifficulty(settings.difficulty)
	end
	bots = Bots.new(sim, Config, if settings then settings.difficulty else nil)
	bots:spawnAll(if settings then settings.wild else (Config.BotCount or 0))
	labels = Labels.new(sim)
	worldEvents = WorldEvents.new(sim, Config, LAND_TILES, (Config.Seed or 1) + matchNumber * 104729)
	Extras.newMatch()
	ReplayServer.discard() -- phase 6: a match left without a winner keeps no replay
	debugSpores = {}
	debugNutrients = {}
	queue = {}
	result = nil
	finalStandings = nil
	started = false
	anyHumanEver = false
	matchClock = 0
	gameSpeed = if Sim.isValidSpeed(Config, Config.DefaultSpeed) then Config.DefaultSpeed else 1
	if settings and Sim.isValidSpeed(Config, settings.speed) then
		gameSpeed = settings.speed
	end
	sim:takeChanges() -- spawns of the new bots: covered by the diff below
	if mapChanged then
		-- Clients reload on this and fetch a fresh snapshot of the new map.
		ReplicatedStorage:SetAttribute("SporefallMap", MAPS[mapIndex].module)
	else
		for _, chunk in gridDiff(old.owner, sim.owner) do
			TileDelta:FireAllClients(chunk, sim.tickCount)
		end
	end
	Growths:FireAllClients(sim:growthsSnapshot())
	ConstructionEvent:FireAllClients({})
	Rafts:FireAllClients({})
	Bombs:FireAllClients({})
	broadcastNames()
	if humansInServer() > 0 and (forceStart or Menu.autoStart()) then
		phase = "germination"
		phaseLeft = Config.GerminationSeconds or 30
	else
		phase = "waiting" -- phase 7: local / hub servers go back to the main menu
		phaseLeft = 0
	end
	Menu.changed()
	sendPacts()
	sendMatch(nil)
	print(string.format("[Sporefall] match %d: %s", matchNumber, phase))
end

local function startPlaying()
	-- Anyone still unplanted gets a random spot.
	for id in playerOfId do
		local p = sim.players[id]
		if p and not p.spawned then
			local tile = Match.autoSpawnTile(sim, Config.AutoSpawnDistance)
			if tile >= 0 and sim:spawn(id, tile) then
				notify(id, "You were planted at a random spot", "info")
			end
		end
		if p and p.spawned then
			anyHumanEver = true
		end
	end
	-- Phase 7: empty player slots (matchmaking) or the rivals slider (single
	-- player) become stand-in bots now that every human has planted.
	local humans = 0
	for id in playerOfId do
		local p = sim.players[id]
		if p and p.spawned then
			humans += 1
		end
	end
	local fill = Menu.standIns(humans)
	if fill > 0 then
		local taken: { [string]: boolean } = {}
		for _, p in sim.players do
			taken[p.name] = true
		end
		local added = bots:addStandIns(Lobby.standInNames(fill, function()
			return sim:random()
		end, taken))
		if #added > 0 then
			broadcastNames()
			for id in playerOfId do
				notify(id, string.format("%d bot%s joined to fill the match", #added, if #added == 1 then "" else "s"), "info")
			end
		end
	end
	Extras.startPlaying()
	phase = "playing"
	phaseLeft = 0
	started = true
	matchClock = 0
	nextWinCheck = 1
	ReplayServer.start(sim, matchNumber, LAND_TILES) -- phase 6
	sendMatch(nil)
end

local function endMatch(res: Match.Result)
	result = res
	finalStandings = Match.standings(sim)
	phase = "ended"
	phaseLeft = Config.EndScreenSeconds or 15
	started = false
	sim.attacks = {} -- frozen; nothing spreads on the win screen
	ReplayServer.finish(sim, res) -- phase 6: becomes the last match's replay
	sendMatch(nil)
	print(string.format("[Sporefall] match %d won by %s (%s)", matchNumber, tostring(res.winner), res.reason))
end

local function updateMatch(dt: number)
	-- The host picked another map while waiting or planting: start over on it.
	if pendingMap ~= nil and (phase == "waiting" or phase == "germination") and os.clock() - pendingMapAt >= 1.2 then
		if pendingMap == mapIndex then
			pendingMap = nil
		else
			newMatch()
			return
		end
	end
	if phase == "waiting" then
		if humansInServer() > 0 and Menu.autoStart() then
			phase = "germination"
			phaseLeft = Config.GerminationSeconds or 30
			sendMatch(nil)
		end
	elseif phase == "germination" then
		if humansInServer() == 0 then
			phase = "waiting"
			sendMatch(nil)
			return
		end
		phaseLeft -= dt
		if allHumansPlanted() then
			phaseLeft = math.min(phaseLeft, Config.GerminationReadySeconds or 3)
		end
		if phaseLeft <= 0 then
			startPlaying()
		end
	elseif phase == "playing" then
		matchClock += dt
		if humansInServer() == 0 then
			newMatch() -- everyone left: start over (waiting)
			return
		end
		nextWinCheck -= dt
		if nextWinCheck <= 0 then
			nextWinCheck = 1
			local res = Extras.teamResult(LAND_TILES) or Match.check(sim, Config, LAND_TILES, matchClock, anyHumanEver)
			if res then
				endMatch(res)
				return
			end
		end
	elseif phase == "ended" then
		phaseLeft -= dt
		if phaseLeft <= 0 then
			newMatch()
		end
	end
	if os.clock() - lastWorldSend >= 1 then
		sendWorld()
	end
	if os.clock() - lastMatchSend >= 1 then
		sendMatch(nil)
		if phase == "playing" then
			sendPacts() -- moods drift every second
		end
	end
end

local MAX_STEPS_PER_FRAME = 20 -- enough for 5x speed (50 ticks/s) through frame hitches; avoids a death spiral
local accumulator = 0

RunService.Heartbeat:Connect(function(dt: number)
	updateMatch(dt)
	local tickLen = Config.TickSeconds / gameSpeed
	accumulator += dt
	local steps = 0
	while accumulator >= tickLen and steps < MAX_STEPS_PER_FRAME do
		accumulator -= tickLen
		steps += 1
		step()
	end
	if steps == MAX_STEPS_PER_FRAME then
		accumulator = 0
	end
	if steps > 0 then
		flush()
	end
	sendRafts(math.clamp(accumulator / tickLen, 0, 1))
	sendLabels()
	sendBombs(math.clamp(accumulator / tickLen, 0, 1))
	Extras.heartbeat(math.clamp(accumulator / tickLen, 0, 1))
end)

-- Phase 7: main menu, parties and matchmaking (src/server/MenuServer.luau).
Menu.init({
	net = net,
	getPhase = function()
		return phase
	end,
	hostPlayer = hostPlayer,
	startMatch = function(_settings: any)
		forceStart = true
		newMatch() -- reads Menu.current()
		forceStart = false
	end,
	abandon = function()
		newMatch()
	end,
	notice = function(plr: Player, text: string, kind: string)
		Notice:FireClient(plr, text, kind)
	end,
})

-- Players: connected last, so the match flow above exists when the first one arrives.
Players.PlayerAdded:Connect(onJoin)
for _, plr in Players:GetPlayers() do
	onJoin(plr)
end
