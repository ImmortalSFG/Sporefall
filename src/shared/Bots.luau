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
	growthWeights: { [string]: number }, -- how much this bot likes each growth kind
	thinks: number, -- decisions so far (spending is checked every few)
	coast: number, -- an own coastal tile seen recently (-1 = none)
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
			growthWeights = {},
			thinks = 0,
			coast = -1,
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
			growthWeights = {},
			thinks = 0,
			coast = -1,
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
			growthWeights = {},
			thinks = 0,
			coast = -1,
		}
	end
	-- Growth preferences: turtles wall up, greedy colonies grow and trade.
	if b.personality == "aggressive" then
		b.growthWeights = { fruiting = 0.55, wall = 0.25, dock = 0.2 }
	elseif b.personality == "greedy" then
		b.growthWeights = { fruiting = 0.45, wall = 0.15, dock = 0.4 }
	else
		b.growthWeights = { fruiting = 0.3, wall = 0.6, dock = 0.1 }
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

-- Land tiles per country, from the sim's country buffer: { [countryIdx]: { tile } }.
local function tilesByCountry(sim: any): { [number]: { number } }
	local out: { [number]: { number } } = {}
	for i = 0, sim.width * sim.height - 1 do
		if sim:ownerAt(i) == NEUTRAL then
			local c = sim:countryIndexAt(i)
			if c > 0 and sim.countries[c] then
				local list = out[c]
				if not list then
					list = {}
					out[c] = list
				end
				table.insert(list, i)
			end
		end
	end
	return out
end

-- Of `samples` random neutral tiles from `list`, the one farthest from every
-- spawn so far. Returns tile, squared distance to the nearest spawn (or -1, 0).
local function farthestTile(sim: any, list: { number }, spawns: { number }, samples: number): (number, number)
	local best, bestD = -1, -1
	for _ = 1, samples do
		local i = list[math.floor(sim:random() * #list) + 1]
		if sim:ownerAt(i) == NEUTRAL then
			local d = math.huge
			for _, s in spawns do
				d = math.min(d, dist2(sim, i, s))
			end
			if d > bestD then
				best, bestD = i, d
			end
		end
	end
	return best, bestD
end

-- Centroid of a tile list (circular mean in x, because the map wraps).
local function centroid(sim: any, list: { number }): (number, number)
	local w = sim.width
	local sx, sy, cy = 0, 0, 0
	for _, i in list do
		local a = (i % w) / w * 2 * math.pi
		sx += math.cos(a)
		sy += math.sin(a)
		cy += i // w
	end
	local ang = math.atan2(sy, sx)
	if ang < 0 then
		ang += 2 * math.pi
	end
	return ang / (2 * math.pi) * w, cy / #list
end

-- "North", "East", ... for tile i relative to a country's centroid.
local function regionOf(sim: any, i: number, cx: number, cy: number): string
	local w = sim.width
	local dx = (i % w) - cx
	if dx > w / 2 then
		dx -= w
	elseif dx < -w / 2 then
		dx += w
	end
	local dy = (i // w) - cy -- y grows southwards
	if math.abs(dx) < 3 and math.abs(dy) < 3 then
		return "Central"
	end
	if math.abs(dx) >= math.abs(dy) then
		return if dx > 0 then "East" else "West"
	end
	return if dy > 0 then "South" else "North"
end

-- Spawn up to `count` wild colonies, spread apart, ids counting down from
-- config.MaxPlayers (skipping ids in use). With country data on the map:
-- one colony per country, biggest countries first, named after the country;
-- then extra colonies in big countries ("North Russia"); then random land
-- with fungal names. Returns how many spawned.
function Bots.spawnAll(self: BotsState, count: number): number
	local sim, cfg = self.sim, self.config
	local n = sim.width * sim.height
	local period = cfg.BotThinkTicks
	local spawns: { number } = {}
	local usedNames: { [string]: boolean } = {}
	for _, p in sim.players do
		usedNames[p.name] = true
	end
	local id = cfg.MaxPlayers
	local spawned = 0

	-- Try to start a colony called `name` at tile i. Returns true on success.
	local function place(i: number, name: string): boolean
		while id >= 1 and sim.players[id] do
			id -= 1
		end
		if id < 1 then
			return false
		end
		sim:addPlayer(id, name, true)
		if sim:spawn(id, i) then
			usedNames[name] = true
			table.insert(spawns, i)
			table.insert(self.list, makeBot(sim, id, period, spawned))
			spawned += 1
			id -= 1
			return true
		end
		sim.players[id] = nil
		return false
	end

	-- 1. One colony per country, biggest first.
	local byCountry = tilesByCountry(sim)
	local order: { number } = {}
	for c, list in byCountry do
		if #list >= (cfg.BotMinCountryTiles or 30) and not usedNames[sim.countries[c]] then
			table.insert(order, c)
		end
	end
	table.sort(order, function(a: number, b: number)
		local na, nb = #byCountry[a], #byCountry[b]
		if na ~= nb then
			return na > nb
		end
		return a < b
	end)
	local minDist = cfg.BotMinSpawnDistance
	local pending = order
	while spawned < count and #pending > 0 and minDist >= 3 do
		local deferred: { number } = {}
		for _, c in pending do
			if spawned >= count then
				break
			end
			local i, d = farthestTile(sim, byCountry[c], spawns, 24)
			if i >= 0 and d >= minDist * minDist and place(i, sim.countries[c]) then
				continue
			end
			table.insert(deferred, c)
		end
		pending = deferred
		minDist = math.floor(minDist * 0.7) -- crowded (Europe): relax spacing and retry
	end

	-- 2. Extra colonies in the biggest countries, named by region.
	if spawned < count and #order > 0 then
		minDist = cfg.BotMinSpawnDistance
		local centres: { [number]: { number } } = {}
		while spawned < count and minDist >= 3 do
			local placedAny = false
			for _, c in order do
				if spawned >= count then
					break
				end
				local list = byCountry[c]
				if #list < 4 * (cfg.BotMinCountryTiles or 30) then
					break -- order is by size, so the rest are small too
				end
				local i, d = farthestTile(sim, list, spawns, 32)
				if i >= 0 and d >= minDist * minDist then
					local ce = centres[c]
					if not ce then
						local cx, cy = centroid(sim, list)
						ce = { cx, cy }
						centres[c] = ce
					end
					local name = regionOf(sim, i, ce[1], ce[2]) .. " " .. sim.countries[c]
					if not usedNames[name] and place(i, name) then
						placedAny = true
					end
				end
			end
			if not placedAny then
				minDist = math.floor(minDist * 0.7)
			end
		end
	end

	-- 3. Random land with fungal names.
	minDist = cfg.BotMinSpawnDistance
	local tries = 0
	while spawned < count and id >= 1 do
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
		place(i, name)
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

-- Spend nutrients on a growth: pick a kind by personality, upgrade one we
-- have or find a few candidate tiles (a handful of samples, no grid scans).
local function maybeBuild(self: BotsState, b: Bot, p: any)
	local sim, cfg = self.sim, self.config
	local order = cfg.GrowthOrder
	if not order or not cfg.Growths then
		return
	end
	local r = sim:random()
	local kind = order[#order]
	for _, k in order do
		local wgt = b.growthWeights[k] or 0
		if r < wgt then
			kind = k
			break
		end
		r -= wgt
	end
	if p.nutrients < sim:growthCost(b.id, kind) then
		return -- saving up
	end
	-- Upgrade an existing growth of that kind half the time.
	if sim:random() < 0.5 then
		for _, g in p.growths do
			if g.kind == kind and sim:canBuild(b.id, g.tile, kind) then
				sim:build(b.id, g.tile, kind)
				return
			end
		end
	end
	local function try(i: number): boolean
		return i >= 0 and sim:canBuild(b.id, i, kind) and sim:build(b.id, i, kind)
	end
	if kind == "wall" then
		-- On the border, where the fighting is.
		for _ = 1, 6 do
			if #b.border == 0 then
				break
			end
			if try(b.border[math.floor(sim:random() * #b.border) + 1]) then
				return
			end
		end
	elseif kind == "dock" then
		if b.coast >= 0 and try(b.coast) then
			return
		end
		for _ = 1, 12 do
			local i = sim:randomTileOf(b.id)
			if i >= 0 and sim:isCoastal(i) then
				b.coast = i
				if try(i) then
					return
				end
			end
		end
		return
	end
	for _ = 1, 6 do
		if try(sim:randomTileOf(b.id)) then
			return
		end
	end
end

-- Blocked on land (or an island): ship spores to a nearby coast from a dock.
local function maybeRaft(self: BotsState, b: Bot, p: any)
	local sim = self.sim
	if sim:raftCount(b.id) > 0 then
		return
	end
	local dock = -1
	for _, g in p.growths do
		if g.kind == "dock" then
			dock = g.tile
			break
		end
	end
	if dock < 0 then
		return
	end
	local w, h = sim.width, sim.height
	local dx0, dy0 = dock % w, dock // w
	local myDensity = p.spores / math.max(1, p.tiles)
	for _ = 1, 24 do
		local x = (dx0 + math.floor(sim:random() * 81) - 40) % w
		local y = dy0 + math.floor(sim:random() * 51) - 25
		if y >= 0 and y < h then
			local i = y * w + x
			local o = sim:ownerAt(i)
			if o ~= WATER and o ~= b.id and sim:isCoastal(i) then
				local ok = o == NEUTRAL
				if not ok then
					local d = sim.players[o]
					ok = d ~= nil and d.tiles > 0 and d.spores / d.tiles <= myDensity * b.avoidRatio
				end
				if ok and sim:raft(b.id, i, b.share, self.config.BotRaftMaxSearch) then
					return
				end
			end
		end
	end
end

local function think(self: BotsState, b: Bot)
	local sim = self.sim
	local p = sim.players[b.id]
	if not p or not p.alive or p.tiles == 0 then
		return
	end
	b.thinks += 1
	if b.thinks % 3 == 0 and p.growths then
		maybeBuild(self, b, p)
	end
	if p.spores < sim:sporeCap(p) * b.threshold then
		return
	end
	local owners, tileOf = scanNeighbours(sim, self.config, b)
	if #owners == 0 then
		maybeRaft(self, b, p)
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
	else
		maybeRaft(self, b, p) -- only strong neighbours left: try the sea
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
