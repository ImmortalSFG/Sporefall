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

-- The game is a 2D map; nobody needs a character walking around.
Players.CharacterAutoLoads = false

local sim = Sim.new(WorldMap, Config, Config.Seed)
local TILE_COUNT = sim.width * sim.height

-- Wild colonies take ids from MaxPlayers downward; players take free ids from 1 up.
local bots = Bots.new(sim, Config)
local botCount = bots:spawnAll(Config.BotCount or 0)
print(string.format("[Sporefall] spawned %d wild colonies", botCount))
sim:seaComponentAt(0) -- build the sea map now, not in the first raft's tick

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
local Rafts = Instance.new("RemoteEvent")
Rafts.Name = "Rafts"
Rafts.Parent = net

net.Parent = ReplicatedStorage

----------------------------------------------------------------------------
-- Player ids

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
			sim:addPlayer(id, plr.DisplayName)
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
	sim:removePlayer(id)
end

----------------------------------------------------------------------------
-- Actions: validated on arrival, queued, applied at the start of the next tick
-- so every change belongs to a numbered tick.

type QueuedAction = { id: number, kind: string, tile: number, share: number, growth: string? }

local queue: { QueuedAction } = {}

local RATE_PER_SECOND = 10
local BURST = 10
local buckets: { [Player]: { tokens: number, last: number } } = {}

local function allowAction(plr: Player): boolean
	local now = os.clock()
	local b = buckets[plr]
	if not b then
		b = { tokens = BURST, last = now }
		buckets[plr] = b
	end
	b.tokens = math.min(BURST, b.tokens + (now - b.last) * RATE_PER_SECOND)
	b.last = now
	if b.tokens < 1 then
		return false
	end
	b.tokens -= 1
	return true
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
	if kind == "speed" then
		-- Action("speed", speedValue): tileIndex carries the speed multiplier.
		-- TODO phase 5 (multiplayer): make this host-only or a vote; for now
		-- any player may change it.
		if Sim.isValidSpeed(Config, tileIndex) and allowAction(plr) then
			gameSpeed = tileIndex
		end
		return
	end
	if kind ~= "spawn" and kind ~= "attack" and kind ~= "build" and kind ~= "raft" then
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
	end
	if not allowAction(plr) then
		return
	end
	table.insert(queue, { id = id, kind = kind, tile = tileIndex, share = s, growth = growth })
end)

GetSnapshot.OnServerInvoke = function(plr: Player)
	local id = assignId(plr)
	-- Extra 5th value: the tick this snapshot belongs to, so the client can
	-- drop deltas it queued before the snapshot arrived. 6th: every growth.
	return sim.width, sim.height, sim:snapshot(), id, sim.tickCount, sim:growthsSnapshot()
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
				gameSpeed
			)
		end
	end
end

local function step()
	local actions = queue
	queue = {}
	for _, a in actions do
		if sim.players[a.id] then -- player may have left since queueing
			if a.kind == "spawn" then
				sim:spawn(a.id, a.tile)
			elseif a.kind == "build" then
				sim:build(a.id, a.tile, a.growth :: string)
			elseif a.kind == "raft" then
				sim:raft(a.id, a.tile, a.share)
			else
				sim:attack(a.id, a.tile, a.share)
			end
		end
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
	if sim:takeGrowthsChanged() then
		Growths:FireAllClients(sim:growthsSnapshot())
	end
	sendStats()
end

-- Rafts go out every frame while any is at sea (positions interpolated
-- between ticks, so they glide), then one empty list when the last lands.
local raftsActive = false
local function sendRafts(alpha: number)
	if #sim.rafts > 0 then
		raftsActive = true
		Rafts:FireAllClients(sim:raftsSnapshot(alpha))
	elseif raftsActive then
		raftsActive = false
		Rafts:FireAllClients({})
	end
end

local MAX_STEPS_PER_FRAME = 12 -- enough for 5x speed at 60 fps hitches; avoids a death spiral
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
end)
