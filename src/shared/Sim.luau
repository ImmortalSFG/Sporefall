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

function Sim.new(map: any, config: any, seed: number?): SimState
	local w, h = map.Width, map.Height
	local owner = buffer.create(w * h)
	decodeRuns(map, owner)
	local self = setmetatable({
		width = w,
		height = h,
		owner = owner,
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
	local oldP = self.players[old]
	if oldP then
		oldP.tiles -= 1
	end
	local newP = self.players[newOwner]
	if newP then
		newP.tiles += 1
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

function Sim.addPlayer(self: SimState, id: number, name: string): Player
	assert(id >= 1 and id <= self.config.MaxPlayers, "player id out of range")
	local p: Player = {
		id = id,
		name = name,
		spores = self.config.StartSpores,
		tiles = 0,
		alive = true,
		spawned = false,
	}
	self.players[id] = p
	return p
end

function Sim.removePlayer(self: SimState, id: number)
	-- Their land goes back to neutral.
	for i = 0, self.width * self.height - 1 do
		if buffer.readu8(self.owner, i) == id then
			self:setOwner(i, NEUTRAL)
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

-- Build the list of target tiles that touch the attacker's land.
local function buildFront(self: SimState, atk: Attack)
	atk.front = {}
	atk.inFront = {}
	for i = 0, self.width * self.height - 1 do
		if buffer.readu8(self.owner, i) == atk.target and isAdjacentTo(self, i, atk.attacker) then
			pushFront(atk, i)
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

local function tileCost(self: SimState, target: number): number
	if target == NEUTRAL then
		return self.config.NeutralTileCost
	end
	local d = self.players[target]
	if not d or d.tiles == 0 then
		return self.config.NeutralTileCost
	end
	local density = d.spores / d.tiles
	return math.max(self.config.NeutralTileCost, density * self.config.EnemyCostPerDensity)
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

	local cost = tileCost(self, atk.target)
	local cfg = self.config
	local budget = math.max(cfg.MinTilesPerTick, math.floor(#atk.front * cfg.BorderShareTakenPerTick))
	local taken = 0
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
		if taken >= budget or atk.spores < cost then
			table.insert(nextFront, i)
			atk.inFront[i] = true
			continue
		end
		atk.spores -= cost
		if defender then
			defender.spores = math.max(0, defender.spores - cost * cfg.DefenderLossShare)
		end
		self:setOwner(i, atk.attacker)
		taken += 1
		local a, b, c, d = self:neighbors(i)
		for _, n in { a, b, c, d } do
			if n >= 0 and self:ownerAt(n) == atk.target and not atk.inFront[n] then
				atk.inFront[n] = true
				table.insert(nextFront, n)
			end
		end
	end
	atk.front = nextFront

	if #atk.front == 0 or atk.spores < cost then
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

	-- Regrowth and elimination
	local cfg = self.config
	for _, p in self.players do
		if p.spawned and p.alive and p.tiles == 0 then
			p.alive = false
			p.spores = 0
		end
		if p.alive and p.spawned then
			local cap = self:sporeCap(p)
			if p.spores < cap then
				local grow = math.max(cfg.MinRegrowth, (cap - p.spores) * cfg.RegrowthRate)
				p.spores = math.min(cap, p.spores + grow)
			end
		end
	end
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
