--!strict
-- Sporefall server: owns the one authoritative Sim, runs it on a fixed step,
-- validates player actions and streams tile changes to every client.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local WorldMap = require(Shared:WaitForChild("WorldMap"))
local Sim = require(Shared:WaitForChild("Sim"))
local Bots = require(Shared:WaitForChild("Bots"))
local Labels = require(Shared:WaitForChild("Labels"))

-- The game is a 2D map; nobody needs a character walking around.
Players.CharacterAutoLoads = false

local sim = Sim.new(WorldMap, Config, Config.Seed)
local TILE_COUNT = sim.width * sim.height

-- Wild colonies take ids from MaxPlayers downward; players take free ids from 1 up.
local bots = Bots.new(sim, Config)
local botCount = bots:spawnAll(Config.BotCount or 0)
print(string.format("[Sporefall] spawned %d wild colonies", botCount))
sim:seaComponentAt(0) -- build the sea map now, not in the first raft's tick
local labels = Labels.new(sim)

-- The match stays frozen (bots placed but idle) until a human plants a colony.
local started = false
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

net.Parent = ReplicatedStorage

----------------------------------------------------------------------------
-- Player ids and names

-- Every current colony's name (players: their Roblox username; wild
-- colonies: their country), keyed by tostring(id).
local function namesMap(): { [string]: string }
	return sim:namesMap()
end

local function broadcastNames()
	Names:FireAllClients(namesMap())
end

local idOf: { [Player]: number } = {}
local playerOfId: { [number]: Player } = {}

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
	sim:removePlayer(id)
	broadcastNames()
end

----------------------------------------------------------------------------
-- Actions: validated on arrival, queued, applied at the start of the next tick
-- so every change belongs to a numbered tick.

type QueuedAction = { id: number, kind: string, tile: number, share: number, growth: string? }

local queue: { QueuedAction } = {}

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

-- Current game speed (one of Config.SpeedOptions): ticks run TickSeconds / speed apart.
local gameSpeed = if Sim.isValidSpeed(Config, Config.DefaultSpeed) then Config.DefaultSpeed else 1

Action.OnServerEvent:Connect(function(plr: Player, kind: any, tileIndex: any, share: any)
	local id = idOf[plr]
	if not id then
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
		-- TODO phase 5 (multiplayer): make this host-only or a vote; for now
		-- any player may change it.
		if Sim.isValidSpeed(Config, tileIndex) and allowAction(plr) then
			gameSpeed = tileIndex
		end
		return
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

Players.PlayerAdded:Connect(function(plr)
	assignId(plr)
	Growths:FireClient(plr, sim:growthsSnapshot())
end)
for _, plr in Players:GetPlayers() do
	assignId(plr)
	Growths:FireClient(plr, sim:growthsSnapshot())
end

Players.PlayerRemoving:Connect(function(plr)
	buckets[plr] = nil
	raftBuckets[plr] = nil
	releaseId(plr)
end)

----------------------------------------------------------------------------
-- Fixed-step loop

local lastBoardTime = -math.huge

-- Sent once per frame that advanced the sim (not per tick, so 5x speed does
-- not multiply network traffic).
local function sendStats()
	-- Leaderboard: top 5 colonies by tiles, about once per real second (nil otherwise).
	local now = os.clock()
	local colonies = nil
	if now - lastBoardTime >= 1 then
		lastBoardTime = now
		colonies = sim:topColonies(5)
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
				started, -- 13: false until a human has planted a colony
				sim:attacksOf(id) -- 14: your attacks { target, spores, enemy } for the battle indicator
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

local function step()
	applyDebug()
	local actions = queue
	queue = {}
	for _, a in actions do
		if sim.players[a.id] then -- player may have left since queueing
			if a.kind == "spawn" then
				sim:spawn(a.id, a.tile)
				local p = sim.players[a.id]
				if p and p.spawned and not p.isBot then
					started = true
				end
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

	if not started then
		return -- frozen until the first human colony is planted
	end
	bots:tick()
	sim:tick()
end

-- Changes from every tick of a frame go out as one delta (the change log
-- holds each changed tile once, with its latest owner), tagged with the
-- latest tick.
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

local MAX_STEPS_PER_FRAME = 20 -- enough for 5x speed (50 ticks/s) through frame hitches; avoids a death spiral
local accumulator = 0

RunService.Heartbeat:Connect(function(dt: number)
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
end)
