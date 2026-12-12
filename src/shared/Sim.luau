--!strict
--!native
-- Sporefall simulation: the tile grid, spore pools and spreading.
--
-- Pure Luau with no Roblox APIs, so it runs in Studio and in the standalone
-- `luau` CLI (see tests/sim_test.luau). It is deterministic: the same seed and
-- the same actions in the same ticks always give the same world.
--
-- Tile owner codes: 0 = neutral land, 1..250 = a colony, 254 = withered
-- land (blasted by a superweapon; nobody can take or build on it until it
-- recovers to neutral), 255 = water.

local WATER = 255
local NEUTRAL = 0
local WITHERED = 254
-- 253 = void: the walled-off edge column of a map that does not wrap
-- east-west (map.Wrap == false, the continent maps). Not land, not water:
-- nobody can own, cross, sail or blast it, so the wrap-around is cut.
local VOID = 253
-- Superflora of Life: irradiated, overgrown land left by superweapon blasts.
-- Nobody owns it; anyone can take it like unclaimed land (it costs
-- FloraCostMul more spores, and each tile taken yields FloraNutrients).
local FLORA = 252

export type Player = {
	id: number,
	name: string,
	spores: number,
	tiles: number,
	alive: boolean,
	spawned: boolean,
	nutrients: number, -- gold; spent in phase 3
	tileList: { number }, -- every tile this colony owns (unordered)
	isBot: boolean,
	growths: { Growth }, -- growths this colony owns, in build/capture order
	growthLevels: { [string]: number }, -- total levels owned per growth kind
	tradeIncome: number, -- nutrients earned from Drift Pods so far
	peakTiles: number, -- most tiles it ever held (sizes the conquest bonus)
}

-- A building on one land tile (phase 3). kind is a key of config.Growths.
export type Growth = {
	tile: number,
	kind: string,
	level: number,
	owner: number,
	slot: number, -- index in sim.growthList
	busy: { number }?, -- Blight Pit: the tick each launch slot in use is free again
	ready: number?, -- Spore Net: the first tick it can fire again
	charges: number?, -- Spore Net: shots left before it must recharge (nil = full, one per level)
}

-- A building being built or upgraded: it takes effect at doneAt, as long as
-- the owner still holds the tile (otherwise it is lost).
export type Construction = {
	tile: number,
	kind: string,
	owner: number,
	startAt: number,
	doneAt: number,
	upgrade: boolean,
}

-- A superweapon in flight (phase 4). It flies straight from its Blight Pit
-- (sx, sy) to the target tile centre (tx, ty) in tile coordinates, without
-- wrapping east-west; t runs from 0 to 1 by `step` per tick.
export type Bomb = {
	id: number,
	owner: number,
	kind: string, -- key of config.Weapons
	dst: number, -- target tile
	sx: number,
	sy: number,
	tx: number,
	ty: number,
	t: number,
	step: number,
	tried: { [Growth]: boolean }, -- Spore Nets that already fired at it
}

-- What the Blasts remote sends: one per blast, sub-blast or interception.
export type BlastEvent = { x: number, y: number, radius: number, kind: string, intercepted: boolean }

-- A warning for one colony (Alert remote): something is coming at it.
-- kind: "bomb" | "raft" | "ship" | "aid"; tile: where (for the map ping);
-- from: the colony behind it; detail: weapon kind, amount, ...
export type Alert = { to: number, kind: string, tile: number, from: number, detail: any }

-- A spore raft (kind "raft": carries spores to a landing tile) or a Drift
-- Pod (kind "trade": carries nutrients between two docks). path[1] is the
-- launching coastal tile (a dock for pods), path[#path] the landing tile / destination dock, the rest
-- water tiles; pos runs from 0 to #path - 1.
export type Raft = {
	id: number,
	owner: number,
	kind: string,
	spores: number,
	path: { number },
	pos: number,
	speed: number,
	dest: number,
	value: number, -- trade: nutrients each owner gets on arrival
}

-- An attack's front is a bucket queue of target tiles keyed by "wave time":
-- key = off + straight-line distance from the tile's seed (the front tile
-- the wave started from), where off = the seed's start level plus terrain
-- delays (1 / speed - 1 per rough tile crossed). Buckets are whole key
-- units; each tick takes every tile in buckets below `limit` (budget
-- allowing), then `limit` moves on by FrontLayersPerTick. So the border
-- advances as a clean, round band, and rough land lags by its delay.
export type Attack = {
	attacker: number,
	target: number, -- owner code being spread into (0 = neutral)
	spores: number,
	buckets: { [number]: { number } }, -- bucket -> tiles (may hold superseded entries)
	rd: { [number]: number }, -- bucket -> next read position
	head: number, -- lowest bucket that may hold unread entries
	maxBucket: number,
	limit: number, -- this tick takes buckets < limit
	size: number, -- live front tiles
	fKey: { [number]: number }, -- live tile -> key
	fBkt: { [number]: number }, -- live tile -> the bucket holding its valid entry
	fSeed: { [number]: number }, -- live tile -> seed tile
	fOff: { [number]: number }, -- live tile -> start level + terrain delays so far
	mark: number, -- a front tile near where it was aimed, for the floating spore count (-1 = none)
}

local Sim = {}
Sim.__index = Sim
Sim.WATER = WATER
Sim.NEUTRAL = NEUTRAL
Sim.WITHERED = WITHERED
Sim.VOID = VOID
Sim.FLORA = FLORA

export type SimState = typeof(setmetatable(
	{} :: {
		width: number,
		height: number,
		owner: buffer,
		tilePos: buffer, -- u32 per tile: its slot in its owner's tileList
		terrain: buffer, -- u8 per tile: terrain letter as a byte ("p", "m", ...)
		country: buffer, -- u16 per tile: 1-based index into countries, 0 = none
		countries: { string },
		terrainSpeed: { [number]: number }, -- by terrain byte: chance per attempt to take a tile
		neutralCostMul: { [number]: number }, -- by terrain byte
		enemyCostMul: { [number]: number }, -- by terrain byte
		config: any,
		players: { [number]: Player },
		attacks: { Attack },
		changed: { [number]: boolean },
		changedList: { number },
		tickCount: number,
		rngState: number,
		-- Phase 3: growths, rafts, trade
		growthByTile: { [number]: Growth },
		growthList: { Growth },
		growthsDirty: boolean,
		fruitCap: number, -- spore cap per Fruiting Body level
		fruitRegrowth: number, -- regrowth per tick per Fruiting Body level
		wallRadius2: number,
		wallDefense: number,
		wallSlow: number,
		rafts: { Raft },
		nextRaftId: number,
		tradePods: number, -- active rafts of kind "trade"
		seaComp: buffer?, -- u32 per tile: water component id (0 = land), built lazily
		pathCache: { [number]: { number } | false }, -- dock-to-dock sea routes (water never changes)
		pathCacheSize: number,
		seasAt: { [number]: { [number]: boolean } }, -- water components touching a tile (cache)
		pathfindsLeft: number,
		search: any, -- A* scratch buffers, built lazily
		-- Phase 4: superweapons
		bombs: { Bomb },
		nextBombId: number,
		blastEvents: { BlastEvent },
		witherUntil: { [number]: number }, -- withered tile -> tick it recovers
		witherQueue: { [number]: { number } }, -- tick -> tiles that may recover then
		graceTicks: number, -- no launches before this tick
		-- Phase 5: Symbiosis pacts
		pacts: { [number]: { [number]: boolean } }, -- id -> set of allies (symmetric)
		pactRequests: { [number]: { [number]: number } }, -- from -> to -> tick it expires
		parasiteUntil: { [number]: number }, -- pact breaker -> tick the mark wears off
		pactsDirty: boolean,
		-- Buildings under construction (see Sim.build)
		construction: { Construction },
		constructionAt: { [number]: Construction },
		constructionDirty: boolean,
		-- Extras: spawn shield, teams, alerts for the incoming-warning toasts
		shieldUntil: { [number]: number }, -- colony -> tick its fresh-sprout shield ends
		teams: { [number]: number }, -- colony -> team number (team mode; teammates are allied)
		alerts: { Alert },
		lastAid: { [number]: number }, -- colony -> tick of its last aid shipment
		conquests: { { winner: number, loser: number, bonus: number, loot: number } },
	},
	Sim
))

----------------------------------------------------------------------------
-- Construction

local function decodeRuns(map: any, owner: buffer)
	local i = 0
	local isLand = false
	for numStr in string.gmatch(map.Runs, "%d+") do
		local n = tonumber(numStr) :: number
		local code = if isLand then NEUTRAL else WATER
		for _ = 1, n do
			buffer.writeu8(owner, i, code)
			i += 1
		end
		isLand = not isLand
	end
	assert(i == map.Width * map.Height, "WorldMap runs do not add up to Width * Height")
end

local BYTE_P = string.byte("p")
local BYTE_W = string.byte("w")
local BYTE_S = string.byte("s")

-- Terrain letters per tile from map.TerrainRows. Runs decide land vs water:
-- a land tile with a water (or unknown) letter becomes plains, and without
-- TerrainRows all land is plains and all water is ocean.
local function decodeTerrain(map: any, config: any, owner: buffer, terrain: buffer)
	local w, h = map.Width, map.Height
	local known = config.Terrain or {}
	local rows = map.TerrainRows
	for i = 0, w * h - 1 do
		local isLand = buffer.readu8(owner, i) ~= WATER
		local b = if isLand then BYTE_P else BYTE_W
		if rows then
			local row = rows[i // w + 1]
			local c = if row then string.byte(row, i % w + 1) else nil
			if c then
				local isWaterLetter = c == BYTE_W or c == BYTE_S
				if isLand and not isWaterLetter and known[string.char(c)] then
					b = c
				elseif not isLand and isWaterLetter then
					b = c
				end
			end
		end
		buffer.writeu8(terrain, i, b)
	end
end

-- Country index per tile from map.CountryRuns ("idx:count,..." row-major).
local function decodeCountries(map: any, country: buffer)
	local runs = map.CountryRuns
	if not runs then
		return
	end
	local n = map.Width * map.Height
	local i = 0
	for idxStr, countStr in string.gmatch(runs, "(%d+):(%d+)") do
		local idx = tonumber(idxStr) :: number
		local count = tonumber(countStr) :: number
		for _ = 1, count do
			if i >= n then
				break
			end
			buffer.writeu16(country, i * 2, idx)
			i += 1
		end
	end
end

function Sim.new(map: any, config: any, seed: number?): SimState
	local w, h = map.Width, map.Height
	local owner = buffer.create(w * h)
	decodeRuns(map, owner)
	if map.Wrap == false then
		for y = 0, h - 1 do
			buffer.writeu8(owner, y * w, VOID)
		end
	end
	local terrain = buffer.create(w * h)
	decodeTerrain(map, config, owner, terrain)
	local country = buffer.create(w * h * 2)
	decodeCountries(map, country)

	-- Per-terrain spread modifiers, indexed by letter byte for the hot loop.
	local terrainSpeed, neutralCostMul, enemyCostMul = {}, {}, {}
	for letter, t in config.Terrain or {} do
		local b = string.byte(letter)
		local speed = math.clamp(t.speed or 1, 0.05, 1)
		local defense = t.defense or 1
		terrainSpeed[b] = speed
		neutralCostMul[b] = 1 / speed
		-- Enemy land: defense counts fully, slowness only by its square root,
		-- since enemy tiles already cost a lot (EnemyCostPerDensity).
		enemyCostMul[b] = defense / math.sqrt(speed)
	end

	local growthDefs = config.Growths or {}
	local fruit: any = growthDefs.fruiting or {}
	local wall: any = growthDefs.wall or {}

	local self = setmetatable({
		width = w,
		height = h,
		owner = owner,
		tilePos = buffer.create(w * h * 4),
		terrain = terrain,
		country = country,
		countries = map.Countries or {},
		terrainSpeed = terrainSpeed,
		neutralCostMul = neutralCostMul,
		enemyCostMul = enemyCostMul,
		config = config,
		players = {},
		attacks = {},
		changed = {},
		changedList = {},
		tickCount = 0,
		rngState = (seed or config.Seed or 1) % 2147483647,
		growthByTile = {},
		growthList = {},
		growthsDirty = false,
		fruitCap = fruit.capPerLevel or 0,
		fruitRegrowth = fruit.regrowthPerLevel or 0,
		wallRadius2 = (wall.radius or 0) * (wall.radius or 0),
		wallDefense = wall.defensePerLevel or 0,
		wallSlow = wall.slowPerLevel or 0,
		rafts = {},
		nextRaftId = 1,
		tradePods = 0,
		seaComp = nil :: buffer?,
		pathCache = {},
		pathCacheSize = 0,
		seasAt = {},
		pathfindsLeft = 0,
		search = nil :: any,
		bombs = {},
		nextBombId = 1,
		blastEvents = {},
		witherUntil = {},
		witherQueue = {},
		graceTicks = math.floor((config.LaunchGraceSeconds or 0) / (config.TickSeconds or 0.1) + 0.5),
		pacts = {},
		pactRequests = {},
		parasiteUntil = {},
		pactsDirty = false,
		construction = {},
		constructionAt = {},
		constructionDirty = false,
		shieldUntil = {},
		teams = {},
		alerts = {},
		lastAid = {},
		conquests = {},
	}, Sim)
	if self.rngState <= 0 then
		self.rngState += 2147483646
	end
	return self
end

----------------------------------------------------------------------------
-- Helpers

-- Park-Miller PRNG: deterministic on every machine.
function Sim.random(self: SimState): number
	self.rngState = (self.rngState * 48271) % 2147483647
	return self.rngState / 2147483647
end

function Sim.index(self: SimState, x: number, y: number): number
	return y * self.width + x
end

function Sim.ownerAt(self: SimState, i: number): number
	return buffer.readu8(self.owner, i)
end

-- Terrain letter of tile i ("p" plains, "m" mountains, "w" ocean, ...).
function Sim.terrainAt(self: SimState, i: number): string
	return string.char(buffer.readu8(self.terrain, i))
end

-- Name of the country tile i lies in, or nil (water, or a map without countries).
function Sim.countryAt(self: SimState, i: number): string?
	local idx = buffer.readu16(self.country, i * 2)
	if idx == 0 then
		return nil
	end
	return self.countries[idx]
end

-- 1-based country index of tile i (0 = none).
function Sim.countryIndexAt(self: SimState, i: number): number
	return buffer.readu16(self.country, i * 2)
end

-- True if v is one of config.SpeedOptions (the game speed multipliers).
function Sim.isValidSpeed(config: any, v: any): boolean
	if type(v) ~= "number" then
		return false
	end
	for _, s in config.SpeedOptions or { 1 } do
		if s == v then
			return true
		end
	end
	return false
end

-- Four neighbours. The map wraps east to west (it is a globe), not north to south.
function Sim.neighbors(self: SimState, i: number): (number, number, number, number)
	local w = self.width
	local x = i % w
	local y = (i - x) // w
	local left = if x == 0 then i + w - 1 else i - 1
	local right = if x == w - 1 then i - w + 1 else i + 1
	local up = if y == 0 then -1 else i - w
	local down = if y == self.height - 1 then -1 else i + w
	return left, right, up, down
end

-- Squared distance between tiles i and j, wrapping east-west.
local function dist2(self: SimState, i: number, j: number): number
	local w = self.width
	local dx = math.abs(i % w - j % w)
	dx = math.min(dx, w - dx)
	local dy = i // w - j // w
	return dx * dx + dy * dy
end
Sim.dist2 = dist2

-- Growth bookkeeping: each growth sits in sim.growthByTile, in
-- sim.growthList (slot) and in its owner's growths / growthLevels.
local function unlinkGrowth(self: SimState, g: Growth)
	local p = self.players[g.owner]
	if p then
		local k = table.find(p.growths, g)
		if k then
			table.remove(p.growths, k)
		end
		p.growthLevels[g.kind] = (p.growthLevels[g.kind] or 0) - g.level
	end
end

local function linkGrowth(self: SimState, g: Growth)
	local p = self.players[g.owner]
	if p then
		table.insert(p.growths, g)
		p.growthLevels[g.kind] = (p.growthLevels[g.kind] or 0) + g.level
	end
end

local function removeGrowth(self: SimState, g: Growth)
	unlinkGrowth(self, g)
	self.growthByTile[g.tile] = nil
	local list = self.growthList
	local last = list[#list]
	list[g.slot] = last
	last.slot = g.slot
	list[#list] = nil
	self.growthsDirty = true
end

-- Tile i changed hands: its growth goes to the new owner one level lower
-- (gone at level 0, or when the land goes back to neutral). Kinds with
-- keepOnCapture (docks) never drop below level 1, so taking one gets it.
local function captureGrowth(self: SimState, g: Growth, newOwner: number)
	local defs = self.config.Growths
	local keep = defs and defs[g.kind] and defs[g.kind].keepOnCapture
	if not self.players[newOwner] or (g.level <= 1 and not keep) then
		removeGrowth(self, g)
		return
	end
	unlinkGrowth(self, g)
	g.level = math.max(1, g.level - 1)
	g.owner = newOwner
	linkGrowth(self, g)
	self.growthsDirty = true
end

function Sim.setOwner(self: SimState, i: number, newOwner: number)
	local old = buffer.readu8(self.owner, i)
	if old == newOwner or old == VOID then
		return -- void never changes hands
	end
	buffer.writeu8(self.owner, i, newOwner)
	if old == FLORA then
		local taker = self.players[newOwner]
		if taker then
			taker.nutrients += self.config.FloraNutrients or 0 -- the superflora's bounty
		end
	end
	local tilePos = self.tilePos
	local oldP = self.players[old]
	local newP = self.players[newOwner]
	if oldP then
		oldP.tiles -= 1
		-- Swap-remove i from the old owner's tile list.
		local list = oldP.tileList
		local slot = buffer.readu32(tilePos, i * 4)
		local last = list[#list]
		list[slot] = last
		buffer.writeu32(tilePos, last * 4, slot)
		list[#list] = nil
		if oldP.tiles == 0 and newP and oldP.spawned then
			-- Whoever takes the last tile takes the colony's nutrients, plus a
			-- conquest bonus that grows with the biggest it ever was.
			local loot = oldP.nutrients
			local bonus = math.floor(
				(self.config.ConquestBonusBase or 0) + (self.config.ConquestBonusPerTile or 0) * oldP.peakTiles + 0.5
			)
			newP.nutrients += loot + bonus
			oldP.nutrients = 0
			table.insert(self.conquests, { winner = newOwner, loser = old, bonus = bonus, loot = loot })
		end
	end
	if newP then
		newP.tiles += 1
		if newP.tiles > newP.peakTiles then
			newP.peakTiles = newP.tiles
		end
		local list = newP.tileList
		local slot = #list + 1
		list[slot] = i
		buffer.writeu32(tilePos, i * 4, slot)
	end
	if not self.changed[i] then
		self.changed[i] = true
		table.insert(self.changedList, i)
	end
	local g = self.growthByTile[i]
	if g then
		captureGrowth(self, g, newOwner)
	end
end

function Sim.sporeCap(self: SimState, p: Player): number
	return self.config.BaseSporeCap
		+ p.tiles * self.config.SporeCapPerTile
		+ (p.growthLevels.fruiting or 0) * self.fruitCap
end

----------------------------------------------------------------------------
-- Phase 5: Symbiosis pacts
--
-- Two colonies in a pact cannot attack, raft into or launch at each other.
-- A pact forms when one colony requests it and the other requests it back
-- (accepting = requesting back) before the request runs out after
-- PactRequestSeconds. Breaking a pact marks the breaker a Parasite for
-- ParasiteSeconds: everyone pays ParasiteCostMul of the usual price for its land.

local function pactTicks(self: SimState, seconds: number?): number
	return math.floor((seconds or 0) / (self.config.TickSeconds or 0.1) + 0.5)
end

local function canPact(self: SimState, id: number): boolean
	local p = self.players[id]
	return p ~= nil and p.alive and p.spawned
end

function Sim.isAllied(self: SimState, a: number, b: number): boolean
	local set = self.pacts[a]
	if set ~= nil and set[b] == true then
		return true
	end
	-- Team mode: teammates are allies for good.
	local ta = self.teams[a]
	return ta ~= nil and a ~= b and ta == self.teams[b]
end

-- Same team (team mode only).
function Sim.isTeammate(self: SimState, a: number, b: number): boolean
	local ta = self.teams[a]
	return ta ~= nil and a ~= b and ta == self.teams[b]
end

function Sim.isParasite(self: SimState, id: number): boolean
	local u = self.parasiteUntil[id]
	return u ~= nil and self.tickCount < u
end

-- Ticks left on a Parasite mark (0 = none).
function Sim.parasiteTicksLeft(self: SimState, id: number): number
	local u = self.parasiteUntil[id]
	return if u then math.max(0, u - self.tickCount) else 0
end

local function formPact(self: SimState, a: number, b: number)
	self.pacts[a] = self.pacts[a] or {}
	self.pacts[b] = self.pacts[b] or {}
	self.pacts[a][b] = true
	self.pacts[b][a] = true
	if self.pactRequests[a] then
		self.pactRequests[a][b] = nil
	end
	if self.pactRequests[b] then
		self.pactRequests[b][a] = nil
	end
	-- Attacks between them stop; the spores go home.
	for k = #self.attacks, 1, -1 do
		local atk = self.attacks[k]
		if (atk.attacker == a and atk.target == b) or (atk.attacker == b and atk.target == a) then
			local p = self.players[atk.attacker]
			if p then
				p.spores = math.min(self:sporeCap(p), p.spores + atk.spores)
			end
			table.remove(self.attacks, k)
		end
	end
	self.pactsDirty = true
end

-- Ask `to` for a pact (or accept its request). Returns "formed", "sent", or
-- nil and a reason ("self", "dead", "allied").
function Sim.requestPact(self: SimState, from: number, to: number): (string?, string?)
	if from == to then
		return nil, "self"
	end
	if not canPact(self, from) or not canPact(self, to) then
		return nil, "dead"
	end
	if self:isAllied(from, to) then
		return nil, "allied"
	end
	local back = self.pactRequests[to]
	if back and back[from] and back[from] > self.tickCount then
		formPact(self, from, to)
		return "formed", nil
	end
	self.pactRequests[from] = self.pactRequests[from] or {}
	self.pactRequests[from][to] = self.tickCount + math.max(1, pactTicks(self, self.config.PactRequestSeconds or 30))
	self.pactsDirty = true
	return "sent", nil
end

-- `id` turns down `from`'s request. Returns true if there was one.
function Sim.declinePact(self: SimState, id: number, from: number): boolean
	local reqs = self.pactRequests[from]
	if reqs and reqs[id] then
		reqs[id] = nil
		self.pactsDirty = true
		return true
	end
	return false
end

-- `id` breaks its pact with `other` and becomes a Parasite for a while.
function Sim.breakPact(self: SimState, id: number, other: number): boolean
	local set = self.pacts[id]
	if not set or not set[other] or not self.pacts[other] then
		return false -- no pact (teammates cannot break up)
	end
	self.pacts[id][other] = nil
	self.pacts[other][id] = nil
	self.parasiteUntil[id] = self.tickCount + pactTicks(self, self.config.ParasiteSeconds or 120)
	self.pactsDirty = true
	return true
end

-- Forget every pact and request of a colony that left or died.
function Sim.dropPacts(self: SimState, id: number)
	local set = self.pacts[id]
	if set then
		for other in set do
			if self.pacts[other] then
				self.pacts[other][id] = nil
			end
		end
		self.pacts[id] = nil
	end
	self.pactRequests[id] = nil
	for _, reqs in self.pactRequests do
		reqs[id] = nil
	end
	self.parasiteUntil[id] = nil
	self.pactsDirty = true
end

local function stepPacts(self: SimState)
	local now = self.tickCount
	for _, reqs in self.pactRequests do
		for to, untilTick in reqs do
			if untilTick <= now then
				reqs[to] = nil
				self.pactsDirty = true
			end
		end
	end
	for id, untilTick in self.parasiteUntil do
		if untilTick <= now then
			self.parasiteUntil[id] = nil
			self.pactsDirty = true
		end
	end
end

-- One colony's diplomacy, as the Pacts remote sends it: allies, requests
-- it got (incoming) and sent (outgoing), each a list of ids, sorted.
function Sim.pactsOf(self: SimState, id: number): { allies: { number }, incoming: { number }, outgoing: { number } }
	local allies, incoming, outgoing = {}, {}, {}
	local set = self.pacts[id]
	if set then
		for other in set do
			table.insert(allies, other)
		end
	end
	if self.teams[id] then
		for other, p in self.players do
			if (not set or not set[other]) and p.alive and self:isTeammate(id, other) then
				table.insert(allies, other)
			end
		end
	end
	local now = self.tickCount
	local mine = self.pactRequests[id]
	if mine then
		for to, untilTick in mine do
			if untilTick > now then
				table.insert(outgoing, to)
			end
		end
	end
	for from, reqs in self.pactRequests do
		local untilTick = reqs[id]
		if untilTick and untilTick > now then
			table.insert(incoming, from)
		end
	end
	table.sort(allies)
	table.sort(incoming)
	table.sort(outgoing)
	return { allies = allies, incoming = incoming, outgoing = outgoing }
end

-- Every current Parasite with the seconds (at 1x) its mark has left, keyed by tostring(id).
function Sim.parasites(self: SimState): { [string]: number }
	local out = {}
	local tps = 1 / (self.config.TickSeconds or 0.1)
	for id, untilTick in self.parasiteUntil do
		if untilTick > self.tickCount then
			out[tostring(id)] = math.ceil((untilTick - self.tickCount) / tps)
		end
	end
	return out
end

-- True once after any pact, request or Parasite mark changed.
function Sim.takePactsChanged(self: SimState): boolean
	local d = self.pactsDirty
	self.pactsDirty = false
	return d
end

----------------------------------------------------------------------------
-- Players and actions

function Sim.addPlayer(self: SimState, id: number, name: string, isBot: boolean?): Player
	assert(id >= 1 and id <= self.config.MaxPlayers, "player id out of range")
	assert(self.players[id] == nil, "player id already in use")
	local p: Player = {
		id = id,
		name = name,
		spores = self.config.StartSpores,
		tiles = 0,
		alive = true,
		spawned = false,
		nutrients = self.config.StartNutrients or 0,
		tileList = {},
		isBot = isBot == true,
		growths = {},
		growthLevels = {},
		tradeIncome = 0,
		peakTiles = 0,
	}
	self.players[id] = p
	return p
end

-- Stop everything a colony has going: attacks by or at it (spores sent at
-- it go home), rafts and pods, superweapons in flight, pacts and buildings
-- under construction. Used when a colony leaves or replants.
local function clearActivity(self: SimState, id: number)
	for k = #self.attacks, 1, -1 do
		local a = self.attacks[k]
		if a.attacker == id or a.target == id then
			-- Spores sent at a colony that left come home instead of vanishing.
			local attacker = self.players[a.attacker]
			if a.attacker ~= id and attacker then
				attacker.spores += a.spores
			end
			table.remove(self.attacks, k)
		end
	end
	-- Their rafts and pods sink.
	for k = #self.rafts, 1, -1 do
		local r = self.rafts[k]
		if r.owner == id then
			if r.kind == "trade" then
				self.tradePods -= 1
			end
			table.remove(self.rafts, k)
		end
	end
	-- Their superweapons in flight fizzle.
	for k = #self.bombs, 1, -1 do
		if self.bombs[k].owner == id then
			table.remove(self.bombs, k)
		end
	end
	self:dropPacts(id)
	self.shieldUntil[id] = nil
	for k = #self.construction, 1, -1 do
		local c = self.construction[k]
		if c.owner == id then
			table.remove(self.construction, k)
			self.constructionAt[c.tile] = nil
			self.constructionDirty = true
		end
	end
end

function Sim.removePlayer(self: SimState, id: number)
	-- Their land goes back to neutral.
	local p = self.players[id]
	if p then
		local list = p.tileList
		while #list > 0 do
			self:setOwner(list[#list], NEUTRAL)
		end
	end
	clearActivity(self, id)
	self.teams[id] = nil
	self.players[id] = nil
end

-- A colony that was wiped out plants again at neutral tile i, starting fresh:
-- StartSpores, StartNutrients, no pacts, no buildings or construction.
-- Only for a colony that was planted and now holds no land. Returns true on
-- success (false if it cannot respawn or tile i is not neutral land).
function Sim.respawnPlayer(self: SimState, id: number, i: number): boolean
	local p = self.players[id]
	if not p or not p.spawned or (p.alive and p.tiles > 0) then
		return false
	end
	if i < 0 or i >= self.width * self.height or self:ownerAt(i) ~= NEUTRAL then
		return false
	end
	-- Any land left (a dead colony should have none) goes back to neutral.
	local list = p.tileList
	while #list > 0 do
		self:setOwner(list[#list], NEUTRAL)
	end
	clearActivity(self, id)
	p.spores = self.config.StartSpores
	p.nutrients = self.config.StartNutrients or 0
	p.tradeIncome = 0
	p.peakTiles = 0
	p.growths = {}
	p.growthLevels = {}
	p.alive = true
	p.spawned = false
	return self:spawn(id, i)
end

-- Claim a small patch of neutral land around tile i. Returns true on success.
function Sim.spawn(self: SimState, id: number, i: number): boolean
	local p = self.players[id]
	if not p or p.spawned then
		return false
	end
	if i < 0 or i >= self.width * self.height or self:ownerAt(i) ~= NEUTRAL then
		return false
	end
	-- Neutral land within SpawnRadius that is reachable over land, so a
	-- spawn on a river bank or a narrow strait stays on its own side.
	local r = self.config.SpawnRadius
	local r2 = r * r + 1
	local w = self.width
	local cx, cy = i % w, i // w
	self:setOwner(i, id)
	local queue = { i }
	local head = 1
	while head <= #queue do
		local t = queue[head]
		head += 1
		local a, b, c, d = self:neighbors(t)
		for _, j in { a, b, c, d } do
			if j >= 0 and self:ownerAt(j) == NEUTRAL then
				local dx = math.abs(j % w - cx)
				dx = math.min(dx, w - dx)
				local dy = j // w - cy
				if dx <= r and math.abs(dy) <= r and dx * dx + dy * dy <= r2 then
					self:setOwner(j, id)
					table.insert(queue, j)
				end
			end
		end
	end
	p.spawned = true
	local shield = self.config.ShieldSeconds or 0
	if shield > 0 then
		-- Fresh sprout: nobody can attack you for a moment (the clock only runs
		-- while the match is playing, so planting during germination counts from the start).
		self.shieldUntil[id] = self.tickCount + pactTicks(self, shield)
	end
	return true
end

local function isAdjacentTo(self: SimState, i: number, owner: number): boolean
	local a, b, c, d = self:neighbors(i)
	return self:ownerAt(a) == owner
		or self:ownerAt(b) == owner
		or (c >= 0 and self:ownerAt(c) == owner)
		or (d >= 0 and self:ownerAt(d) == owner)
end

-- Defined with the walls below.
local wallLevelAt: (SimState, number, Player) -> number

local function newAttack(attacker: number, target: number, spores: number): Attack
	return {
		attacker = attacker,
		target = target,
		spores = spores,
		buckets = {},
		rd = {},
		head = 0,
		maxBucket = 0,
		limit = 0,
		size = 0,
		fKey = {},
		fBkt = {},
		fSeed = {},
		fOff = {},
		mark = -1,
	}
end

-- Append tile i to bucket b (the queue may move back to b).
local function enqueue(atk: Attack, i: number, b: number)
	local list = atk.buckets[b]
	if not list then
		list = {}
		atk.buckets[b] = list
		atk.rd[b] = 1
	end
	list[#list + 1] = i
	if b > atk.maxBucket then
		atk.maxBucket = b
	end
	if b < atk.head then
		atk.head = b
	end
end

-- Put tile i on the front with this key (or lower its key if it is already
-- there with a higher one).
local function setFront(atk: Attack, i: number, key: number, seed: number, off: number)
	local old = atk.fKey[i]
	if old ~= nil and key >= old - 1e-9 then
		return
	end
	if old == nil then
		atk.size += 1
	end
	local b = math.floor(key)
	atk.fKey[i] = key
	atk.fBkt[i] = b
	atk.fSeed[i] = seed
	atk.fOff[i] = off
	enqueue(atk, i, b)
end

local function dropFront(atk: Attack, i: number)
	if atk.fBkt[i] ~= nil then
		atk.size -= 1
		atk.fKey[i] = nil
		atk.fBkt[i] = nil
		atk.fSeed[i] = nil
		atk.fOff[i] = nil
	end
end

-- Wave delay of crossing tile i: 1 / speed - 1 (0 on plains), with the
-- defender's Chitin Walls dividing the speed.
local function frontDelay(self: SimState, i: number, defender: Player?): number
	local speed = self.terrainSpeed[buffer.readu8(self.terrain, i)] or 1
	if defender and (defender.growthLevels.wall or 0) > 0 then
		local lvl = wallLevelAt(self, i, defender)
		if lvl > 0 then
			speed /= 1 + self.wallSlow * lvl
		end
	end
	return 1 / speed - 1
end

-- Add the target tiles that touch the attacker's land (and are not on the
-- front yet) as seeds at the attack's current level, nearest to `origin`
-- (the clicked tile) first. Walks only the attacker's own tiles, not the
-- whole grid.
local function buildFront(self: SimState, atk: Attack, origin: number)
	local p = self.players[atk.attacker]
	if not p then
		return
	end
	local owner = self.owner
	local target = atk.target
	local found: { number } = {}
	local seen: { [number]: boolean } = {}
	local function consider(n: number)
		if n >= 0 and not seen[n] and atk.fBkt[n] == nil and buffer.readu8(owner, n) == target then
			seen[n] = true
			found[#found + 1] = n
		end
	end
	for _, i in p.tileList do
		local a, b, c, d = self:neighbors(i)
		consider(a)
		consider(b)
		consider(c)
		consider(d)
	end
	local dist: { [number]: number } = {}
	for _, n in found do
		dist[n] = dist2(self, n, origin)
	end
	table.sort(found, function(x: number, y: number): boolean
		local dx, dy = dist[x], dist[y]
		if dx ~= dy then
			return dx < dy
		end
		return x < y
	end)
	local defender = self.players[target]
	local base = math.max(0, atk.limit - 1)
	for _, n in found do
		local off = base + frontDelay(self, n, defender)
		setFront(atk, n, off, n, off)
	end
end

-- Send `share` (0..1) of your spores into whoever owns tile `i`.
-- Returns true if an attack started or grew.
function Sim.attack(self: SimState, id: number, i: number, share: number): boolean
	local p = self.players[id]
	if not p or not p.alive or not p.spawned then
		return false
	end
	if i < 0 or i >= self.width * self.height then
		return false
	end
	local target = self:ownerAt(i)
	if target == WATER or target == WITHERED or target == VOID or target == id then
		return false
	end
	if self:isAllied(id, target) then
		return false -- Symbiosis: allies cannot attack each other
	end
	if target ~= NEUTRAL and self:isShielded(target) then
		return false -- fresh sprout shield
	end
	if share ~= share then
		return false -- NaN
	end
	share = math.clamp(share, 0, 1)
	if target ~= NEUTRAL and target ~= FLORA then
		self.shieldUntil[id] = nil -- attacking someone ends your own shield
	end

	-- Fully surrounded by you: annex the whole pocket at once.
	if self:tryAnnex(id, i) then
		return true
	end

	local send = math.floor(p.spores * share)
	if send < 1 then
		return false
	end

	-- Merge with an existing attack on the same target (its queue keeps its
	-- order; border tiles it does not hold yet join as new seeds).
	for _, a in self.attacks do
		if a.attacker == id and a.target == target then
			p.spores -= send
			a.spores += send
			a.mark = i
			buildFront(self, a, i)
			return true
		end
	end

	local atk = newAttack(id, target, send)
	atk.mark = i
	buildFront(self, atk, i)
	if atk.size == 0 then
		return false -- no shared border
	end
	p.spores -= send
	table.insert(self.attacks, atk)
	return true
end

-- If the connected pocket of `target` land containing tile i (neutral land,
-- or one region of an enemy colony) touches nothing but player id's land, id
-- takes all of it at once. An enemy loses spores in proportion to the land.
-- Stops early as soon as the pocket touches anyone else, water or the map's
-- north/south edge, so it is cheap in the usual case. Returns true if annexed.
function Sim.tryAnnex(self: SimState, id: number, i: number): boolean
	local target = self:ownerAt(i)
	if target == WATER or target == WITHERED or target == id then
		return false
	end
	local limit = self.config.AnnexMaxTiles or 40000
	local seen: { [number]: boolean } = { [i] = true }
	local queue = { i }
	local head = 1
	local touchesMe = false
	while head <= #queue do
		local t = queue[head]
		head += 1
		local a, b, c, d = self:neighbors(t)
		for _, n in { a, b, c, d } do
			if n < 0 then
				return false -- map edge
			end
			if not seen[n] then
				local o = buffer.readu8(self.owner, n)
				if o == target then
					seen[n] = true
					table.insert(queue, n)
					if #queue > limit then
						return false
					end
				elseif o == id then
					touchesMe = true
				else
					return false -- someone else, water or withered land
				end
			end
		end
	end
	if not touchesMe then
		return false
	end
	local defender = self.players[target]
	if defender and defender.tiles > 0 then
		local lost = math.min(1, #queue / defender.tiles)
		defender.spores = math.max(0, defender.spores * (1 - lost))
	end
	for _, t in queue do
		self:setOwner(t, id)
	end
	return true
end

-- Your attacks in progress, for the battle indicator: { target, spores,
-- enemy } where enemy is the defender's spores at home (0 for neutral land).
-- tile: a front tile near where the attack was aimed (-1 before the first
-- tile is taken), where the client floats the spore count.
function Sim.attacksOf(self: SimState, id: number): { { target: number, spores: number, enemy: number, tile: number } }
	local out = {}
	for _, a in self.attacks do
		if a.attacker == id then
			local d = self.players[a.target]
			table.insert(out, {
				target = a.target,
				spores = math.floor(a.spores),
				enemy = if d then math.floor(d.spores) else 0,
				tile = a.mark,
			})
		end
	end
	return out
end

-- Spores coming at colony `id` right now: land attacks on it plus rafts
-- (naval invasions) headed for its land. 0 when nobody is invading.
function Sim.incomingSpores(self: SimState, id: number): number
	local n = 0
	for _, a in self.attacks do
		if a.target == id then
			n += a.spores
		end
	end
	for _, r in self.rafts do
		if r.kind == "raft" and buffer.readu8(self.owner, r.dest) == id then
			n += r.spores
		end
	end
	return math.floor(n)
end

----------------------------------------------------------------------------
-- Tick

-- Spores it costs to take one plains tile owned by `target` (0 = neutral).
function Sim.tileCost(self: SimState, target: number): number
	if target == NEUTRAL then
		return self.config.NeutralTileCost
	end
	local d = self.players[target]
	if not d or d.tiles == 0 then
		return self.config.NeutralTileCost
	end
	local density = d.spores / d.tiles
	-- Enemy land always costs more than neutral land.
	local floor = self.config.NeutralTileCost * (self.config.EnemyMinCostFactor or 1)
	return math.max(floor, density * self.config.EnemyCostPerDensity)
end

-- Highest level of `defender`'s Chitin Walls covering tile i (0 = none).
-- Walks only the defender's own growths, so it is cheap.
function wallLevelAt(self: SimState, i: number, defender: Player): number
	if (defender.growthLevels.wall or 0) <= 0 then
		return 0
	end
	local best = 0
	local r2 = self.wallRadius2
	for _, g in defender.growths do
		if g.kind == "wall" and g.level > best and dist2(self, i, g.tile) <= r2 then
			best = g.level
		end
	end
	return best
end

-- Terrain defense x wall defense, capped at MaxDefenseMul (but never below
-- the terrain alone).
local function wallCostMul(self: SimState, terrainMul: number, level: number): number
	if level <= 0 then
		return terrainMul
	end
	local cap = self.config.MaxDefenseMul or math.huge
	return math.max(terrainMul, math.min(terrainMul * (1 + self.wallDefense * level), cap))
end

-- For an enemy-owned tile i: (cost multiplier incl. terrain and walls,
-- capture-chance divisor from walls). Neutral tiles: terrain only, 1.
function Sim.defenseAt(self: SimState, i: number): (number, number)
	local target = buffer.readu8(self.owner, i)
	local b = buffer.readu8(self.terrain, i)
	if target == NEUTRAL or target == WATER or target == WITHERED then
		return self.neutralCostMul[b] or 1, 1
	end
	if target == FLORA then
		return (self.neutralCostMul[b] or 1) * (self.config.FloraCostMul or 1), 1
	end
	local tm = self.enemyCostMul[b] or 1
	local d = self.players[target]
	local lvl = if d then wallLevelAt(self, i, d) else 0
	return wallCostMul(self, tm, lvl), 1 + self.wallSlow * lvl
end

-- Thriving: a colony whose spore pool sits in the optimal band
-- (Config.OptimalFill, the green zone on the spore bar) earns
-- ThriveNutrientBonus more nutrients, attacks for ThriveAttackDiscount less
-- and is ThriveDefenseBonus harder to take.
function Sim.isThriving(self: SimState, id: number): boolean
	local p = self.players[id]
	if not p or not p.alive or not p.spawned or p.tiles <= 0 then
		return false
	end
	local cap = self:sporeCap(p)
	if cap <= 0 then
		return false
	end
	local band = self.config.OptimalFill
	local fill = p.spores / cap
	return band ~= nil and fill >= (band.low or 0) and fill <= (band.high or 1)
end

-- Cost multiplier from the Thriving perks of the attacker and the defender.
local function thriveMul(self: SimState, attacker: number, target: number): number
	local mul = 1
	if self:isThriving(attacker) then
		mul *= 1 - (self.config.ThriveAttackDiscount or 0)
	end
	if target ~= NEUTRAL and self:isThriving(target) then
		mul *= 1 + (self.config.ThriveDefenseBonus or 0)
	end
	return mul
end

-- Spores it costs to take tile i from `target`: tileCost scaled by terrain
-- (neutral: 1/speed; enemy: defense/sqrt(speed)) and, for enemy land the
-- target still owns, its Chitin Walls.
function Sim.tileCostAt(self: SimState, i: number, target: number): number
	local b = buffer.readu8(self.terrain, i)
	if target == NEUTRAL then
		return self:tileCost(target) * (self.neutralCostMul[b] or 1)
	end
	if target == FLORA then
		return self:tileCost(NEUTRAL) * (self.neutralCostMul[b] or 1) * (self.config.FloraCostMul or 1)
	end
	local mul = self.enemyCostMul[b] or 1
	local d = self.players[target]
	if d and buffer.readu8(self.owner, i) == target then
		mul = wallCostMul(self, mul, wallLevelAt(self, i, d))
	end
	if self:isParasite(target) then
		mul *= self.config.ParasiteCostMul or 1 -- pact breakers are easier to take
	end
	return self:tileCost(target) * mul
end

local function stepAttack(self: SimState, atk: Attack): boolean -- returns false when finished
	local attacker = self.players[atk.attacker]
	if not attacker or not attacker.alive then
		return false
	end
	local defender = self.players[atk.target]
	if atk.target ~= NEUTRAL and atk.target ~= FLORA and (not defender or not defender.alive) then
		attacker.spores += atk.spores
		return false
	end

	local buckets, rd = atk.buckets, atk.rd
	-- Skip fully read buckets: head becomes the lowest bucket with unread entries.
	while atk.head <= atk.maxBucket do
		local list = buckets[atk.head]
		if list and rd[atk.head] <= #list then
			break
		end
		buckets[atk.head] = nil
		rd[atk.head] = nil
		atk.head += 1
	end
	if atk.size <= 0 or atk.head > atk.maxBucket then
		attacker.spores += atk.spores -- nothing left to take: spores come home
		return false
	end
	-- The last layer is done: the wave moves on (gaps left by rough terrain
	-- delays are waited out one layer per tick).
	local cfg = self.config
	if atk.head >= atk.limit then
		atk.limit += cfg.FrontLayersPerTick or 1
	end

	local baseCost = self:tileCost(atk.target)
	if self:isParasite(atk.attacker) then
		baseCost *= self.config.BetrayerAttackCostMul or 1 -- betrayers' attacks are weaker for a while
	end
	baseCost *= thriveMul(self, atk.attacker, atk.target)
	local owner = self.owner
	local terrain = self.terrain
	local target = atk.target
	local costMul = if target == NEUTRAL then self.neutralCostMul else self.enemyCostMul
	local walled = defender ~= nil and (defender.growthLevels.wall or 0) > 0
	-- Tiles per tick: the whole layer, capped by sqrt(spores in the attack)
	-- so a thin trickle of spores cannot sweep a whole continent's border.
	local budget = math.max(cfg.MinTilesPerTick, math.floor(math.sqrt(atk.spores) * cfg.TilesPerSqrtSpore))
	local maxReads = budget * 8 + 64 -- bounds work on superseded / stale entries
	local fBkt, fSeed, fOff = atk.fBkt, atk.fSeed, atk.fOff
	local taken, reads = 0, 0
	local skipped: { number }? = nil -- live tiles we cannot afford right now
	local mark = atk.mark
	local markX, markY = mark % self.width, mark // self.width
	local bestMark, bestD = -1, math.huge
	local w = self.width
	local h = self.height

	while taken < budget and reads < maxReads do
		local b = atk.head
		if b >= atk.limit then
			break
		end
		local list = buckets[b]
		local r = if list then rd[b] else 1
		if not list or r > #list then
			if b >= atk.maxBucket then
				break
			end
			buckets[b] = nil
			rd[b] = nil
			atk.head = b + 1
			continue
		end
		local i = list[r]
		rd[b] = r + 1
		reads += 1
		if fBkt[i] ~= b then
			continue -- superseded by a lower key, or already gone
		end
		if buffer.readu8(owner, i) ~= target or not isAdjacentTo(self, i, atk.attacker) then
			dropFront(atk, i) -- stale
			continue
		end
		local tb = buffer.readu8(terrain, i)
		local tm = costMul[tb] or 1
		local cost = baseCost * tm
		local lossCost = cost -- what the defender loses ignores walls
		if walled then
			local lvl = wallLevelAt(self, i, defender :: Player)
			if lvl > 0 then
				cost = baseCost * wallCostMul(self, tm, lvl)
			end
		end
		if atk.spores < cost then
			if not skipped then
				skipped = {}
			end
			table.insert(skipped :: { number }, i)
			continue
		end
		taken += 1
		atk.spores -= cost
		if defender then
			defender.spores = math.max(0, defender.spores - lossCost * cfg.DefenderLossShare)
		end
		local seed, off = fSeed[i], fOff[i]
		dropFront(atk, i)
		self:setOwner(i, atk.attacker)
		-- Neighbours join the front: key = delays so far + distance from the seed.
		local x = i % w
		if mark >= 0 then
			local mdx = math.abs(x - markX)
			if w - mdx < mdx then
				mdx = w - mdx
			end
			local mdy = i // w - markY
			local md = mdx * mdx + mdy * mdy
			if md < bestD then
				bestMark, bestD = i, md
			end
		end
		local sx, sy = seed % w, seed // w
		for k = 1, 4 do
			local n
			if k == 1 then
				n = if x == 0 then i + w - 1 else i - 1
			elseif k == 2 then
				n = if x == w - 1 then i - w + 1 else i + 1
			elseif k == 3 then
				n = if i < w then -1 else i - w
			else
				n = if i >= (h - 1) * w then -1 else i + w
			end
			if n >= 0 and buffer.readu8(owner, n) == target then
				local noff = off + frontDelay(self, n, defender)
				local dx = math.abs(n % w - sx)
				if w - dx < dx then
					dx = w - dx
				end
				local dy = n // w - sy
				setFront(atk, n, noff + math.sqrt(dx * dx + dy * dy), seed, noff)
			end
		end
	end

	if bestMark >= 0 then
		atk.mark = bestMark -- the floating count follows the front near where it was aimed
	end

	-- Tiles we could not afford stay on the front, at the end of their layer.
	if skipped then
		for _, i in skipped do
			enqueue(atk, i, fBkt[i])
		end
	end

	if atk.size <= 0 or (taken == 0 and skipped ~= nil) or atk.spores < baseCost then
		attacker.spores += atk.spores -- leftover spores come home
		return false
	end
	return true
end

----------------------------------------------------------------------------
-- Growths (buildings): Fruiting Body, Chitin Wall, Spore Dock

local function growthDef(self: SimState, kind: string): any
	local defs = self.config.Growths
	return if defs then defs[kind] else nil
end

-- The growth on tile i, or nil.
function Sim.growthAt(self: SimState, i: number): Growth?
	return self.growthByTile[i]
end

-- Nutrients the next growth / upgrade of `kind` costs player `id`.
function Sim.growthCost(self: SimState, id: number, kind: string): number
	local p = self.players[id]
	local owned = if p then p.growthLevels[kind] or 0 else 0
	for _, c in self.construction do
		if c.owner == id and c.kind == kind then
			owned += 1 -- levels being built count too
		end
	end
	local f = self.config.GrowthCost :: ((string, number) -> number)?
	if f then
		return f(kind, owned)
	end
	local def = growthDef(self, kind)
	return if def then math.floor(def.baseCost * 1.6 ^ owned + 0.5) else math.huge
end

-- True if land tile i touches water (4 neighbours).
function Sim.isCoastal(self: SimState, i: number): boolean
	if i < 0 or i >= self.width * self.height or buffer.readu8(self.owner, i) == WATER then
		return false
	end
	local a, b, c, d = self:neighbors(i)
	local o = self.owner
	return buffer.readu8(o, a) == WATER
		or buffer.readu8(o, b) == WATER
		or (c >= 0 and buffer.readu8(o, c) == WATER)
		or (d >= 0 and buffer.readu8(o, d) == WATER)
end

-- Can player `id` build (or upgrade) a growth of `kind` on tile i?
-- Returns ok, a reason when not ok ("dead", "kind", "tile", "occupied",
-- "maxed", "spacing", "coastal", "nutrients"), and the cost.
function Sim.canBuild(self: SimState, id: number, i: number, kind: string): (boolean, string?, number)
	local p = self.players[id]
	if not p or not p.alive or not p.spawned then
		return false, "dead", 0
	end
	local def = growthDef(self, kind)
	if not def then
		return false, "kind", 0
	end
	if type(i) ~= "number" or i % 1 ~= 0 or i < 0 or i >= self.width * self.height or self:ownerAt(i) ~= id then
		return false, "tile", 0
	end
	if self.constructionAt[i] then
		return false, "building", 0
	end
	local existing = self.growthByTile[i]
	if existing then
		if existing.kind ~= kind then
			return false, "occupied", 0
		end
		if existing.level >= (def.maxLevel or math.huge) then
			return false, "maxed", 0
		end
	else
		-- Keep a player's growths spread out.
		local s = self.config.GrowthMinSpacing or 0
		local w = self.width
		local cx, cy = i % w, i // w
		for dy = -s, s do
			local y = cy + dy
			if y >= 0 and y < self.height then
				for dx = -s, s do
					local j = y * w + (cx + dx) % w
					local g = self.growthByTile[j]
					local c = self.constructionAt[j]
					if (g and g.owner == id) or (c and c.owner == id) then
						return false, "spacing", 0
					end
				end
			end
		end
		if def.coastal and not self:isCoastal(i) then
			return false, "coastal", 0
		end
	end
	local cost = self:growthCost(id, kind)
	if p.nutrients < cost then
		return false, "nutrients", cost
	end
	return true, nil, cost
end

-- Build a growth of `kind` on your tile i, or upgrade the one there.
-- Spends nutrients. Returns true on success.
-- Ticks it takes to build (or upgrade) a growth of `kind`:
-- Growths[kind].buildSeconds * BuildTimeScale (0 = instant).
function Sim.buildTicks(self: SimState, kind: string): number
	local def = growthDef(self, kind) or {}
	local secs = (def.buildSeconds or 0) * (self.config.BuildTimeScale or 1)
	return math.max(0, math.floor(secs / (self.config.TickSeconds or 0.1) + 0.5))
end

-- Finish a growth now (a new one at level 1, or one level up).
local function completeGrowth(self: SimState, id: number, i: number, kind: string)
	local p = self.players[id]
	local g = self.growthByTile[i]
	if g then
		g.level += 1
		p.growthLevels[kind] = (p.growthLevels[kind] or 0) + 1
	else
		local ng: Growth = { tile = i, kind = kind, level = 1, owner = id, slot = #self.growthList + 1 }
		self.growthList[ng.slot] = ng
		self.growthByTile[i] = ng
		linkGrowth(self, ng)
	end
	self.growthsDirty = true
end

-- Start building a growth of `kind` on your tile i, or upgrading the one
-- there. Spends nutrients now; the growth (or its next level) appears after
-- buildTicks(kind) if you still hold the tile. Returns true if started.
function Sim.build(self: SimState, id: number, i: number, kind: string): boolean
	local ok, _, cost = self:canBuild(id, i, kind)
	if not ok then
		return false
	end
	local p = self.players[id]
	p.nutrients -= cost
	local ticks = self:buildTicks(kind)
	if ticks <= 0 then
		completeGrowth(self, id, i, kind)
		return true
	end
	local c: Construction = {
		tile = i,
		kind = kind,
		owner = id,
		startAt = self.tickCount,
		doneAt = self.tickCount + ticks,
		upgrade = self.growthByTile[i] ~= nil,
	}
	table.insert(self.construction, c)
	self.constructionAt[i] = c
	self.constructionDirty = true
	return true
end

-- Finish (or drop) constructions. A tile that changed hands loses its build.
local function stepConstruction(self: SimState)
	if #self.construction == 0 then
		return
	end
	local now = self.tickCount
	for k = #self.construction, 1, -1 do
		local c = self.construction[k]
		local lost = self:ownerAt(c.tile) ~= c.owner or not self.players[c.owner]
		if not lost and c.upgrade then
			local g = self.growthByTile[c.tile]
			lost = g == nil or g.kind ~= c.kind or g.owner ~= c.owner
		end
		if lost or now >= c.doneAt then
			table.remove(self.construction, k)
			self.constructionAt[c.tile] = nil
			self.constructionDirty = true
			if not lost then
				completeGrowth(self, c.owner, c.tile, c.kind)
			end
		end
	end
end

-- Everything under construction, { tile, kind, owner, progress (0..1), upgrade }.
function Sim.constructionSnapshot(self: SimState): { { tile: number, kind: string, owner: number, progress: number, upgrade: boolean } }
	local out = {}
	for _, c in self.construction do
		local total = math.max(1, c.doneAt - c.startAt)
		table.insert(out, {
			tile = c.tile,
			kind = c.kind,
			owner = c.owner,
			progress = math.clamp((self.tickCount - c.startAt) / total, 0, 1),
			upgrade = c.upgrade,
		})
	end
	return out
end

-- True once after any construction started, finished or was lost.
-- Colonies wiped out since the last call: who took the last tile, the
-- conquest bonus and the nutrients looted.
function Sim.takeConquests(self: SimState): { { winner: number, loser: number, bonus: number, loot: number } }
	local list = self.conquests
	self.conquests = {}
	return list
end

function Sim.takeConstructionChanged(self: SimState): boolean
	local d = self.constructionDirty
	self.constructionDirty = false
	return d
end

-- Every growth as { tile, kind, level, owner } (what the Growths remote sends).
function Sim.growthsSnapshot(self: SimState): { { tile: number, kind: string, level: number, owner: number } }
	local out: { { tile: number, kind: string, level: number, owner: number } } = {}
	for k, g in self.growthList do
		out[k] = { tile = g.tile, kind = g.kind, level = g.level, owner = g.owner }
	end
	return out
end

-- True once after any growth was built, upgraded, captured or removed.
function Sim.takeGrowthsChanged(self: SimState): boolean
	local d = self.growthsDirty
	self.growthsDirty = false
	return d
end

----------------------------------------------------------------------------
-- Sea: water components and A* paths

-- Water component per tile (4-connected, wraps east-west; 0 = land). A
-- diagonal sea move needs one of its two orthogonal tiles to be water, so
-- 4-connectivity is exactly "reachable by sea". Built on first use.
local function seaComp(self: SimState): buffer
	local existing = self.seaComp
	if existing then
		return existing
	end
	local w, h = self.width, self.height
	local n = w * h
	local owner = self.owner
	local comp = buffer.create(n * 4)
	local queue: { number } = {}
	local id = 0
	for s = 0, n - 1 do
		if buffer.readu8(owner, s) == WATER and buffer.readu32(comp, s * 4) == 0 then
			id += 1
			buffer.writeu32(comp, s * 4, id)
			queue[1] = s
			local head, tail = 1, 1
			while head <= tail do
				local i = queue[head]
				head += 1
				local x = i % w
				for k = 1, 4 do
					local j
					if k == 1 then
						j = if x == 0 then i + w - 1 else i - 1
					elseif k == 2 then
						j = if x == w - 1 then i - w + 1 else i + 1
					elseif k == 3 then
						j = if i < w then -1 else i - w
					else
						j = if i >= n - w then -1 else i + w
					end
					if j >= 0 and buffer.readu8(owner, j) == WATER and buffer.readu32(comp, j * 4) == 0 then
						buffer.writeu32(comp, j * 4, id)
						tail += 1
						queue[tail] = j
					end
				end
			end
		end
	end
	self.seaComp = comp
	return comp
end

-- Water component of tile i (0 for land).
function Sim.seaComponentAt(self: SimState, i: number): number
	return buffer.readu32(seaComp(self), i * 4)
end

-- Water tiles next to tile i (4 neighbours), in a fixed order.
-- (Sim.waterAround below, for Fleet.)
local function waterAround(self: SimState, i: number): { number }
	local out = {}
	local a, b, c, d = self:neighbors(i)
	for _, j in { a, b, c, d } do
		if j >= 0 and buffer.readu8(self.owner, j) == WATER then
			table.insert(out, j)
		end
	end
	return out
end

local SQRT2 = math.sqrt(2)
local DIR_X = { -1, 1, 0, 0, -1, 1, -1, 1 }
local DIR_Y = { 0, 0, -1, 1, -1, -1, 1, 1 }

local function searchBuffers(self: SimState): any
	local s = self.search
	if not s then
		local n = self.width * self.height
		s = {
			gen = 0,
			expanded = 0,
			stamp = buffer.create(n * 4), -- u32: gen when g/from were set
			closed = buffer.create(n * 4), -- u32: gen when expanded
			g = buffer.create(n * 8), -- f64 cost so far
			from = buffer.create(n * 4), -- i32 previous tile
		}
		self.search = s
	end
	return s
end

-- A* over water tiles (8 neighbours, no squeezing diagonally between two
-- land tiles, wraps east-west) from any of `sources` to any tile in `goals`,
-- aiming at land tile `aim`. Ties break on tile index, so it is
-- deterministic. Returns the water tiles from source to goal, or nil when
-- unreachable or more than maxNodes tiles were expanded.
local function seaPath(
	self: SimState,
	sources: { number },
	goals: { [number]: boolean },
	aim: number,
	maxNodes: number
): { number }?
	local s = searchBuffers(self)
	s.gen += 1
	local hf: { number } = {}
	local ht: { number } = {}
	local gen = s.gen
	local stamp, closed, gb, from = s.stamp, s.closed, s.g, s.from
	local w, h = self.width, self.height
	local owner = self.owner
	local ax, ay = aim % w, aim // w
	local weight = self.config.SeaPathWeight or 1
	local hn = 0

	local function heur(i: number): number
		local dx = math.abs(i % w - ax)
		dx = math.min(dx, w - dx)
		local dy = math.abs(i // w - ay)
		local lo, hi = math.min(dx, dy), math.max(dx, dy)
		-- Weighted (inadmissible) for speed: paths are near-shortest, not exact.
		return math.max(0, hi - lo + SQRT2 * lo - 1) * weight -- goals are next to aim
	end
	-- Binary min-heap on (f, tile): ties break on tile index.
	local function push(f: number, t: number)
		hn += 1
		local k = hn
		while k > 1 do
			local parent = k // 2
			local pf = hf[parent]
			if f > pf or (f == pf and t > ht[parent]) then
				break
			end
			hf[k], ht[k] = pf, ht[parent]
			k = parent
		end
		hf[k], ht[k] = f, t
	end
	local function pop(): number
		local top = ht[1]
		local lf, lt = hf[hn], ht[hn]
		hf[hn], ht[hn] = nil, nil
		hn -= 1
		if hn > 0 then
			local k = 1
			while true do
				local c = k * 2
				if c > hn then
					break
				end
				local cf = hf[c]
				if c < hn then
					local rf = hf[c + 1]
					if rf < cf or (rf == cf and ht[c + 1] < ht[c]) then
						c += 1
						cf = rf
					end
				end
				if cf > lf or (cf == lf and ht[c] > lt) then
					break
				end
				hf[k], ht[k] = hf[c], ht[c]
				k = c
			end
			hf[k], ht[k] = lf, lt
		end
		return top
	end

	for _, src in sources do
		if buffer.readu32(stamp, src * 4) ~= gen then
			buffer.writeu32(stamp, src * 4, gen)
			buffer.writef64(gb, src * 8, 0)
			buffer.writei32(from, src * 4, -1)
			push(heur(src), src)
		end
	end

	local expanded = 0
	while hn > 0 do
		local i = pop()
		if buffer.readu32(closed, i * 4) == gen then
			continue
		end
		buffer.writeu32(closed, i * 4, gen)
		if goals[i] then
			local rev = {}
			local j = i
			while j >= 0 do
				table.insert(rev, j)
				j = buffer.readi32(from, j * 4)
			end
			local path: { number } = {}
			for k = #rev, 1, -1 do
				table.insert(path, rev[k])
			end
			return path
		end
		expanded += 1
		s.expanded += 1 -- running total, for profiling
		if expanded > maxNodes then
			return nil
		end
		local gi = buffer.readf64(gb, i * 8)
		local x, y = i % w, i // w
		for k = 1, 8 do
			local ny = y + DIR_Y[k]
			if ny < 0 or ny >= h then
				continue
			end
			local nx = x + DIR_X[k]
			if nx < 0 then
				nx += w
			elseif nx >= w then
				nx -= w
			end
			local j = ny * w + nx
			if buffer.readu8(owner, j) ~= WATER or buffer.readu32(closed, j * 4) == gen then
				continue
			end
			local step = 1
			if k > 4 then
				if buffer.readu8(owner, y * w + nx) ~= WATER and buffer.readu8(owner, ny * w + x) ~= WATER then
					continue -- would cut between two land tiles
				end
				step = SQRT2
			end
			local ng = gi + step
			if buffer.readu32(stamp, j * 4) ~= gen or ng < buffer.readf64(gb, j * 8) - 1e-9 then
				buffer.writeu32(stamp, j * 4, gen)
				buffer.writef64(gb, j * 8, ng)
				buffer.writei32(from, j * 4, i)
				-- heur(j), inlined (this is the hot loop)
				local dx = if nx > ax then nx - ax else ax - nx
				if w - dx < dx then
					dx = w - dx
				end
				local dy = if ny > ay then ny - ay else ay - ny
				local lo, hi = if dx < dy then dx else dy, if dx < dy then dy else dx
				local hj = hi - lo + SQRT2 * lo - 1
				push(ng + (if hj > 0 then hj * weight else 0), j)
			end
		end
	end
	return nil
end

-- Water route for ships: from any of the water tiles `fromWater` to water
-- tile `toWater` (both ends included), or nil when they are on different
-- seas or the search gives up after maxNodes tiles. Rivers are water too.
function Sim.waterRoute(self: SimState, fromWater: { number }, toWater: number, maxNodes: number?): { number }?
	local comp = seaComp(self)
	local goalComp = buffer.readu32(comp, toWater * 4)
	if goalComp == 0 then
		return nil
	end
	local sources: { number } = {}
	for _, j in fromWater do
		if buffer.readu32(comp, j * 4) == goalComp then
			table.insert(sources, j)
		end
	end
	if #sources == 0 then
		return nil
	end
	return seaPath(self, sources, { [toWater] = true }, toWater, maxNodes or self.config.ShipPathMaxSearch or 30000)
end

function Sim.waterAround(self: SimState, i: number): { number }
	return waterAround(self, i)
end

-- Sea route from land tile `fromTiles` (docks, tried together: the nearest
-- by path wins) to land tile `to`: { dock, water..., to }, or nil.
local function routeBetween(self: SimState, fromTiles: { number }, to: number, maxNodes: number): { number }?
	local comp = seaComp(self)
	local goals: { [number]: boolean } = {}
	local goalComps: { [number]: boolean } = {}
	local anyGoal = false
	for _, j in waterAround(self, to) do
		goals[j] = true
		goalComps[buffer.readu32(comp, j * 4)] = true
		anyGoal = true
	end
	if not anyGoal then
		return nil
	end
	local sources: { number } = {}
	local origin: { [number]: number } = {}
	for _, d in fromTiles do
		for _, j in waterAround(self, d) do
			if origin[j] == nil and goalComps[buffer.readu32(comp, j * 4)] then
				origin[j] = d
				table.insert(sources, j)
			end
		end
	end
	if #sources == 0 then
		return nil -- different seas
	end
	local water = seaPath(self, sources, goals, to, maxNodes)
	if not water then
		return nil
	end
	local path: { number } = {}
	path[1] = origin[water[1]]
	for k, j in water do
		path[k + 1] = j
	end
	path[#water + 2] = to
	return path
end

----------------------------------------------------------------------------
-- Rafts (spores by sea) and Drift Pods (trade)

-- Active spore rafts of player `id`.
function Sim.raftCount(self: SimState, id: number): number
	local c = 0
	for _, r in self.rafts do
		if r.owner == id and r.kind == "raft" then
			c += 1
		end
	end
	return c
end

-- Up to `limit` of player p's coastal tiles on the same water as one of
-- `goalComps`, nearest to tile `aim` first (straight line, x wraps).
local function launchCoasts(self: SimState, p: Player, aim: number, goalComps: { [number]: boolean }, limit: number): { number }
	local comp = seaComp(self)
	local owner = self.owner
	local w = self.width
	local ax, ay = aim % w, aim // w
	local cand: { number } = {}
	local dist: { [number]: number } = {}
	for _, i in p.tileList do
		local a, b, c, d = self:neighbors(i)
		local ok = false
		for _, j in { a, b, c, d } do
			if j >= 0 and buffer.readu8(owner, j) == WATER and goalComps[buffer.readu32(comp, j * 4)] then
				ok = true
				break
			end
		end
		if ok then
			local dx = math.abs(i % w - ax)
			dx = math.min(dx, w - dx)
			local dy = i // w - ay
			dist[i] = dx * dx + dy * dy
			table.insert(cand, i)
		end
	end
	table.sort(cand, function(x, y)
		local dx, dy = dist[x], dist[y]
		return dx < dy or (dx == dy and x < y)
	end)
	for k = #cand, limit + 1, -1 do
		cand[k] = nil
	end
	return cand
end

-- Water components next to land tile i.
local function compsAround(self: SimState, i: number): { [number]: boolean }
	local comp = seaComp(self)
	local out: { [number]: boolean } = {}
	for _, j in waterAround(self, i) do
		out[buffer.readu32(comp, j * 4)] = true
	end
	return out
end

-- Send `share` of your spores by sea to land tile `target` (neutral or
-- enemy). No dock needed: the raft leaves from one of your coastal tiles on
-- the same water (sea, lake or river) as the target, the nearest by path of
-- the few nearest in a straight line. Returns true if a raft launched.
-- maxSearch (optional) caps the path search (default config.RaftMaxSearch).
-- Where a raft aimed at tile `target` really lands (lenient aiming): a click
-- on water lands on the nearest landable shore within 4 tiles; a click
-- inland lands on the nearest coast tile of the same owner (or, for
-- unclaimed land, any unclaimed coast) within RaftSnapRadius. -1 if none.
function Sim.raftLanding(self: SimState, id: number, target: number): number
	local w, h = self.width, self.height
	local o = self:ownerAt(target)
	local function landable(j: number): boolean
		local q = buffer.readu8(self.owner, j)
		return q ~= WATER and q ~= WITHERED and q ~= VOID and q ~= id and not self:isAllied(id, q)
			and next(compsAround(self, j)) ~= nil
	end
	local wantOwner: number? = if o == WATER then nil else o
	if o ~= WATER and landable(target) then
		return target
	end
	local radius = if o == WATER then 4 else (self.config.RaftSnapRadius or 40)
	local cx, cy = target % w, target // w
	for r = 1, radius do
		local best, bd = -1, math.huge
		for dy = -r, r do
			local y = cy + dy
			if y >= 0 and y < h then
				-- only the ring at distance r (Chebyshev)
				local step = if math.abs(dy) == r then 1 else 2 * r
				for dx = -r, r, step do
					local j = y * w + (cx + dx) % w
					local q = buffer.readu8(self.owner, j)
					if (wantOwner == nil or q == wantOwner) and landable(j) then
						local d = dx * dx + dy * dy
						if d < bd or (d == bd and j < best) then
							best, bd = j, d
						end
					end
				end
			end
		end
		if best >= 0 then
			return best
		end
	end
	return -1
end

-- Returns ok, and why not ("dead", "tile", "ally", "shield", "few", "max",
-- "nocoast", "nopath"). The target snaps to a landable coast (Sim.raftLanding).
function Sim.raft(self: SimState, id: number, target: number, share: number, maxSearch: number?): (boolean, string?)
	local p = self.players[id]
	if not p or not p.alive or not p.spawned then
		return false, "dead"
	end
	if type(target) ~= "number" or target % 1 ~= 0 or target < 0 or target >= self.width * self.height then
		return false, "tile"
	end
	local o0 = self:ownerAt(target)
	if o0 ~= WATER and (o0 == id or self:isAllied(id, o0)) then
		return false, "ally"
	end
	target = self:raftLanding(id, target)
	if target < 0 then
		return false, "nocoast"
	end
	local o = self:ownerAt(target)
	if o == WATER or o == WITHERED or o == VOID or o == id or self:isAllied(id, o) then
		return false, "tile"
	end
	if o ~= NEUTRAL and self:isShielded(o) then
		return false, "shield"
	end
	if share ~= share then
		return false, "few"
	end
	local send = math.floor(p.spores * math.clamp(share, 0, 1))
	if send < 1 then
		return false, "few"
	end
	if self:raftCount(id) >= (self.config.MaxRaftsPerPlayer or 1) then
		return false, "max"
	end
	local goalComps = compsAround(self, target)
	if next(goalComps) == nil then
		return false, "nocoast" -- the target is not on any water
	end
	local coasts = launchCoasts(self, p, target, goalComps, self.config.RaftLaunchCandidates or 1)
	if #coasts == 0 then
		return false, "nopath" -- none of your coasts are on that water
	end
	local path = routeBetween(self, coasts, target, maxSearch or self.config.RaftMaxSearch or 40000)
	if not path then
		return false, "nopath"
	end
	p.spores -= send
	local r: Raft = {
		id = self.nextRaftId,
		owner = id,
		kind = "raft",
		spores = send,
		path = path,
		pos = 0,
		speed = self.config.RaftSpeed or 1,
		dest = target,
		value = 0,
	}
	self.nextRaftId += 1
	table.insert(self.rafts, r)
	if o ~= NEUTRAL then
		self.shieldUntil[id] = nil
		self:pushAlert(o, "raft", target, id, send)
	end
	return true, nil
end

-- A raft reached its landing tile: take it (or die trying), then keep
-- spreading from that beachhead as a normal attack.
local function landRaft(self: SimState, r: Raft)
	local p = self.players[r.owner]
	if not p or not p.alive then
		return
	end
	local i = r.dest
	local target = self:ownerAt(i)
	if target == r.owner then
		p.spores += r.spores -- someone else took it for us: spores come home
		return
	end
	if target == WATER then
		return
	end
	if target == WITHERED or self:isAllied(r.owner, target) or (target ~= NEUTRAL and self:isShielded(target)) then
		p.spores += r.spores -- blasted, allied or shielded land: the raft turns back
		self:pushAlert(r.owner, "raftback", i, r.owner, math.floor(r.spores))
		return
	end
	local defender = self.players[target]
	local cost = self:tileCostAt(i, target)
	if self:isParasite(r.owner) then
		cost *= self.config.BetrayerAttackCostMul or 1
	end
	cost *= thriveMul(self, r.owner, target)
	if r.spores < cost then
		if defender then
			defender.spores = math.max(0, defender.spores - r.spores * self.config.DefenderLossShare)
		end
		self:pushAlert(r.owner, "raftlost", i, target, math.floor(r.spores))
		return -- the landing failed; the raft is lost
	end
	r.spores -= cost
	if defender then
		local b = buffer.readu8(self.terrain, i)
		local loss = self:tileCost(target) * (self.enemyCostMul[b] or 1) * self.config.DefenderLossShare
		defender.spores = math.max(0, defender.spores - loss)
	end
	self:setOwner(i, r.owner)
	self:pushAlert(r.owner, "raftlanded", i, target, math.floor(r.spores))
	if r.spores < 1 then
		return
	end
	-- Continue from the beachhead: an attack whose front is the landing
	-- tile's neighbours (merged into an attack on the same target if any).
	local atk: Attack? = nil
	for _, a in self.attacks do
		if a.attacker == r.owner and a.target == target then
			atk = a
			break
		end
	end
	local fresh = atk == nil
	local a: Attack = atk or newAttack(r.owner, target, 0)
	a.mark = i
	local base = math.max(0, a.limit - 1)
	local n1, n2, n3, n4 = self:neighbors(i)
	for _, n in { n1, n2, n3, n4 } do
		if n >= 0 and self:ownerAt(n) == target then
			-- Seeded from the beachhead, so the wave spreads round from it.
			local off = base + frontDelay(self, n, defender)
			setFront(a, n, off + 1, i, off)
		end
	end
	if fresh and a.size == 0 then
		p.spores += r.spores -- nothing left to take there
		return
	end
	a.spores += r.spores
	if fresh then
		table.insert(self.attacks, a)
	end
end

-- A Drift Pod reached its destination dock: both owners get paid.
local function landPod(self: SimState, r: Raft)
	self.tradePods -= 1
	local g = self.growthByTile[r.dest]
	if not g or g.kind ~= "dock" then
		return -- the destination dock is gone
	end
	local sender = self.players[r.owner]
	if sender and sender.alive then
		sender.nutrients += r.value
		sender.tradeIncome += r.value
	end
	local receiver = self.players[g.owner]
	if receiver and receiver ~= sender and receiver.alive then
		receiver.nutrients += r.value
		receiver.tradeIncome += r.value
	end
end

local function stepRafts(self: SimState)
	local rafts = self.rafts
	if #rafts == 0 then
		return
	end
	local keep: { Raft } = {}
	local arrived: { Raft } = {}
	for _, r in rafts do
		r.pos += r.speed
		if r.pos >= #r.path - 1 then
			table.insert(arrived, r)
		else
			table.insert(keep, r)
		end
	end
	self.rafts = keep
	for _, r in arrived do
		if r.kind == "trade" then
			landPod(self, r)
		else
			landRaft(self, r)
		end
	end
end

-- Cached sea route between two docks (water never changes, so routes stay
-- valid). Returns nil if unreachable, or not searched yet because this
-- tick's pathfinding budget is spent.
local function tradeRoute(self: SimState, a: number, b: number): { number }?
	local n = self.width * self.height
	local key = a * n + b
	local cached = self.pathCache[key]
	if cached ~= nil then
		return if cached then cached else nil
	end
	-- Cheap reject: no shared sea.
	local comp = seaComp(self)
	local compsA: { [number]: boolean } = {}
	for _, j in waterAround(self, a) do
		compsA[buffer.readu32(comp, j * 4)] = true
	end
	local shared = false
	for _, j in waterAround(self, b) do
		if compsA[buffer.readu32(comp, j * 4)] then
			shared = true
		end
	end
	local path: { number }? = nil
	if shared then
		if self.pathfindsLeft <= 0 then
			return nil
		end
		self.pathfindsLeft -= 1
		path = routeBetween(self, { a }, b, self.config.TradeMaxSearch or 25000)
	end
	if self.pathCacheSize > 4000 then
		self.pathCache = {}
		self.pathCacheSize = 0
	end
	self.pathCache[key] = path or false
	self.pathCacheSize += 1
	if path then
		local back: { number } = {}
		for k = #path, 1, -1 do
			table.insert(back, path[k])
		end
		self.pathCache[b * n + a] = back
	else
		self.pathCache[b * n + a] = false
	end
	self.pathCacheSize += 1
	return path
end

-- Water components a coastal tile touches (cached; water never changes).
local function seasOf(self: SimState, i: number): { [number]: boolean }
	local cached = self.seasAt[i]
	if cached then
		return cached
	end
	local comp = seaComp(self)
	local set: { [number]: boolean } = {}
	for _, j in waterAround(self, i) do
		set[buffer.readu32(comp, j * 4)] = true
	end
	self.seasAt[i] = set
	return set
end

-- Dock g launches a Drift Pod to a dock of another colony (or, if there is
-- none, another of its own docks).
local function launchPod(self: SimState, g: Growth)
	local p = self.players[g.owner]
	if not p or not p.alive then
		return
	end
	-- Docks on the same sea, other colonies' first. Of those, one of the
	-- few nearest (as the crow flies): routes stay short to search and the
	-- same pairs repeat, so the route cache keeps hitting.
	local mySeas = seasOf(self, g.tile)
	local others: { Growth } = {}
	local own: { Growth } = {}
	for _, d in self.growthList do
		if d.kind == "dock" and d ~= g then
			local shared = false
			for c in seasOf(self, d.tile) do
				if mySeas[c] then
					shared = true
					break
				end
			end
			if shared then
				table.insert(if d.owner ~= g.owner then others else own, d)
			end
		end
	end
	local cands = if #others > 0 then others else own
	if #cands == 0 then
		return
	end
	local cfg = self.config
	local near = math.min(#cands, cfg.TradePartners or 4)
	for k = 1, near do -- partial selection sort by distance, ties by tile
		local best = k
		local bd = dist2(self, g.tile, cands[k].tile)
		for m = k + 1, #cands do
			local dm = dist2(self, g.tile, cands[m].tile)
			if dm < bd or (dm == bd and cands[m].tile < cands[best].tile) then
				best, bd = m, dm
			end
		end
		cands[k], cands[best] = cands[best], cands[k]
	end
	do
		local d = cands[math.floor(self:random() * near) + 1]
		local path = tradeRoute(self, g.tile, d.tile)
		if path then
			local def = growthDef(self, "dock") or {}
			local value = ((cfg.TradeBaseNutrients or 0) + (cfg.TradeNutrientsPerTile or 0) * (#path - 1))
				* (1 + (def.tradePerLevel or 0) * (g.level - 1))
			table.insert(self.rafts, {
				id = self.nextRaftId,
				owner = g.owner,
				kind = "trade",
				spores = 0,
				path = path,
				pos = 0,
				speed = cfg.TradeSpeed or 1,
				dest = d.tile,
				value = value,
			})
			self.nextRaftId += 1
			self.tradePods += 1
			return
		end
	end
end

local function stepTrade(self: SimState)
	local cfg = self.config
	local interval = cfg.TradeIntervalTicks
	if not interval or interval <= 0 or #self.growthList == 0 then
		return
	end
	self.pathfindsLeft = cfg.TradePathfindsPerTick or 1
	local maxPods = cfg.MaxTradePods or 0
	local t = self.tickCount
	for _, g in self.growthList do
		if self.tradePods >= maxPods then
			break
		end
		if g.kind == "dock" and (t + g.tile) % interval == 0 then
			launchPod(self, g)
		end
	end
end

-- Every raft and pod in flight as { id, owner, x, y, kind, spores? }, x/y
-- in tile coordinates (tile centre = index + 0.5), interpolated along the
-- path. alpha (0..1, optional) moves each one that share of a tick ahead,
-- for smooth drawing between ticks.
function Sim.raftsSnapshot(
	self: SimState,
	alpha: number?
): { { id: number, owner: number, x: number, y: number, kind: string, spores: number? } }
	local out: { { id: number, owner: number, x: number, y: number, kind: string, spores: number? } } = {}
	local w = self.width
	for k, r in self.rafts do
		local path = r.path
		local pos = math.clamp(r.pos + r.speed * (alpha or 0), 0, #path - 1)
		local seg = math.floor(pos)
		local f = pos - seg
		local a = path[seg + 1]
		local b = path[math.min(seg + 2, #path)]
		local ax, ay = a % w, a // w
		local dx = b % w - ax
		if dx > w / 2 then
			dx -= w
		elseif dx < -w / 2 then
			dx += w
		end
		local dy = b // w - ay
		out[k] = {
			id = r.id,
			owner = r.owner,
			x = (ax + 0.5 + dx * f) % w,
			y = ay + 0.5 + dy * f,
			kind = r.kind,
			spores = if r.kind == "raft" then math.floor(r.spores) else nil,
		}
	end
	return out
end

----------------------------------------------------------------------------
-- Phase 4: superweapons (Blight Pits launch them, Spore Nets intercept them)

local function weaponDef(self: SimState, kind: string): any
	local defs = self.config.Weapons
	return if defs then defs[kind] else nil
end

-- A growth loses one level (gone at level 0), e.g. hit by a Wither Pod.
-- Also Sim.damageGrowth (warships shell coastal buildings).
local function damageGrowth(self: SimState, g: Growth)
	if g.level <= 1 then
		removeGrowth(self, g)
		return
	end
	unlinkGrowth(self, g)
	g.level -= 1
	linkGrowth(self, g)
	self.growthsDirty = true
end

Sim.damageGrowth = damageGrowth

-- Ticks a launch slot of a Blight Pit of this level stays busy.
function Sim.pitReloadTicks(self: SimState, level: number): number
	local def = growthDef(self, "pit") or {}
	local base = self.config.PitReloadTicks or 200
	local mul = math.max(def.minReloadMul or 0.4, (def.reloadMulPerLevel or 1) ^ (math.max(1, level) - 1))
	return math.max(1, math.floor(base * mul + 0.5))
end

-- Free launch slots of a Blight Pit right now (one slot per level).
local function freeSlots(self: SimState, g: Growth): number
	local busy = g.busy
	if not busy then
		return g.level
	end
	local t = self.tickCount
	for k = #busy, 1, -1 do
		if busy[k] <= t then
			table.remove(busy, k)
		end
	end
	return math.max(0, g.level - #busy)
end

-- Straight-line (not wrapped: bombs fly across the map, never around it)
-- squared distance between tile centres.
local function flatDist2(self: SimState, i: number, j: number): number
	local w = self.width
	local dx = i % w - j % w
	local dy = i // w - j // w
	return dx * dx + dy * dy
end

-- Free launch slots over all of player id's Blight Pits, and their total.
function Sim.launchSlots(self: SimState, id: number): (number, number)
	local p = self.players[id]
	if not p then
		return 0, 0
	end
	local free, total = 0, 0
	for _, g in p.growths do
		if g.kind == "pit" then
			free += freeSlots(self, g)
			total += g.level
		end
	end
	return free, total
end

-- Can player `id` launch weapon `kind` at tile `target`? Returns ok, a
-- reason when not ok ("dead", "kind", "tile", "grace", "nopit", "reload",
-- "nutrients"), the cost, and the Blight Pit it would launch from (the
-- nearest to the target with a free slot).
function Sim.canLaunch(self: SimState, id: number, target: number, kind: string): (boolean, string?, number, Growth?)
	local p = self.players[id]
	if not p or not p.alive or not p.spawned then
		return false, "dead", 0, nil
	end
	local def = weaponDef(self, kind)
	if not def then
		return false, "kind", 0, nil
	end
	if type(target) ~= "number" or target % 1 ~= 0 or target < 0 or target >= self.width * self.height then
		return false, "tile", 0, nil
	end
	local cost = def.cost or 0
	if self:isAllied(id, self:ownerAt(target)) then
		return false, "ally", cost, nil
	end
	if self:isShielded(self:ownerAt(target)) then
		return false, "shield", cost, nil
	end
	if self.tickCount < self.graceTicks then
		return false, "grace", cost, nil
	end
	local best: Growth? = nil
	local bd = math.huge
	local anyPit = false
	for _, g in p.growths do
		if g.kind == "pit" then
			anyPit = true
			if freeSlots(self, g) > 0 then
				local d = flatDist2(self, g.tile, target)
				if d < bd or (d == bd and best and g.tile < best.tile) then
					best, bd = g, d
				end
			end
		end
	end
	if not anyPit then
		return false, "nopit", cost, nil
	end
	if not best then
		return false, "reload", cost, nil
	end
	if p.nutrients < cost then
		return false, "nutrients", cost, best
	end
	return true, nil, cost, best
end

-- Launch weapon `kind` (a key of config.Weapons) at tile `target` from your
-- nearest Blight Pit with a free slot. Spends nutrients. Returns true on
-- success (and the reason from canLaunch when refused).
function Sim.launch(self: SimState, id: number, target: number, kind: string): (boolean, string?)
	local ok, why, cost, pit = self:canLaunch(id, target, kind)
	if not ok or not pit then
		return false, why
	end
	local p = self.players[id]
	p.nutrients -= cost
	local busy = pit.busy or {}
	pit.busy = busy
	table.insert(busy, self.tickCount + self:pitReloadTicks(pit.level))
	local w = self.width
	local def = weaponDef(self, kind)
	local sx, sy = pit.tile % w + 0.5, pit.tile // w + 0.5
	local tx, ty = target % w + 0.5, target // w + 0.5
	local dist = math.sqrt((tx - sx) ^ 2 + (ty - sy) ^ 2)
	local b: Bomb = {
		id = self.nextBombId,
		owner = id,
		kind = kind,
		dst = target,
		sx = sx,
		sy = sy,
		tx = tx,
		ty = ty,
		t = 0,
		step = math.min(1, (def.flightSpeed or 3) / math.max(1, dist)),
		tried = {},
	}
	self.nextBombId += 1
	table.insert(self.bombs, b)
	self.shieldUntil[id] = nil
	-- Warn whoever owns the target and anyone with land in the blast.
	local warned: { [number]: boolean } = {}
	local r = (def.radius or 1) + (def.scatter or 0)
	for _, dy in { -r, 0, r } do
		for _, dx in { -r, 0, r } do
			local yy = target // w + dy
			if yy >= 0 and yy < self.height then
				local o = self:ownerAt(yy * w + (target % w + dx) % w)
				if o >= 1 and o <= 250 and o ~= id and not warned[o] then
					warned[o] = true
					self:pushAlert(o, "bomb", target, id, kind)
				end
			end
		end
	end
	return true, nil
end

local MAX_BLAST_EVENTS = 512 -- the server drains them every frame; tests may not

local function pushBlastEvent(self: SimState, ev: BlastEvent)
	local list = self.blastEvents
	if #list >= MAX_BLAST_EVENTS then
		table.remove(list, 1)
	end
	table.insert(list, ev)
end

-- Blast every land tile within `radius` of tile (cx, cy) back to neutral
-- wilderness, which anyone can retake by normal attacks and expansion.
-- Colonies lose the tiles and spores (in proportion to the tiles lost, plus a
-- flat amount per tile of theirs in the radius). Growths in the radius are
-- destroyed (destroyGrowths) or lose a level; a tile whose growth survives
-- stands. (WITHERED land is no longer made; stepWither only recovers any
-- left over.)
-- spare: a colony whose land (and its allies' land) the blast skips: Spore
-- Burst never hits its own launcher.
local function blastAt(
	self: SimState,
	cx: number,
	cy: number,
	radius: number,
	kind: string,
	destroyGrowths: boolean,
	spare: number?
)
	local cfg = self.config
	local w, h = self.width, self.height
	local r = math.max(0, math.floor(radius))
	local r2 = radius * radius + radius -- a rounder disc than r^2
	local owner = self.owner
	local before: { [number]: number } = {}
	local ownedIn: { [number]: number } = {}
	local lost: { [number]: number } = {}
	local victims: { number } = {}
	for dy = -r, r do
		local y = cy + dy
		if y < 0 or y >= h then
			continue
		end
		for dx = -r, r do
			local d2 = dx * dx + dy * dy
			if d2 > r2 then
				continue
			end
			local i = y * w + (cx + dx) % w
			local o = buffer.readu8(owner, i)
			if o == WATER then
				continue
			end
			if spare and (o == spare or self:isAllied(spare, o)) then
				continue -- your own and your allies' land are left alone
			end
			local victim = if o ~= NEUTRAL and o ~= WITHERED then self.players[o] else nil
			if victim and before[o] == nil then
				before[o] = victim.tiles
				ownedIn[o] = 0
				lost[o] = 0
				table.insert(victims, o)
			end
			if victim then
				ownedIn[o] += 1
			end
			local g = self.growthByTile[i]
			if g then
				if destroyGrowths then
					removeGrowth(self, g)
				else
					damageGrowth(self, g)
					if self.growthByTile[i] then
						continue -- the growth held: its tile stands
					end
				end
			end
			-- The land turns into Superflora of Life: irradiated, overgrown
			-- wilderness that no colony owns and anyone can retake.
			if o ~= FLORA then
				self:setOwner(i, FLORA)
				if victim then
					lost[o] += 1
				end
			end
		end
	end
	local share = cfg.WitherSporeLossMul or 1
	local flat = cfg.WitherFlatSporesPerTile or 0
	for _, o in victims do
		local p = self.players[o]
		local loss = flat * ownedIn[o]
		if before[o] > 0 then
			loss += p.spores * math.min(1, lost[o] / before[o] * share)
		end
		p.spores = math.max(0, p.spores - loss)
	end
	pushBlastEvent(self, { x = cx + 0.5, y = cy + 0.5, radius = radius, kind = kind, intercepted = false })
end

-- A bomb reached its target.
local function explode(self: SimState, b: Bomb)
	local def = weaponDef(self, b.kind) or {}
	local w, h = self.width, self.height
	local cx, cy = b.dst % w, b.dst // w
	local count = def.count or 0
	if count > 0 then
		-- Spore Burst: sub-blasts scattered over a wide disc around the target.
		local scatter = def.scatter or 0
		for _ = 1, count do
			local ang = self:random() * 2 * math.pi
			local dist = scatter * math.sqrt(self:random())
			local x = math.floor(cx + 0.5 + math.cos(ang) * dist) % w
			local y = math.clamp(math.floor(cy + 0.5 + math.sin(ang) * dist), 0, h - 1)
			blastAt(self, x, y, def.radius or 1, b.kind, def.destroysGrowths == true, b.owner)
		end
	else
		blastAt(self, cx, cy, def.radius or 1, b.kind, def.destroysGrowths == true)
	end
end

-- Bombs fly on; an enemy Spore Net in range fires once at each bomb (then
-- reloads) and may knock it down; the rest explode on arrival.
local function stepBombs(self: SimState)
	local bombs = self.bombs
	if #bombs == 0 then
		return
	end
	local netDef = growthDef(self, "net") or {}
	local nr2 = (netDef.radius or 0) ^ 2
	local chances = netDef.interceptChance or {}
	local gap = self.config.NetShotGapTicks or 3
	local recharge = self.config.NetRechargeTicks or 150
	local w = self.width
	local now = self.tickCount
	local keep: { Bomb } = {}
	local arrived: { Bomb } = {}
	for _, b in bombs do
		b.t = math.min(1, b.t + b.step)
		local x = b.sx + (b.tx - b.sx) * b.t
		local y = b.sy + (b.ty - b.sy) * b.t
		local hit = false
		if nr2 > 0 then
			for _, g in self.growthList do
				if g.kind ~= "net" or g.owner == b.owner or b.tried[g] or (g.ready or 0) > now then
					continue
				end
				if self:isAllied(g.owner, b.owner) then
					continue -- allies' weapons fly over
				end
				-- Charges: one shot per level, then a full recharge.
				local charges = g.charges or g.level
				if charges <= 0 then
					g.charges = g.level
					charges = g.level
				end
				local dx = math.abs(g.tile % w + 0.5 - x)
				if w - dx < dx then
					dx = w - dx
				end
				local dy = g.tile // w + 0.5 - y
				if dx * dx + dy * dy <= nr2 then
					b.tried[g] = true
					charges -= 1
					g.charges = charges
					g.ready = now + (if charges <= 0 then recharge else gap)
					-- by level; past the table each level adds 3% (at most 95%)
					local chance = chances[math.min(g.level, #chances)] or 0
					if g.level > #chances then
						chance = math.min(0.95, chance + 0.03 * (g.level - #chances))
					end
					if self:random() < chance then
						hit = true
						break
					end
				end
			end
		end
		if hit then
			local def = weaponDef(self, b.kind) or {}
			pushBlastEvent(self, {
				x = x % w,
				y = y,
				radius = def.radius or 1,
				kind = b.kind,
				intercepted = true,
			})
		elseif b.t >= 1 then
			table.insert(arrived, b)
		else
			table.insert(keep, b)
		end
	end
	self.bombs = keep
	for _, b in arrived do
		explode(self, b)
	end
end

-- Withered tiles whose time is up turn back into neutral land.
local function stepWither(self: SimState)
	local t = self.tickCount
	local q = self.witherQueue[t]
	if not q then
		return
	end
	self.witherQueue[t] = nil
	local until_ = self.witherUntil
	for _, i in q do
		if until_[i] == t then
			until_[i] = nil
			if buffer.readu8(self.owner, i) == WITHERED then
				self:setOwner(i, NEUTRAL)
			end
		end
	end
end

-- Every bomb in flight as { id, owner, kind, sx, sy, tx, ty, t } (what the
-- Bombs remote sends): start and target tile-centre coordinates and the
-- progress t (0..1). alpha (0..1, optional) moves each that share of a tick
-- ahead, for smooth drawing between ticks.
function Sim.bombsSnapshot(
	self: SimState,
	alpha: number?
): { { id: number, owner: number, kind: string, sx: number, sy: number, tx: number, ty: number, t: number } }
	local out = {}
	for k, b in self.bombs do
		out[k] = {
			id = b.id,
			owner = b.owner,
			kind = b.kind,
			sx = b.sx,
			sy = b.sy,
			tx = b.tx,
			ty = b.ty,
			t = math.min(1, b.t + b.step * (alpha or 0)),
		}
	end
	return out
end

-- Blasts and interceptions since the last call (what the Blasts remote sends,
-- one event each).
function Sim.takeBlasts(self: SimState): { BlastEvent }
	local list = self.blastEvents
	self.blastEvents = {}
	return list
end

----------------------------------------------------------------------------
-- Extras: spawn shield, recall, aid between allies, teams, alerts

-- Is colony id under its fresh-sprout shield (nobody can attack it)?
function Sim.isShielded(self: SimState, id: number): boolean
	local u = self.shieldUntil[id]
	return u ~= nil and self.tickCount < u
end

-- Seconds (at 1x) left on every shield, keyed by tostring(id).
function Sim.shields(self: SimState): { [string]: number }
	local out = {}
	local tps = 1 / (self.config.TickSeconds or 0.1)
	for id, u in self.shieldUntil do
		if u > self.tickCount then
			out[tostring(id)] = math.ceil((u - self.tickCount) / tps)
		end
	end
	return out
end

-- Something is coming at colony `to` (only colonies get alerts).
function Sim.pushAlert(self: SimState, to: number, kind: string, tile: number, from: number, detail: any)
	if to < 1 or to > 250 or not self.players[to] then
		return
	end
	if #self.alerts < 256 then
		table.insert(self.alerts, { to = to, kind = kind, tile = tile, from = from, detail = detail })
	end
end

function Sim.takeAlerts(self: SimState): { Alert }
	local list = self.alerts
	self.alerts = {}
	return list
end

-- Call back attacks: colony id's attacks on `target` (an owner code, or -1
-- for every attack). RecallKeep of their spores come home (never past the
-- cap). Returns the spores that came back.
function Sim.recall(self: SimState, id: number, target: number): number
	local p = self.players[id]
	if not p or not p.alive then
		return 0
	end
	local keep = self.config.RecallKeep or 0.8
	local back = 0
	for k = #self.attacks, 1, -1 do
		local a = self.attacks[k]
		if a.attacker == id and (target == -1 or a.target == target) then
			back += math.floor(a.spores * keep)
			table.remove(self.attacks, k)
		end
	end
	if back > 0 then
		local cap = self:sporeCap(p)
		back = math.min(back, math.max(0, cap - p.spores))
		p.spores += back
	end
	return back
end

-- Send `share` of your spores (kind "spores") or nutrients (kind
-- "nutrients") to an ally. Spores never fill the ally past its cap (the rest
-- stay home). At most one shipment per AidMinSeconds. Returns the amount sent.
function Sim.sendAid(self: SimState, from: number, to: number, kind: string, share: number): number
	local p, q = self.players[from], self.players[to]
	if not p or not q or from == to or not p.alive or not q.alive or not p.spawned or not q.spawned then
		return 0
	end
	if not self:isAllied(from, to) or share ~= share then
		return 0
	end
	local last = self.lastAid[from]
	if last and self.tickCount - last < pactTicks(self, self.config.AidMinSeconds or 1) then
		return 0
	end
	share = math.clamp(share, 0, 1)
	local amount = 0
	if kind == "spores" then
		amount = math.floor(math.min(p.spores * share, math.max(0, self:sporeCap(q) - q.spores)))
		if amount < 1 then
			return 0
		end
		p.spores -= amount
		q.spores += amount
	elseif kind == "nutrients" then
		amount = math.floor(p.nutrients * share)
		if amount < 1 then
			return 0
		end
		p.nutrients -= amount
		q.nutrients += amount
	else
		return 0
	end
	self.lastAid[from] = self.tickCount
	self:pushAlert(to, "aid", -1, from, { kind = kind, amount = amount })
	return amount
end

-- Team mode: teams[id] = team number for every colony on a team (others are
-- on none). Attacks between new teammates stop and their spores go home.
function Sim.setTeams(self: SimState, teams: { [number]: number })
	self.teams = teams
	for k = #self.attacks, 1, -1 do
		local atk = self.attacks[k]
		if self:isTeammate(atk.attacker, atk.target) then
			local p = self.players[atk.attacker]
			if p then
				p.spores = math.min(self:sporeCap(p), p.spores + atk.spores)
			end
			table.remove(self.attacks, k)
		end
	end
	self.pactsDirty = true
end

function Sim.tick(self: SimState)
	self.tickCount += 1

	-- Blasted land whose time is up recovers.
	stepWither(self)

	-- Rafts and pods move first, so a landing spreads this tick.
	stepRafts(self)

	-- Superweapons fly, get intercepted or explode.
	stepBombs(self)

	-- Spreading
	for k = #self.attacks, 1, -1 do
		if not stepAttack(self, self.attacks[k]) then
			table.remove(self.attacks, k)
		end
	end

	-- Regrowth, income and elimination
	for _, p in self.players do
		if p.spawned and p.alive and p.tiles == 0 then
			p.alive = false
			p.spores = 0
			self:dropPacts(p.id)
		end
		if p.alive and p.spawned then
			p.spores = math.min(self:sporeCap(p), p.spores + self:regrowth(p))
			p.nutrients += self:income(p)
		end
	end

	-- Docks launch Drift Pods.
	stepTrade(self)

	-- Buildings finish (or are lost with their tile).
	stepConstruction(self)

	-- Symbiosis requests and Parasite marks run out.
	stepPacts(self)
end

-- Spores regrown per tick for a pool of `spores` out of `cap`, plus a flat
-- `bonus` (Fruiting Bodies). The "optimal troops" curve: fastest at
-- RegrowthPeakFill of the cap (a Gaussian falloff below it down to
-- RegrowthFloor of the peak when empty, ~27% at 5% full), and dropping to
-- nothing as the pool fills ((1 - d^2)^2 above the peak), so both hoarding
-- and dumping everything slow you down. Config.OptimalFill is the band where
-- it is at least ~85% of the peak. Used by the sim, the server's Stats
-- (sporesPerSecond) and the client.
function Sim.regrowthPerTick(config: any, spores: number, cap: number, bonus: number?): number
	if cap <= 0 or spores >= cap then
		return 0
	end
	local x = math.max(0, spores / cap)
	local peak = config.RegrowthPeakFill or 0.45
	local shape
	if x <= peak then
		local d = (peak - x) / (config.RegrowthLowWidth or 0.31)
		local floor = config.RegrowthFloor or 0.1
		shape = floor + (1 - floor) * math.exp(-d * d)
	else
		local d = (x - peak) / (1 - peak)
		local q = 1 - d * d
		shape = q * q
	end
	return math.max(config.MinRegrowth or 0, config.RegrowthRate * cap * shape) + (bonus or 0)
end

-- Spores regrown this tick for player p (see regrowthPerTick).
function Sim.regrowth(self: SimState, p: Player): number
	local bonus = (p.growthLevels.fruiting or 0) * self.fruitRegrowth
	return Sim.regrowthPerTick(self.config, p.spores, self:sporeCap(p), bonus)
end

-- Net spores gained per tick right now (regrowth, never past the cap).
function Sim.netRegrowth(self: SimState, p: Player): number
	if not p.alive or not p.spawned then
		return 0
	end
	return math.max(0, math.min(self:regrowth(p), self:sporeCap(p) - p.spores))
end

-- Nutrients earned per tick from land (trade comes on top).
function Sim.income(self: SimState, p: Player): number
	if not p.alive or not p.spawned then
		return 0
	end
	local base = self.config.BaseNutrients + self.config.NutrientsPerTile * p.tiles
	if self:isThriving(p.id) then
		base *= 1 + (self.config.ThriveNutrientBonus or 0)
	end
	return base
end

-- A random tile owned by `id` (or -1). Deterministic via sim:random().
function Sim.randomTileOf(self: SimState, id: number): number
	local p = self.players[id]
	if not p or #p.tileList == 0 then
		return -1
	end
	local list = p.tileList
	return list[math.floor(self:random() * #list) + 1]
end

-- The n biggest living colonies, as { id, name, tiles }, ties broken by id.
function Sim.topColonies(
	self: SimState,
	n: number
): { { id: number, name: string, tiles: number, spores: number, nutrients: number, bot: boolean } }
	local all: { Player } = {}
	for _, p in self.players do
		if p.alive and p.spawned and p.tiles > 0 then
			table.insert(all, p)
		end
	end
	table.sort(all, function(a: Player, b: Player)
		if a.tiles ~= b.tiles then
			return a.tiles > b.tiles
		end
		return a.id < b.id
	end)
	local out = {}
	for k = 1, math.min(n, #all) do
		local p = all[k]
		out[k] = {
			id = p.id,
			name = p.name,
			tiles = p.tiles,
			spores = math.floor(p.spores),
			nutrients = math.floor(p.nutrients),
			bot = p.isBot == true,
		}
	end
	return out
end

-- Every current colony's name keyed by tostring(id) (string keys survive
-- Roblox remotes): what the server's Names remote and GetSnapshot send.
function Sim.namesMap(self: SimState): { [string]: string }
	local out: { [string]: string } = {}
	for id, p in self.players do
		out[tostring(id)] = p.name
	end
	return out
end

-- Spores currently out spreading for a player (shown on the HUD).
function Sim.sporesInFlight(self: SimState, id: number): number
	local total = 0
	for _, a in self.attacks do
		if a.attacker == id then
			total += a.spores
		end
	end
	for _, r in self.rafts do
		if r.owner == id then
			total += r.spores
		end
	end
	return total
end

----------------------------------------------------------------------------
-- Networking helpers

-- Changed tiles since the last call, packed as (u32 index, u8 owner) records.
function Sim.takeChanges(self: SimState): buffer?
	local n = #self.changedList
	if n == 0 then
		return nil
	end
	local out = buffer.create(n * 5)
	for k, i in self.changedList do
		local o = (k - 1) * 5
		buffer.writeu32(out, o, i)
		buffer.writeu8(out, o + 4, buffer.readu8(self.owner, i))
	end
	self.changed = {}
	self.changedList = {}
	return out
end

-- A full copy of the owner grid, for players who just joined.
function Sim.snapshot(self: SimState): buffer
	local copy = buffer.create(buffer.len(self.owner))
	buffer.copy(copy, 0, self.owner)
	return copy
end

-- The owner grid run-length encoded, for players who just joined (what
-- GetSnapshot sends): 5-byte records (u8 owner, u32 little-endian run
-- length), row-major from tile 0; the run lengths add up to width * height.
-- About 30 KB for the 1000 x 400 map instead of 400 KB raw.
function Sim.snapshotRLE(self: SimState): buffer
	local o = self.owner
	local n = buffer.len(o)
	local runs = 0
	local prev = -1
	for i = 0, n - 1 do
		local v = buffer.readu8(o, i)
		if v ~= prev then
			runs += 1
			prev = v
		end
	end
	local out = buffer.create(runs * 5)
	local k = -1
	prev = -1
	local start = 0
	for i = 0, n do
		local v = if i < n then buffer.readu8(o, i) else -1
		if v ~= prev then
			if k >= 0 then
				buffer.writeu8(out, k * 5, prev)
				buffer.writeu32(out, k * 5 + 1, i - start)
			end
			k += 1
			prev = v
			start = i
		end
	end
	return out
end

-- Decode a snapshotRLE buffer back into a raw owner grid of `n` tiles
-- (u8 per tile). Shared with the client.
function Sim.decodeRLE(rle: buffer, n: number): buffer
	local out = buffer.create(n)
	local i = 0
	for k = 0, buffer.len(rle) // 5 - 1 do
		local v = buffer.readu8(rle, k * 5)
		local len = math.min(buffer.readu32(rle, k * 5 + 1), n - i)
		if v ~= 0 then
			buffer.fill(out, i, v, len)
		end
		i += len
	end
	return out
end

return Sim
