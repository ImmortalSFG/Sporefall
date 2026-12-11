--!strict
-- Sporefall wild colonies: simple AI colonies that share the map with players.
--
-- Pure Luau, no Roblox APIs and no requires: the Sim instance and Config are
-- passed in (Bots.new(sim, config)), so it runs in the luau CLI test too.
-- All randomness goes through sim:random(), so bots are deterministic.

local WATER = 255
local NEUTRAL = 0
local MAX_BORDER = 32 -- remembered border tiles per bot

export type Personality = "aggressive" | "greedy" | "turtle"

export type Bot = {
	id: number,
	personality: Personality,
	threshold: number, -- act once spores >= this share of the cap
	share: number, -- share of spores sent per attack
	avoidRatio: number, -- skip colonies denser than this * our own spore density
	enemyBias: number, -- chance to hit a weak colony even while neutral land is left
	nextThink: number,
	border: { number }, -- own tiles last seen touching something else
}

local Bots = {}
Bots.__index = Bots

export type BotsState = typeof(setmetatable({} :: { sim: any, config: any, list: { Bot } }, Bots))

function Bots.new(sim: any, config: any): BotsState
	return setmetatable({ sim = sim, config = config, list = {} }, Bots)
end

----------------------------------------------------------------------------
-- Names

local GLOW = {
	"Glow", "Gloom", "Moss", "Damp", "Rot", "Mire", "Bog", "Dusk", "Pale", "Velvet",
	"Ash", "Murk", "Spore", "Hush", "Ember", "Frost", "Silt", "Lichen", "Dew", "Ink",
}
local CAP = { "cap", "gill", "stalk", "veil", "bloom", "puff", "crown", "root", "shelf", "thread" }
local PLACE = {
	"Hollow", "Grove", "Mound", "Deep", "Bower", "Warren", "Fen", "Barrow", "Glade", "Burrow",
	"Thicket", "Sink", "Undergrowth", "Rest", "Reach",
}
local COLOR = { "Blue", "Black", "White", "Amber", "Violet", "Grey", "Red", "Gold", "Green", "Ochre" }
local ROT = { "Rot", "Mould", "Mycel", "Spore", "Blight", "Mildew", "Fuzz", "Bloom" }
local GROUP = { "Kin", "Brood", "Choir", "Court", "Circle", "Swarm", "Clan", "Host", "Throng", "Coven" }

local function pick(sim: any, list: { string }): string
	return list[math.floor(sim:random() * #list) + 1]
end

local function makeName(sim: any): string
	local r = sim:random()
	if r < 0.45 then
		return pick(sim, GLOW) .. pick(sim, CAP) .. " " .. pick(sim, PLACE) -- "Glowcap Hollow"
	elseif r < 0.8 then
		return pick(sim, COLOR) .. " " .. pick(sim, ROT) .. " " .. pick(sim, GROUP) -- "Blue Rot Kin"
	else
		return "The " .. pick(sim, GLOW) .. pick(sim, CAP) .. " " .. pick(sim, GROUP) -- "The Mossgill Court"
	end
end

----------------------------------------------------------------------------
-- Spawning

local function between(sim: any, lo: number, hi: number): number
	return lo + (hi - lo) * sim:random()
end

local function makeBot(sim: any, id: number, period: number, k: number): Bot
	local r = sim:random()
	local b: Bot
	if r < 0.3 then
		b = {
			id = id,
			personality = "aggressive",
			threshold = between(sim, 0.3, 0.45),
			share = between(sim, 0.35, 0.5),
			avoidRatio = 1.5,
			enemyBias = 0.3,
			nextThink = 0,
			border = {},
		}
	elseif r < 0.75 then
		b = {
			id = id,
			personality = "greedy",
			threshold = between(sim, 0.45, 0.6),
			share = between(sim, 0.25, 0.4),
			avoidRatio = 1.0,
			enemyBias = 0.05,
			nextThink = 0,
			border = {},
		}
	else
		b = {
			id = id,
			personality = "turtle",
			threshold = between(sim, 0.6, 0.75),
			share = between(sim, 0.2, 0.3),
			avoidRatio = 0.5,
			enemyBias = 0,
			nextThink = 0,
			border = {},
		}
	end
	-- Stagger first decisions so bots do not all think on the same tick.
	b.nextThink = sim.tickCount + 1 + (k % period)
	return b
end

-- Squared tile distance, wrapping east-west.
local function dist2(sim: any, i: number, j: number): number
	local w = sim.width
	local xi, xj = i % w, j % w
	local dx = math.abs(xi - xj)
	dx = math.min(dx, w - dx)
	local dy = i // w - j // w
	return dx * dx + dy * dy
end

-- Spawn up to `count` wild colonies on random land, spread apart. Ids count
-- down from config.MaxPlayers, skipping ids already in use. Returns how many spawned.
function Bots.spawnAll(self: BotsState, count: number): number
	local sim, cfg = self.sim, self.config
	local n = sim.width * sim.height
	local period = cfg.BotThinkTicks
	local minDist = cfg.BotMinSpawnDistance
	local spawns: { number } = {}
	local usedNames: { [string]: boolean } = {}
	for _, p in sim.players do
		usedNames[p.name] = true
	end
	local id = cfg.MaxPlayers
	local spawned = 0
	local tries = 0
	while spawned < count and id >= 1 do
		if sim.players[id] then
			id -= 1
			continue
		end
		local i = math.floor(sim:random() * n)
		local ok = sim:ownerAt(i) == NEUTRAL
		if ok then
			for _, s in spawns do
				if dist2(sim, i, s) < minDist * minDist then
					ok = false
					break
				end
			end
		end
		if not ok then
			tries += 1
			if tries > 4000 then
				-- Crowded map: relax the spacing rather than give up.
				minDist = math.floor(minDist * 0.7)
				tries = 0
				if minDist < 1 then
					break
				end
			end
			continue
		end
		local name = makeName(sim)
		for _ = 1, 10 do
			if not usedNames[name] then
				break
			end
			name = makeName(sim)
		end
		usedNames[name] = true
		sim:addPlayer(id, name, true)
		if sim:spawn(id, i) then
			table.insert(spawns, i)
			table.insert(self.list, makeBot(sim, id, period, spawned))
			spawned += 1
			id -= 1
		else
			sim.players[id] = nil
		end
	end
	return spawned
end

----------------------------------------------------------------------------
-- Thinking

-- Look around a sample of our tiles. Returns the neighbour owner codes in the
-- order first seen, and one tile of each.
local function scanNeighbours(sim: any, cfg: any, b: Bot): ({ number }, { [number]: number })
	local id = b.id
	local owners: { number } = {}
	local tileOf: { [number]: number } = {}
	local newBorder: { number } = {}
	local seenBorder: { [number]: boolean } = {}

	local function look(i: number)
		if seenBorder[i] or sim:ownerAt(i) ~= id then
			return
		end
		local l, r, u, d = sim:neighbors(i)
		local touches = false
		for _, nb in { l, r, u, d } do
			if nb >= 0 then
				local o = sim:ownerAt(nb)
				if o ~= WATER and o ~= id then
					touches = true
					if tileOf[o] == nil then
						tileOf[o] = nb
						table.insert(owners, o)
					end
				end
			end
		end
		if touches and #newBorder < MAX_BORDER then
			seenBorder[i] = true
			table.insert(newBorder, i)
		end
	end

	for _, i in b.border do
		look(i)
	end
	for _ = 1, cfg.BotBorderSamples do
		local i = sim:randomTileOf(id)
		if i < 0 then
			break
		end
		look(i)
	end
	b.border = newBorder
	return owners, tileOf
end

local function think(self: BotsState, b: Bot)
	local sim = self.sim
	local p = sim.players[b.id]
	if not p or not p.alive or p.tiles == 0 then
		return
	end
	if p.spores < sim:sporeCap(p) * b.threshold then
		return
	end
	local owners, tileOf = scanNeighbours(sim, self.config, b)
	if #owners == 0 then
		return
	end

	-- Weakest neighbouring colony we are not scared of.
	local myDensity = p.spores / p.tiles
	local weakest, weakestDensity = -1, math.huge
	for _, o in owners do
		if o ~= NEUTRAL then
			local d = sim.players[o]
			if d and d.alive and d.tiles > 0 then
				local density = d.spores / d.tiles
				if density <= myDensity * b.avoidRatio and density < weakestDensity then
					weakest, weakestDensity = o, density
				end
			end
		end
	end

	local neutralTile = tileOf[NEUTRAL]
	if neutralTile ~= nil and not (weakest >= 0 and sim:random() < b.enemyBias) then
		sim:attack(b.id, neutralTile, b.share)
	elseif weakest >= 0 then
		sim:attack(b.id, tileOf[weakest], b.share)
	end
end

-- Call once per tick, before sim:tick().
function Bots.tick(self: BotsState)
	local sim = self.sim
	local t = sim.tickCount
	local period = self.config.BotThinkTicks
	for _, b in self.list do
		if t >= b.nextThink then
			b.nextThink = t + period + math.floor(sim:random() * (period // 2 + 1))
			think(self, b)
		end
	end
end

return Bots
