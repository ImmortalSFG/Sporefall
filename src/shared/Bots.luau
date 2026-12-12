--!strict
-- Sporefall wild colonies: simple AI colonies that share the map with players.
--
-- Pure Luau, no Roblox APIs and no requires: the Sim instance and Config are
-- passed in (Bots.new(sim, config)), so it runs in the luau CLI test too.
-- All randomness goes through sim:random(), so bots are deterministic.
--
-- Phase 6: bots use the whole toolkit through the same public Sim / Fleet
-- calls player actions use (sim:build, sim:launch, sim:raft, fleet:build,
-- fleet:order, fleet:retreat): Blight Pits and weapons, Spore Nets when
-- bombed, smarter naval invasions, Sporeships and Hyphal Nodes. How well
-- (and whether) they do so is set by the host-picked difficulty
-- (Config.BotDifficulties, bots:setDifficulty). Attach the match's Fleet
-- with bots:setFleet(fleet) so they also steer their ships.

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
	-- Phase 6
	weaponMul: number, -- personality scale on launch chance
	lastThink: number,
	neighbours: { number }, -- colonies seen on the border at the last scan
	threatAt: number, -- tick a threat was last noticed
	threatFrom: number, -- who (attacker, bomber or raider), 0 = none
	bombedAt: number,
	nextLaunch: number,
	nextRaft: number,
	shipNext: { [number]: number }, -- ship id -> tick it may get a new order
	launches: number,
	invasions: number,
}

local Bots = {}
Bots.__index = Bots

export type BotsState = typeof(setmetatable(
	{} :: {
		sim: any,
		config: any,
		list: { Bot },
		-- Mood of each wild colony toward each player colony, -100 (hostile) .. 100 (friendly).
		moods: { [number]: { [number]: number } },
		byId: { [number]: Bot },
		lastAsk: { [number]: number }, -- bot -> tick it last asked someone for a pact
		diffName: string,
		diff: any, -- the knobs of the current difficulty (see diffOf)
		fleet: any, -- the match's Fleet (nil: bots don't steer ships; Fleet's own stepBots builds some)
		world: any, -- shared per-tick view (attacks, bombs, rafts, leader), see refreshWorld
		landTiles: number, -- land tiles on the map (counted on first need)
	},
	Bots
))

----------------------------------------------------------------------------
-- Difficulty (Config.BotDifficulties). Missing knobs fall back to these
-- (Easy-like: the pre-phase-6 behaviour, no weapons).

local DIFF_DEFAULTS = {
	thinkMul = 1, -- x BotThinkTicks between decisions
	buildEvery = 3, -- decisions between growth purchases
	react = 0, -- chance to notice an attack / bomb / raid on a decision
	smart = 0, -- 0..1 targeting smartness
	weapons = false,
	weaponEvery = 6, -- decisions between weapon checks
	launchChance = 0, -- chance to launch when a pit slot and a target are ready
	launchGapSeconds = 60, -- at least this long between one bot's launches
	maxPits = 0, -- Blight Pit levels wanted
	pitMinTiles = 600, -- only colonies this big build pits
	reserve = 1.5, -- build a pit only with this many Wither Pods' worth left over
	maxNets = 0, -- Spore Net levels built when bombed
	navalSmart = false, -- score coasts instead of taking the first that will do
	raftCooldownSeconds = 0,
	maxRafts = 1,
	shipMode = "basic", -- "basic": a few ships, no orders; "smart": built and steered
	shipEvery = 5,
	maxShips = 2,
	shipMargin = 2, -- build a ship with this x its cost in the bank
	shipMinTiles = 300,
	shipRetreat = 0, -- send ships home to heal below this hp share (0: Fleet's own 35%)
	nodes = false, -- Hyphal Nodes
	regrowthBonus = 0, -- extra share of regrowth (Brutal only)
	incomeBonus = 0, -- extra share of land income (Brutal only)
}

local function diffOf(cfg: any, key: any): (string, any)
	local order = cfg.BotDifficultyOrder or { "Easy", "Normal", "Hard", "Brutal" }
	local name: string
	if type(key) == "number" then
		name = order[key] or order[cfg.BotDefaultDifficulty or 2] or "Normal"
	elseif type(key) == "string" then
		name = key
	else
		name = order[cfg.BotDefaultDifficulty or 2] or "Normal"
	end
	local defs = cfg.BotDifficulties or {}
	local src = defs[name]
	if not src then
		name = "Easy"
		src = defs.Easy or {}
	end
	local d = table.clone(DIFF_DEFAULTS)
	for k, v in src do
		d[k] = v
	end
	return name, d
end
Bots.difficultyOf = diffOf

function Bots.new(sim: any, config: any, difficulty: any?): BotsState
	local name, d = diffOf(config, difficulty)
	return setmetatable({
		sim = sim,
		config = config,
		list = {},
		moods = {},
		byId = {},
		lastAsk = {},
		diffName = name,
		diff = d,
		fleet = nil,
		world = { tick = -1, nextLeader = 0, attackers = {}, bombed = {}, rafted = {}, leader = 0, leaderTiles = 0, alarm = false },
		landTiles = 0,
	}, Bots)
end

-- Pick the difficulty by name ("Normal") or index into BotDifficultyOrder.
function Bots.setDifficulty(self: BotsState, key: any)
	self.diffName, self.diff = diffOf(self.config, key)
end

function Bots.difficulty(self: BotsState): string
	return self.diffName
end

-- Let the bots build and steer Sporeships of this Fleet (Fleet's own
-- simple bot ship building then stands down).
function Bots.setFleet(self: BotsState, fleet: any)
	self.fleet = fleet
	if fleet then
		fleet.botsManaged = true
	end
end

----------------------------------------------------------------------------
-- Spawning

local function between(sim: any, lo: number, hi: number): number
	return lo + (hi - lo) * sim:random()
end

local function makeBot(sim: any, id: number, period: number, k: number): Bot
	local r = sim:random()
	local b: any -- the phase 6 fields are filled in below
	if r < 0.3 then
		b = {
			id = id,
			personality = "aggressive",
			threshold = between(sim, 0.4, 0.5), -- around the regrowth peak (Config.OptimalFill)
			share = between(sim, 0.3, 0.45),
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
	b.weaponMul = if b.personality == "aggressive" then 1.3 elseif b.personality == "greedy" then 1 else 0.5
	b.lastThink = sim.tickCount
	b.neighbours = {}
	b.threatAt = -math.huge
	b.threatFrom = 0
	b.bombedAt = -math.huge
	b.nextLaunch = 0
	b.nextRaft = 0
	b.shipNext = {}
	b.launches = 0
	b.invasions = 0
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

-- Land tiles on the map (anything not water).
local function countLand(sim: any): number
	local n = 0
	for i = 0, sim.width * sim.height - 1 do
		if sim:ownerAt(i) ~= WATER then
			n += 1
		end
	end
	return n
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

-- Spawn up to `count` wild colonies, at most one per country, each named
-- exactly after its country and started inside it: biggest countries first
-- (those with at least BotMinCountryTiles land tiles), spread apart by
-- BotMinSpawnDistance (relaxed in crowded regions). Ids count down from
-- config.MaxPlayers (skipping ids in use). With fewer eligible countries
-- (or a map without countries) fewer colonies spawn. Returns how many.
function Bots.spawnAll(self: BotsState, count: number): number
	local sim, cfg = self.sim, self.config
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
			local bot = makeBot(sim, id, period, spawned)
			table.insert(self.list, bot)
			self.byId[id] = bot
			spawned += 1
			id -= 1
			return true
		end
		sim.players[id] = nil
		return false
	end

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
			local name = sim.countries[c]
			if usedNames[name] then
				continue -- two map entries with one name: still one colony
			end
			local i, d = farthestTile(sim, byCountry[c], spawns, 24)
			if i >= 0 and d >= minDist * minDist and place(i, name) then
				continue
			end
			table.insert(deferred, c)
		end
		pending = deferred
		minDist = math.floor(minDist * 0.7) -- crowded (Europe): relax spacing and retry
	end
	self.landTiles = math.max(1, countLand(sim)) -- now (frozen map), not on a playing tick
	return spawned
end

-- Phase 7: stand-in bots for empty player slots (and the single player
-- "rivals" slider). They play like any wild colony but are not tied to a
-- country: each is planted on a random neutral land tile, as far from every
-- colony as `samples` random picks allow, and is aggressive or greedy (no
-- turtles: they stand in for players). Returns the ids added.
function Bots.addStandIns(self: BotsState, names: { string }, samples: number?): { number }
	local sim, cfg = self.sim, self.config
	local w, h = sim.width, sim.height
	local added: { number } = {}
	-- every planted colony's tiles, sampled, to keep away from
	local others: { number } = {}
	for _, p in sim.players do
		if p.spawned and p.alive and p.tileList and #p.tileList > 0 then
			table.insert(others, p.tileList[1])
			table.insert(others, p.tileList[math.max(1, #p.tileList // 2)])
		end
	end
	local id = cfg.MaxPlayers
	for k, name in names do
		while id >= 1 and sim.players[id] do
			id -= 1
		end
		if id < 1 then
			break
		end
		local best, bestD = -1, -1
		for _ = 1, samples or 300 do
			local i = math.floor(sim:random() * w * h)
			if sim:ownerAt(i) == NEUTRAL then
				local d = math.huge
				for _, o in others do
					d = math.min(d, dist2(sim, i, o))
				end
				if d > bestD then
					best, bestD = i, d
				end
			end
		end
		if best < 0 then
			break
		end
		sim:addPlayer(id, name, true)
		if sim:spawn(id, best) then
			local bot = makeBot(sim, id, cfg.BotThinkTicks, #self.list + k)
			if bot.personality == "turtle" then
				bot.personality = "aggressive"
				bot.growthWeights = { fruiting = 0.55, wall = 0.25, dock = 0.2 }
				bot.weaponMul = 1.3
				bot.avoidRatio = 1.5
				bot.enemyBias = 0.3
			end
			(bot :: any).standIn = true
			table.insert(self.list, bot)
			self.byId[id] = bot
			table.insert(others, best)
			table.insert(added, id)
			id -= 1
		else
			sim.players[id] = nil
		end
	end
	if self.landTiles == 0 then
		self.landTiles = math.max(1, countLand(sim))
	end
	return added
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

----------------------------------------------------------------------------
-- Shared view of the world, rebuilt at most once a tick (only on ticks where
-- some bot thinks): who is attacking / bombing / rafting whom, and the
-- leader (every 10 ticks). Keeps each bot's decision cheap with ~190 bots.

local function refreshWorld(self: BotsState): any
	local sim = self.sim
	local w = self.world
	local t = sim.tickCount
	if w.tick == t then
		return w
	end
	w.tick = t
	local att: { [number]: { [number]: number } } = {}
	for _, a in sim.attacks do
		local tg = a.target
		if tg ~= NEUTRAL and tg ~= a.attacker then
			local m = att[tg]
			if not m then
				m = {}
				att[tg] = m
			end
			m[a.attacker] = (m[a.attacker] or 0) + a.spores
		end
	end
	w.attackers = att
	local bombed: { [number]: number } = {}
	for _, bm in sim.bombs do
		local o = sim:ownerAt(bm.dst)
		if o >= 1 and o <= 250 and o ~= bm.owner then
			bombed[o] = bm.owner
		end
	end
	w.bombed = bombed
	local rafted: { [number]: any } = {}
	for _, r in sim.rafts do
		if r.kind == "raft" then
			local o = sim:ownerAt(r.dest)
			if o >= 1 and o <= 250 and o ~= r.owner then
				rafted[o] = r
			end
		end
	end
	w.rafted = rafted
	if t >= w.nextLeader then
		w.nextLeader = t + 10
		if self.landTiles <= 0 then
			self.landTiles = math.max(1, countLand(sim))
		end
		local best, bt = 0, 0
		for id, p in sim.players do
			if p.alive and p.tiles > bt then
				best, bt = id, p.tiles
			end
		end
		w.leader, w.leaderTiles = best, bt
		w.alarm = best > 0 and bt / self.landTiles >= (self.config.BotLeaderAlarmShare or 0.45)
	end
	return w
end

-- Is colony o fair game for bot b (alive, not allied / teammate, not
-- shielded, and not a player the bot likes)?
local function rival(self: BotsState, b: Bot, o: number): boolean
	if o < 1 or o > 250 or o == b.id then
		return false
	end
	local sim = self.sim
	local d = sim.players[o]
	if not d or not d.alive or d.tiles <= 0 then
		return false
	end
	if sim:isAllied(b.id, o) or sim:isShielded(o) then
		return false
	end
	return self:mood(b.id, o) < (self.config.MoodFriendly or 40)
end

-- An own tile (dx, dy) away from tile i, or -1.
local function offsetTile(sim: any, i: number, dx: number, dy: number): number
	local w = sim.width
	local y = i // w + dy
	if y < 0 or y >= sim.height then
		return -1
	end
	return y * w + (i % w + dx) % w
end

-- An own tile whose four neighbours are own land too (a few samples), or -1.
local function interiorTile(sim: any, id: number, tries: number): number
	for _ = 1, tries do
		local i = sim:randomTileOf(id)
		if i < 0 then
			return -1
		end
		local l, r, u, d = sim:neighbors(i)
		if sim:ownerAt(l) == id and sim:ownerAt(r) == id and u >= 0 and sim:ownerAt(u) == id and d >= 0 and sim:ownerAt(d) == id then
			return i
		end
	end
	return -1
end

-- Try to build `kind` on tiles around tile c (random offsets up to `spread`).
local function buildNear(self: BotsState, b: Bot, c: number, kind: string, spread: number, tries: number): boolean
	local sim = self.sim
	for _ = 1, tries do
		local dx = math.floor((sim:random() * 2 - 1) * spread + 0.5)
		local dy = math.floor((sim:random() * 2 - 1) * spread + 0.5)
		local i = offsetTile(sim, c, dx, dy)
		if i >= 0 and sim:canBuild(b.id, i, kind) and sim:build(b.id, i, kind) then
			return true
		end
	end
	return false
end

----------------------------------------------------------------------------
-- Growths

-- Spend nutrients on a growth: pick a kind by personality, upgrade one we
-- have or find a few candidate tiles (a handful of samples, no grid scans).
-- threatened: an enemy is hitting us; smart bots wall up where it attacks.
local function maybeBuild(self: BotsState, b: Bot, p: any, threatened: boolean)
	local sim, cfg = self.sim, self.config
	local D = self.diff
	local order = cfg.GrowthOrder
	if not order or not cfg.Growths then
		return
	end
	-- Under attack: a wall on our land beside the enemy front.
	if threatened and b.threatFrom > 0 and sim:random() < D.react * 0.5 then
		for _, a in sim.attacks do
			if a.attacker == b.threatFrom and a.target == b.id and a.mark >= 0 then
				if buildNear(self, b, a.mark, "wall", 4, 6) then
					return
				end
				break
			end
		end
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
	-- Hyphal Nodes pay when there are buildings to link: greedy bots like them most.
	if D.nodes and #p.growths >= 3 and kind ~= "wall" then
		local want = if b.personality == "greedy" then 0.3 else 0.15
		if sim:random() < want then
			kind = "node"
		end
	end
	local cost = sim:growthCost(b.id, kind)
	if p.nutrients < cost then
		return -- saving up
	end
	-- Big colonies on weapon difficulties save for their first Blight Pit
	-- rather than another dear growth.
	if D.weapons and D.maxPits > 0 and (p.growthLevels.pit or 0) == 0 and p.tiles >= D.pitMinTiles then
		local pitCost = sim:growthCost(b.id, "pit")
		if p.nutrients - cost < pitCost and cost > pitCost * 0.25 and sim:random() < 0.75 then
			return
		end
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
	elseif kind == "node" then
		-- 12-24 tiles from one of our buildings, so it links to it (and others).
		local g = p.growths[math.floor(sim:random() * #p.growths) + 1]
		if g then
			for _ = 1, 6 do
				local ang = sim:random() * math.pi * 2
				local dist = 12 + sim:random() * 12
				local i = offsetTile(sim, g.tile, math.floor(math.cos(ang) * dist + 0.5), math.floor(math.sin(ang) * dist + 0.5))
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

----------------------------------------------------------------------------
-- Superweapons

-- How many of colony `target`'s land tiles are among 8 points around tile c
-- at distance rad, and whether any is ours or an ally's.
local function ringCheck(self: BotsState, b: Bot, c: number, rad: number, target: number): (number, boolean)
	local sim = self.sim
	local hits, friendly = 0, false
	local k = math.max(1, math.floor(rad * 0.7))
	for _, o in { { k, 0 }, { -k, 0 }, { 0, k }, { 0, -k }, { k, k }, { -k, k }, { k, -k }, { -k, -k } } do
		local i = offsetTile(sim, c, o[1], o[2])
		if i >= 0 then
			local own = sim:ownerAt(i)
			if own == target then
				hits += 1
			elseif own == b.id or (own >= 1 and own <= 250 and sim:isAllied(b.id, own)) then
				friendly = true
			end
		end
	end
	return hits, friendly
end

-- Where to aim at colony `target`: its densest cluster of buildings (smart
-- bots), else the most solid patch of its land among a few samples.
-- Returns tile (or -1), buildings in the cluster, nets guarding it.
local function aimAt(self: BotsState, b: Bot, target: number, rad: number): (number, number, number)
	local sim, cfg = self.sim, self.config
	local D = self.diff
	local tp = sim.players[target]
	local r2 = rad * rad
	local netR = ((cfg.Growths or {}).net or {}).radius or 40
	local best, bestScore, bestNets = -1, 0, 0
	if D.smart >= 0.5 and #tp.growths > 0 then
		local list = tp.growths
		local n = math.min(#list, 24)
		for a = 1, n do
			local ga = list[a]
			local score, nets = 0, 0
			for c = 1, #list do
				local gc = list[c]
				local d = dist2(sim, ga.tile, gc.tile)
				if d <= r2 then
					score += gc.level
				end
				if gc.kind == "net" and d <= netR * netR then
					nets += gc.level
				end
			end
			if score > bestScore then
				best, bestScore, bestNets = ga.tile, score, nets
			end
		end
		if best >= 0 then
			local _, friendly = ringCheck(self, b, best, rad, target)
			if not friendly then
				return best, bestScore, bestNets
			end
			best, bestScore = -1, 0
		end
	end
	local bestHits = -1
	local samples = 2 + math.floor(D.smart * 4)
	for _ = 1, samples do
		local i = sim:randomTileOf(target)
		if i >= 0 then
			local hits, friendly = ringCheck(self, b, i, rad, target)
			if friendly and D.smart > 0 then
				hits = -1 -- would hit our own land
			end
			if hits > bestHits then
				best, bestHits = i, hits
			end
		end
	end
	if bestHits < 0 then
		return -1, 0, 0
	end
	return best, 0, 0
end

-- Whom to bomb: the leader nearing the win, whoever is hitting us, or the
-- strongest rival on our border. Returns colony id (0 = none) and why.
local function weaponTarget(self: BotsState, b: Bot, p: any, w: any): (number, string)
	local sim = self.sim
	local D = self.diff
	local t = sim.tickCount
	if w.alarm and w.leader ~= b.id and rival(self, b, w.leader) then
		return w.leader, "alarm"
	end
	if b.threatFrom > 0 and t - b.threatAt <= 600 and rival(self, b, b.threatFrom) then
		return b.threatFrom, "threat"
	end
	local best, bestTiles = 0, 0
	local n = #b.neighbours
	if n == 0 then
		return 0, ""
	end
	if D.smart < 0.5 then
		local o = b.neighbours[math.floor(sim:random() * n) + 1]
		if rival(self, b, o) then
			return o, "rival"
		end
		return 0, ""
	end
	for _, o in b.neighbours do
		local d = sim.players[o]
		if d and d.tiles > bestTiles and rival(self, b, o) then
			-- Hostile players first, then the biggest.
			local tiles = d.tiles
			if self:mood(b.id, o) <= -(self.config.MoodHostile or 40) then
				tiles *= 3
			end
			if tiles > bestTiles then
				best, bestTiles = o, tiles
			end
		end
	end
	-- Not worth a bomb on a tiny neighbour.
	if best > 0 and sim.players[best].tiles < p.tiles * 0.3 then
		return 0, ""
	end
	return best, if best > 0 then "rival" else ""
end

local function weaponCost(cfg: any, kind: string): number
	local def = (cfg.Weapons or {})[kind]
	return if def then def.cost or 0 else math.huge
end

-- Build Blight Pits / Spore Nets and launch weapons.
local function maybeWeapons(self: BotsState, b: Bot, p: any, w: any)
	local sim, cfg = self.sim, self.config
	local D = self.diff
	local t = sim.tickCount
	local witherCost = weaponCost(cfg, "wither")

	-- Bombed lately: a Spore Net over our buildings.
	if t - b.bombedAt <= 900 and (p.growthLevels.net or 0) < D.maxNets then
		local cost = sim:growthCost(b.id, "net")
		if p.nutrients >= cost then
			local done = false
			for _, g in p.growths do
				if g.kind == "net" and sim:canBuild(b.id, g.tile, "net") then
					done = sim:build(b.id, g.tile, "net")
					break
				end
			end
			if not done and #p.growths > 0 then
				local g = p.growths[math.floor(sim:random() * #p.growths) + 1]
				done = buildNear(self, b, g.tile, "net", 8, 6)
			end
			if done then
				return
			end
		end
	end

	-- Blight Pits (inland), then more levels on hard difficulties.
	local pits = p.growthLevels.pit or 0
	if pits < D.maxPits and p.tiles >= D.pitMinTiles then
		local cost = sim:growthCost(b.id, "pit")
		if p.nutrients >= cost + witherCost * D.reserve then
			for _, g in p.growths do
				if g.kind == "pit" and sim:canBuild(b.id, g.tile, "pit") and sim:build(b.id, g.tile, "pit") then
					return
				end
			end
			for _ = 1, 4 do
				local i = interiorTile(sim, b.id, 4)
				if i >= 0 and sim:canBuild(b.id, i, "pit") and sim:build(b.id, i, "pit") then
					return
				end
			end
		end
	end
	if pits == 0 or t < b.nextLaunch or p.nutrients < witherCost then
		return
	end
	if (sim:launchSlots(b.id)) <= 0 then
		return
	end
	local target, why = weaponTarget(self, b, p, w)
	if target == 0 then
		return
	end
	local chance = D.launchChance * b.weaponMul
	if why == "alarm" or why == "threat" then
		chance = math.min(1, D.launchChance * 1.5)
	elseif b.personality == "turtle" then
		chance *= 0.3 -- turtles mostly hit back
	end
	if sim:random() >= chance then
		return
	end
	-- Pick the weapon: Spore Burst at the leader or through nets, Great
	-- Wither on clustered buildings, a Wither Pod otherwise.
	local great = ((cfg.Weapons or {}).great or {}).radius or 30
	local aim, cluster, nets = aimAt(self, b, target, great)
	if aim < 0 then
		return
	end
	local function afford(kind: string): boolean
		return p.nutrients >= weaponCost(cfg, kind)
	end
	local kind = "wither"
	if afford("burst") and D.smart >= 0.7 and (why == "alarm" or nets >= 2) then
		kind = "burst"
	elseif afford("great") and D.smart >= 0.4 and (cluster >= 3 or why == "alarm") then
		kind = "great"
	elseif D.smart < 0.4 and afford("great") and sim:random() < 0.3 then
		kind = "great"
	end
	if kind ~= "burst" and kind ~= "great" then
		-- A smaller blast: check it still misses our land.
		local rad = ((cfg.Weapons or {}).wither or {}).radius or 12
		local _, friendly = ringCheck(self, b, aim, rad, target)
		if friendly and D.smart > 0 then
			return
		end
	end
	if sim:launch(b.id, aim, kind) then
		b.launches += 1
		b.nextLaunch = t + math.floor((D.launchGapSeconds or 60) / (cfg.TickSeconds or 0.1))
	end
end

----------------------------------------------------------------------------
-- Rafts / naval invasion

-- An own coastal tile: a dock if there is one, else the last coast seen.
local function ownCoast(self: BotsState, b: Bot, p: any): number
	local sim = self.sim
	local dock = b.coast
	for _, g in p.growths do
		if g.kind == "dock" then
			dock = g.tile
			break
		end
	end
	if dock < 0 or sim:ownerAt(dock) ~= b.id then
		dock = -1
		for _ = 1, 12 do
			local i = sim:randomTileOf(b.id)
			if i >= 0 and sim:isCoastal(i) then
				b.coast = i
				dock = i
				break
			end
		end
	end
	return dock
end

-- Blocked on land (or an island): ship spores to a nearby coast (no dock needed).
local function maybeRaftBasic(self: BotsState, b: Bot, p: any)
	local sim = self.sim
	if sim:raftCount(b.id) > 0 then
		return
	end
	local dock = ownCoast(self, b, p)
	if dock < 0 then
		return
	end
	local w, h = sim.width, sim.height
	local dx0, dy0 = dock % w, dock // w
	local myDensity = p.spores / math.max(1, p.tiles)
	local rx = self.config.BotRaftRange or 80
	local ry = rx // 2
	for _ = 1, 24 do
		local x = (dx0 + math.floor(sim:random() * (2 * rx + 1)) - rx) % w
		local y = dy0 + math.floor(sim:random() * (2 * ry + 1)) - ry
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
					if o ~= NEUTRAL then
						b.invasions += 1
					end
					return
				end
			end
		end
	end
end

-- Smarter invasion: score coasts (nearby samples, plus the leader's or an
-- attacker's coast) by how cheap they are to take, try the best two, then
-- wait a while before the next one.
local function maybeRaftSmart(self: BotsState, b: Bot, p: any, w: any)
	local sim, cfg = self.sim, self.config
	local D = self.diff
	local t = sim.tickCount
	if t < b.nextRaft or sim:raftCount(b.id) >= D.maxRafts then
		return
	end
	local dock = ownCoast(self, b, p)
	if dock < 0 then
		return
	end
	local width, h = sim.width, sim.height
	local dx0, dy0 = dock % width, dock // width
	local send = p.spores * b.share
	local myDensity = p.spores / math.max(1, p.tiles)
	local rx = cfg.BotRaftRange or 80
	local ry = rx // 2
	local cands: { number } = {}
	local score: { [number]: number } = {}

	local function consider(i: number, bonus: number)
		if score[i] or not sim:isCoastal(i) then
			return
		end
		local o = sim:ownerAt(i)
		if o == WATER or o == b.id then
			return
		end
		local s
		if o == NEUTRAL then
			s = 1
		else
			if not rival(self, b, o) then
				return
			end
			local d = sim.players[o]
			local defense = sim:defenseAt(i)
			local density = d.spores / math.max(1, d.tiles)
			-- Spores per tile there vs what we bring; walls and terrain count.
			local need = math.max(1, density * defense)
			if need > myDensity * b.avoidRatio * (1 + D.smart) or send < sim:tileCostAt(i, o) * 20 then
				return
			end
			s = math.min(3, myDensity / need)
		end
		local dd = math.sqrt(dist2(sim, i, dock))
		s = s * bonus / (1 + dd / rx)
		score[i] = s
		table.insert(cands, i)
	end

	-- Coasts of the leader (nearing the win) or of whoever hits us, anywhere.
	local focus = 0
	if w.alarm and w.leader ~= b.id and D.smart >= 0.7 then
		focus = w.leader
	elseif b.threatFrom > 0 and t - b.threatAt <= 600 and D.smart >= 0.7 then
		focus = b.threatFrom
	end
	if focus > 0 and rival(self, b, focus) then
		for _ = 1, 8 do
			local i = sim:randomTileOf(focus)
			if i >= 0 then
				consider(i, 2.5)
			end
		end
	end
	for _ = 1, 16 + math.floor(D.smart * 16) do
		local x = (dx0 + math.floor(sim:random() * (2 * rx + 1)) - rx) % width
		local y = dy0 + math.floor(sim:random() * (2 * ry + 1)) - ry
		if y >= 0 and y < h then
			consider(y * width + x, 1)
		end
	end
	table.sort(cands, function(a: number, c: number)
		local sa, sc = score[a], score[c]
		return sa > sc or (sa == sc and a < c)
	end)
	for k = 1, math.min(2, #cands) do
		local i = cands[k]
		if sim:raft(b.id, i, b.share, cfg.BotRaftMaxSearch) then
			if sim:ownerAt(i) ~= NEUTRAL then
				b.invasions += 1
			end
			b.nextRaft = t + math.floor((D.raftCooldownSeconds or 0) / (cfg.TickSeconds or 0.1))
			return
		end
	end
	b.nextRaft = t + 50 -- nothing worth it: look again in a few seconds
end

local function maybeRaft(self: BotsState, b: Bot, p: any)
	if self.diff.navalSmart then
		maybeRaftSmart(self, b, p, refreshWorld(self))
	else
		maybeRaftBasic(self, b, p)
	end
end

----------------------------------------------------------------------------
-- Sporeships (needs bots:setFleet)

local function shipTileOf(s: any): number
	return s.path[math.clamp(math.floor(s.pos + 0.5), 1, #s.path)]
end

-- A water tile to send our ships to: an enemy raft coming at us, an enemy
-- ship near our docks, or an enemy coastal building nearby (a dock last:
-- they shoot back). -1 = none.
local function shipGoal(self: BotsState, b: Bot, p: any, w: any, from: number): number
	local sim = self.sim
	local fleet = self.fleet
	local D = self.diff
	local reach2 = 70 * 70
	-- 1. A raft heading for our coast: meet it.
	local r = w.rafted[b.id]
	if r and rival(self, b, r.owner) then
		local k = math.clamp(math.floor(r.pos) + 6, 1, #r.path)
		local tile = r.path[k]
		if sim:ownerAt(tile) == WATER and dist2(sim, tile, from) <= reach2 then
			return tile
		end
	end
	-- 2. An enemy ship near us.
	for _, s in fleet.ships do
		if s.owner ~= b.id and s.hp > 0 and rival(self, b, s.owner) then
			local tile = shipTileOf(s)
			if dist2(sim, tile, from) <= 40 * 40 then
				return tile
			end
		end
	end
	-- 3. Enemy coastal buildings (a few random samples of the growth list).
	local list = sim.growthList
	local n = #list
	if n == 0 then
		return -1
	end
	local best, bestScore = -1, 0
	for _ = 1, 8 + math.floor(D.smart * 16) do
		local g = list[math.floor(sim:random() * n) + 1]
		if g and g.owner ~= b.id and rival(self, b, g.owner) and dist2(sim, g.tile, from) <= reach2 and sim:isCoastal(g.tile) then
			local s = 1 / (1 + math.sqrt(dist2(sim, g.tile, from)))
			if g.kind == "dock" then
				s *= 0.5 / g.level -- dock guns shoot back
			elseif g.kind == "pit" or g.kind == "fruiting" then
				s *= 2
			end
			if g.owner == b.threatFrom or (w.alarm and g.owner == w.leader) then
				s *= 3
			end
			if s > bestScore then
				local water = sim:waterAround(g.tile)
				if #water > 0 then
					best, bestScore = water[1], s
				end
			end
		end
	end
	return best
end

local function maybeShips(self: BotsState, b: Bot, p: any, w: any)
	local sim, cfg = self.sim, self.config
	local fleet = self.fleet
	local D = self.diff
	local t = sim.tickCount
	if (p.growthLevels.dock or 0) == 0 then
		-- Coastal and rich: a dock first (it also trades).
		if D.shipMode == "smart" and p.tiles >= D.shipMinTiles and b.coast >= 0 then
			if p.nutrients >= sim:growthCost(b.id, "dock") + fleet:shipCost(b.id) and sim:canBuild(b.id, b.coast, "dock") then
				sim:build(b.id, b.coast, "dock")
			end
		end
		return
	end
	local ok, _, cost = fleet:canBuild(b.id)
	if ok and fleet:shipsOf(b.id) < D.maxShips and p.nutrients >= cost * D.shipMargin then
		if D.shipMode == "smart" or sim:random() < (cfg.BotShipChance or 0) then
			fleet:build(b.id, -1)
		end
	end
	if D.shipMode ~= "smart" then
		return
	end
	-- Steer one ship per decision; hurt ones go home to heal first.
	local goal = -2 -- not looked up yet
	for _, s in fleet.ships do
		if s.owner == b.id and s.hp > 0 and s.state ~= "repair" then
			if D.shipRetreat > 0 and s.hp < s.maxHp * D.shipRetreat and fleet.retreat and fleet:retreat(b.id, s.id) then
				continue
			end
			if s.state ~= "hunt" and t >= (b.shipNext[s.id] or 0) then
				local here = shipTileOf(s)
				if goal == -2 then
					goal = shipGoal(self, b, p, w, here)
				end
				b.shipNext[s.id] = t + 150
				if goal >= 0 and fleet:order(b.id, s.id, goal, cfg.BotShipMaxSearch or 6000) then
					b.shipNext[s.id] = t + 300
					return
				end
			end
		end
	end
end

----------------------------------------------------------------------------
-- Deciding

local function think(self: BotsState, b: Bot)
	local sim = self.sim
	local D = self.diff
	local p = sim.players[b.id]
	local t = sim.tickCount
	local elapsed = t - b.lastThink
	b.lastThink = t
	if not p or not p.alive or p.tiles == 0 then
		return
	end
	b.thinks += 1
	local w = refreshWorld(self)

	-- Brutal: a little extra regrowth and income.
	if D.regrowthBonus > 0 then
		p.spores = math.min(sim:sporeCap(p), p.spores + sim:regrowth(p) * D.regrowthBonus * elapsed)
	end
	if D.incomeBonus > 0 then
		p.nutrients += sim:income(p) * D.incomeBonus * elapsed
	end

	-- Something hitting us?
	if w.bombed[b.id] then
		b.bombedAt = t
	end
	local threatened = false
	if D.react > 0 then
		local from, most = 0, 0
		local att = w.attackers[b.id]
		if att then
			for o, n in att do
				if n > most and o >= 1 and o <= 250 then
					from, most = o, n
				end
			end
		end
		if from == 0 and w.bombed[b.id] then
			from = w.bombed[b.id]
		end
		if from == 0 and w.rafted[b.id] then
			from = w.rafted[b.id].owner
		end
		if from > 0 and rival(self, b, from) and sim:random() < D.react then
			b.threatAt, b.threatFrom = t, from
			threatened = true
		end
	end

	if b.thinks % D.buildEvery == 0 and p.growths then
		maybeBuild(self, b, p, threatened)
	end
	if D.weapons and b.thinks % D.weaponEvery == 0 then
		maybeWeapons(self, b, p, w)
	end
	if self.fleet and b.thinks % D.shipEvery == 0 then
		maybeShips(self, b, p, w)
	end

	-- Under attack, smart bots fight back sooner.
	local threshold = if threatened then b.threshold * (1 - 0.4 * D.react) else b.threshold
	if p.spores < sim:sporeCap(p) * threshold then
		return
	end
	local owners, tileOf = scanNeighbours(sim, self.config, b)
	b.neighbours = owners
	if #owners == 0 then
		maybeRaft(self, b, p)
		return
	end

	local myDensity = p.spores / p.tiles
	-- Hit back at whoever attacks us, if they are not much denser.
	if threatened and tileOf[b.threatFrom] ~= nil then
		local d = sim.players[b.threatFrom]
		if d and d.spores / math.max(1, d.tiles) <= myDensity * b.avoidRatio * 2 then
			sim:attack(b.id, tileOf[b.threatFrom], b.share)
			return
		end
	end
	-- Gang up on a colony nearing the win.
	if w.alarm and w.leader ~= b.id and tileOf[w.leader] ~= nil and D.smart > 0 and rival(self, b, w.leader) then
		if sim:random() < D.smart then
			sim:attack(b.id, tileOf[w.leader], b.share)
			return
		end
	end

	-- Weakest neighbouring colony we are not scared of. Friendly players are
	-- left alone; a hostile one is the first target, even when a bit stronger.
	local weakest, weakestDensity = -1, math.huge
	local grudge, grudgeMood = -1, 0
	local friendlyAt = self.config.MoodFriendly or 40
	local hostileAt = -(self.config.MoodHostile or 40)
	for _, o in owners do
		if o ~= NEUTRAL and not sim:isAllied(b.id, o) then
			local d = sim.players[o]
			local mood = self:mood(b.id, o)
			if d and d.alive and d.tiles > 0 and mood < friendlyAt then
				local density = d.spores / d.tiles
				if density <= myDensity * b.avoidRatio and density < weakestDensity then
					weakest, weakestDensity = o, density
				end
				if mood <= hostileAt and mood < grudgeMood and density <= myDensity * b.avoidRatio * 2 then
					grudge, grudgeMood = o, mood
				end
			end
		end
	end
	if grudge >= 0 and sim:random() < 0.7 then
		sim:attack(b.id, tileOf[grudge], b.share)
		return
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
-- A colony asked wild colony `botId` for a Symbiosis pact: does it say yes?
-- Turtles like company, greedy colonies side with anyone at least half their
-- size, aggressive ones only with someone clearly bigger. Nobody trusts a
-- Parasite. Deterministic (uses sim:random()).
function Bots.answerPact(self: BotsState, botId: number, fromId: number): boolean
	local sim = self.sim
	local me, them = sim.players[botId], sim.players[fromId]
	if not me or not them or not me.alive or not them.alive then
		return false
	end
	if sim:isParasite(fromId) then
		return false
	end
	local bot = self.byId[botId]
	if not bot then
		return false
	end
	local ratio = them.tiles / math.max(1, me.tiles)
	local roll = sim:random()
	local mood = self:mood(botId, fromId)
	if mood <= -(self.config.MoodHostile or 40) * 0.75 then
		return false -- holds a grudge
	elseif mood >= (self.config.MoodFriendly or 40) * 0.75 then
		return roll < 0.95
	end
	if bot.personality == "turtle" then
		return roll < 0.85
	elseif bot.personality == "greedy" then
		return ratio >= 0.5 and roll < 0.7
	else
		return ratio >= 1.5 and roll < 0.6
	end
end

----------------------------------------------------------------------------
-- Moods: how each wild colony feels about each player colony (-100..100).
-- Attacking a colony angers it, a pact and time together warm it up, a
-- Parasite is distrusted by everyone, and a betrayed colony never forgets
-- quickly. Moods drift back toward 0 by MoodDecayPerSecond otherwise.

local function clampMood(v: number): number
	return math.clamp(v, -100, 100)
end

function Bots.mood(self: BotsState, botId: number, playerId: number): number
	local m = self.moods[botId]
	return if m then m[playerId] or 0 else 0
end

function Bots.adjustMood(self: BotsState, botId: number, playerId: number, delta: number)
	if not self.byId[botId] then
		return
	end
	local m = self.moods[botId]
	if not m then
		m = {}
		self.moods[botId] = m
	end
	m[playerId] = clampMood((m[playerId] or 0) + delta)
end

-- Every wild colony's mood toward one player, keyed by tostring(bot id); 0s left out.
function Bots.moodsFor(self: BotsState, playerId: number): { [string]: number }
	local out = {}
	for botId, m in self.moods do
		local v = m[playerId]
		if v and math.abs(v) >= 1 then
			out[tostring(botId)] = math.floor(v + 0.5)
		end
	end
	return out
end

-- A player broke a pact: the betrayed bot is furious, everyone else wary.
function Bots.onBetrayal(self: BotsState, breaker: number, victim: number)
	for _, b in self.list do
		if b.id == victim then
			self:adjustMood(b.id, breaker, -200)
		else
			self:adjustMood(b.id, breaker, -(self.config.MoodBetrayalOthers or 15))
		end
	end
end

-- Once a game second: update moods from what happened, and let friendly
-- bots that border a player ask for a pact now and then.
local function stepMoods(self: BotsState)
	local sim = self.sim
	local cfg = self.config
	local attacked: { [number]: { [number]: boolean } } = {}
	for _, a in sim.attacks do
		local atk = sim.players[a.attacker]
		if atk and not atk.isBot and self.byId[a.target] then
			attacked[a.target] = attacked[a.target] or {}
			attacked[a.target][a.attacker] = true
		end
	end
	local decay = cfg.MoodDecayPerSecond or 0.5
	for _, b in self.list do
		local me = sim.players[b.id]
		if me and me.alive then
			for pid, plr in sim.players do
				if not plr.isBot and plr.spawned and plr.alive then
					local m = self:mood(b.id, pid)
					local d = 0
					if attacked[b.id] and attacked[b.id][pid] then
						d -= cfg.MoodAttackedPerSecond or 4
					elseif sim:isAllied(b.id, pid) then
						d += cfg.MoodAlliedPerSecond or 1
					elseif sim:isParasite(pid) then
						d -= 1
					elseif b.personality ~= "aggressive" and m < 30 and plr.tiles > me.tiles * 1.5 then
						d += 0.5 -- peaceful bots warm up to big neighbours that leave them alone
					elseif m > 0 then
						d -= math.min(m, decay)
					elseif m < 0 then
						d += math.min(-m, decay)
					end
					if d ~= 0 then
						self:adjustMood(b.id, pid, d)
					end
				end
			end
		end
	end
	-- Friendly bots ask their friends for a pact (at most once a minute each).
	local askEvery = math.floor((cfg.BotPactAskSeconds or 60) / (cfg.TickSeconds or 0.1))
	for botId, m in self.moods do
		local me = sim.players[botId]
		if me and me.alive and sim.tickCount - (self.lastAsk[botId] or -math.huge) >= askEvery then
			for pid, v in m do
				if v >= (cfg.MoodAskPact or 25) and not sim:isAllied(botId, pid) and sim.players[pid] and not sim:isParasite(pid) then
					if sim:requestPact(botId, pid) then
						self.lastAsk[botId] = sim.tickCount
						break
					end
				end
			end
		end
	end
end

function Bots.tick(self: BotsState)
	local sim = self.sim
	local t = sim.tickCount
	local tps = math.max(1, math.floor(1 / (self.config.TickSeconds or 0.1) + 0.5))
	if t % tps == 0 then
		stepMoods(self)
	end
	local period = math.max(2, math.floor(self.config.BotThinkTicks * (self.diff.thinkMul or 1) + 0.5))
	for _, b in self.list do
		if t >= b.nextThink then
			b.nextThink = t + period + math.floor(sim:random() * (period // 2 + 1))
			think(self, b)
		end
	end
end

return Bots
