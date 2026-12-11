--!strict
-- Sporefall simulation: the tile grid, spore pools and spreading.
--
-- Pure Luau with no Roblox APIs, so it runs in Studio and in the standalone
-- `luau` CLI (see tests/sim_test.luau). It is deterministic: the same seed and
-- the same actions in the same ticks always give the same world.
--
-- Tile owner codes: 0 = neutral land, 1..250 = a colony, 255 = water.

local WATER = 255
local NEUTRAL = 0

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
}

export type Attack = {
	attacker: number,
	target: number, -- owner code being spread into (0 = neutral)
	spores: number,
	front: { number }, -- candidate tile indices (may hold stale entries)
	inFront: { [number]: boolean },
}

local Sim = {}
Sim.__index = Sim
Sim.WATER = WATER
Sim.NEUTRAL = NEUTRAL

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

function Sim.setOwner(self: SimState, i: number, newOwner: number)
	local old = buffer.readu8(self.owner, i)
	if old == newOwner then
		return
	end
	buffer.writeu8(self.owner, i, newOwner)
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
			-- Whoever takes the last tile takes the colony's nutrients.
			newP.nutrients += oldP.nutrients
			oldP.nutrients = 0
		end
	end
	if newP then
		newP.tiles += 1
		local list = newP.tileList
		local slot = #list + 1
		list[slot] = i
		buffer.writeu32(tilePos, i * 4, slot)
	end
	if not self.changed[i] then
		self.changed[i] = true
		table.insert(self.changedList, i)
	end
end

function Sim.sporeCap(self: SimState, p: Player): number
	return self.config.BaseSporeCap + p.tiles * self.config.SporeCapPerTile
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
	}
	self.players[id] = p
	return p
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
	self.players[id] = nil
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
	local r = self.config.SpawnRadius
	local w = self.width
	local cx, cy = i % w, i // w
	for dy = -r, r do
		for dx = -r, r do
			local y = cy + dy
			if y >= 0 and y < self.height and dx * dx + dy * dy <= r * r + 1 then
				local x = (cx + dx) % w
				local j = self:index(x, y)
				if self:ownerAt(j) == NEUTRAL then
					self:setOwner(j, id)
				end
			end
		end
	end
	p.spawned = true
	return true
end

local function isAdjacentTo(self: SimState, i: number, owner: number): boolean
	local a, b, c, d = self:neighbors(i)
	return self:ownerAt(a) == owner
		or self:ownerAt(b) == owner
		or (c >= 0 and self:ownerAt(c) == owner)
		or (d >= 0 and self:ownerAt(d) == owner)
end

local function pushFront(atk: Attack, i: number)
	if not atk.inFront[i] then
		atk.inFront[i] = true
		table.insert(atk.front, i)
	end
end

-- Build the list of target tiles that touch the attacker's land. Walks only
-- the attacker's own tiles, not the whole grid.
local function buildFront(self: SimState, atk: Attack)
	atk.front = {}
	atk.inFront = {}
	local p = self.players[atk.attacker]
	if not p then
		return
	end
	local owner = self.owner
	local target = atk.target
	for _, i in p.tileList do
		local a, b, c, d = self:neighbors(i)
		if buffer.readu8(owner, a) == target then
			pushFront(atk, a)
		end
		if buffer.readu8(owner, b) == target then
			pushFront(atk, b)
		end
		if c >= 0 and buffer.readu8(owner, c) == target then
			pushFront(atk, c)
		end
		if d >= 0 and buffer.readu8(owner, d) == target then
			pushFront(atk, d)
		end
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
	if target == WATER or target == id then
		return false
	end
	if share ~= share then
		return false -- NaN
	end
	share = math.clamp(share, 0, 1)
	local send = math.floor(p.spores * share)
	if send < 1 then
		return false
	end

	-- Merge with an existing attack on the same target.
	for _, a in self.attacks do
		if a.attacker == id and a.target == target then
			p.spores -= send
			a.spores += send
			buildFront(self, a)
			return true
		end
	end

	local atk: Attack = { attacker = id, target = target, spores = send, front = {}, inFront = {} }
	buildFront(self, atk)
	if #atk.front == 0 then
		return false -- no shared border
	end
	p.spores -= send
	table.insert(self.attacks, atk)
	return true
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

-- Spores it costs to take tile i from `target`: tileCost scaled by terrain
-- (neutral: 1/speed; enemy: defense/sqrt(speed)).
function Sim.tileCostAt(self: SimState, i: number, target: number): number
	local b = buffer.readu8(self.terrain, i)
	local mul = if target == NEUTRAL then self.neutralCostMul[b] else self.enemyCostMul[b]
	return self:tileCost(target) * (mul or 1)
end

local function stepAttack(self: SimState, atk: Attack): boolean -- returns false when finished
	local attacker = self.players[atk.attacker]
	if not attacker or not attacker.alive then
		return false
	end
	local defender = self.players[atk.target]
	if atk.target ~= NEUTRAL and (not defender or not defender.alive) then
		attacker.spores += atk.spores
		return false
	end

	local baseCost = self:tileCost(atk.target)
	local cfg = self.config
	local terrain = self.terrain
	local speedOf = self.terrainSpeed
	local costMul = if atk.target == NEUTRAL then self.neutralCostMul else self.enemyCostMul
	-- Tiles per tick: a share of the front, capped by sqrt(spores in the attack)
	-- so a thin trickle of spores cannot sweep a whole continent's border.
	local budget = math.max(
		cfg.MinTilesPerTick,
		math.min(
			math.floor(#atk.front * cfg.BorderShareTakenPerTick),
			math.floor(math.sqrt(atk.spores) * cfg.TilesPerSqrtSpore)
		)
	)
	local taken = 0 -- attempts this tick (successful or not)
	local affordable = false -- some live front tile costs no more than we have
	local front = atk.front
	local nextFront: { number } = {}

	-- Random order so the spread looks organic instead of sweeping row by row.
	for k = #front, 2, -1 do
		local j = math.floor(self:random() * k) + 1
		front[k], front[j] = front[j], front[k]
	end

	local idx = 1
	while idx <= #front do
		local i = front[idx]
		idx += 1
		atk.inFront[i] = nil
		if self:ownerAt(i) ~= atk.target or not isAdjacentTo(self, i, atk.attacker) then
			continue -- stale entry
		end
		local tb = buffer.readu8(terrain, i)
		local cost = baseCost * (costMul[tb] or 1)
		if atk.spores >= cost then
			affordable = true
		end
		if taken >= budget or atk.spores < cost then
			table.insert(nextFront, i)
			atk.inFront[i] = true
			continue
		end
		-- Rough terrain: each attempt uses budget but only succeeds with
		-- chance = terrain speed, so fronts flow around mountains.
		taken += 1
		local speed = speedOf[tb] or 1
		if speed < 1 and self:random() >= speed then
			table.insert(nextFront, i)
			atk.inFront[i] = true
			continue
		end
		atk.spores -= cost
		if defender then
			defender.spores = math.max(0, defender.spores - cost * cfg.DefenderLossShare)
		end
		self:setOwner(i, atk.attacker)
		local a, b, c, d = self:neighbors(i)
		for _, n in { a, b, c, d } do
			if n >= 0 and self:ownerAt(n) == atk.target and not atk.inFront[n] then
				atk.inFront[n] = true
				table.insert(nextFront, n)
			end
		end
	end
	atk.front = nextFront

	if #atk.front == 0 or not affordable or atk.spores < baseCost then
		attacker.spores += atk.spores -- leftover spores come home
		return false
	end
	return true
end

function Sim.tick(self: SimState)
	self.tickCount += 1

	-- Spreading
	for k = #self.attacks, 1, -1 do
		if not stepAttack(self, self.attacks[k]) then
			table.remove(self.attacks, k)
		end
	end

	-- Regrowth, income and elimination
	local cfg = self.config
	for _, p in self.players do
		if p.spawned and p.alive and p.tiles == 0 then
			p.alive = false
			p.spores = 0
		end
		if p.alive and p.spawned then
			p.spores = math.min(self:sporeCap(p), p.spores + self:regrowth(p))
			p.nutrients += cfg.BaseNutrients + cfg.NutrientsPerTile * p.tiles
		end
	end
end

-- Spores regrown this tick. Logistic-ish: fastest with a half-full pool, slow
-- near empty (but never below RegrowthFloor of the peak) and near the cap, so
-- neither hoarding at max nor dumping everything pays.
function Sim.regrowth(self: SimState, p: Player): number
	local cfg = self.config
	local cap = self:sporeCap(p)
	if p.spores >= cap then
		return 0
	end
	local x = math.max(0, p.spores / cap)
	local shape = 4 * x * (1 - x) -- 0 at empty and full, 1 at half
	if x < 0.5 then
		shape = math.max(cfg.RegrowthFloor, shape)
	end
	return math.max(cfg.MinRegrowth, cfg.RegrowthRate * cap * shape)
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
function Sim.topColonies(self: SimState, n: number): { { id: number, name: string, tiles: number } }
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
		out[k] = { id = p.id, name = p.name, tiles = p.tiles }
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

return Sim
