--!strict
-- Sporefall world events: Antifungal Rain and the Hivefall strike.
--
-- Pure Luau (no Roblox APIs), so tests/worldevents_test.luau runs it in the
-- luau CLI. The server owns one WorldEvents per match, calls :tick() once
-- per sim tick (so events follow game speed) and sends :state() to clients.
--
-- ANTIFUNGAL RAIN (random, free, anti-snowball)
--   Every Config.Rain.IntervalMin..IntervalMax game seconds (first one no
--   earlier than FirstAfter), a WarnSeconds warning, then RainSeconds of rain.
--   Each colony's severity depends on its share of the world's land, s:
--
--       severity(s) = 0                                      if s < SafeShare
--                   = MaxLoss * min(1, s / FullShare) ^ Power  otherwise
--
--   With the defaults (MaxLoss 0.6, FullShare 0.25, Power 2, SafeShare 0.01):
--       1% land -> 0.1%   5% -> 2.4%   10% -> 9.6%   15% -> 21.6%
--       20% -> 38.4%      25% or more -> 60%
--   A colony with severity f then:
--     * loses f of its spores (drained evenly over the rain),
--     * loses f * NutrientScale of its nutrients (at the start),
--     * loses f * LandScale of its land (its outer edge washes back to
--       wilderness, at the start),
--     * regrows spores at (1 - f) speed during the rain and SoakSeconds after.
--   Squaring the share means small colonies are almost untouched while the
--   leaders, who are the ones close to the 80% win, are hit hardest.
--
-- HIVEFALL (Robux developer product, hits EVERY colony the same)
--   After a WarnSeconds countdown announced to the whole server with the
--   buyer's name, every living colony (the buyer too) loses the same share:
--   LandLoss of its land (outer edge to wilderness) and SporeLoss of its
--   spores, plus the same share of spores in its attacks in flight. Equal
--   shares keep everyone's rank, so it shakes the match up without picking a
--   winner. Safeguards (all in Config.Hivefall): MaxPerMatch, MinMatchSeconds,
--   BlockAboveShare (not while someone is close to winning), PrivateOnly.
--
-- FROST SEASON (random, free; Phase 6)
--   First FirstAfter game seconds in, then every IntervalMin..IntervalMax
--   (its own seeded stream, so it never shifts the rain schedule). A
--   WarnSeconds warning names where it will sweep, then a cold band WidthMin..
--   WidthMax tiles wide drifts across the map over DurationMin..DurationMax:
--     "east"  : a vertical band going west to east, one full lap (wraps)
--     "south" : a horizontal band from the north pole down to the equator
--     "north" : a horizontal band from the south pole up to the equator
--   Inside the band:
--     * regrowth: colony regrowth x (share of its land OUTSIDE the band),
--       so a fully frozen colony regrows nothing (Player.frostMul),
--     * spreading: taking a frozen tile costs CostMul (2) x spores
--       (Sim.tileCostHook, a band range test, no per-tile buffer).
--   Never overlaps Antifungal Rain: frost only starts when the rain is idle
--   and not due before the frost is over (+ RainGap), and a rain that comes
--   due while frost is out waits until it has passed.

local WorldEvents = {}
WorldEvents.__index = WorldEvents

export type RainState = {
	phase: string, -- "idle" | "warn" | "rain" | "soak"
	left: number, -- game seconds left in this phase (idle: until the warning)
	severity: { [number]: number }, -- colony id -> f, fixed when the rain starts
	drain: { [number]: number }, -- colony id -> spores still to drain
}

export type HivefallState = {
	pending: boolean,
	left: number, -- game seconds until impact
	buyerId: number,
	buyerName: string,
	used: number, -- strikes this match (pending one included)
}

export type FrostState = {
	phase: string,
	left: number,
	dir: string,
	width: number,
	duration: number,
	elapsed: number,
	from: number,
	to: number,
	frozen: { [number]: number },
	refresh: number,
}

export type Hit = { id: number, severity: number, spores: number, tiles: number, nutrients: number }

local function cfgRain(config: any): any
	return config.Rain or {}
end
local function cfgHive(config: any): any
	return config.Hivefall or {}
end

-- The rain equation (see the top of this file). `share` is 0..1.
function WorldEvents.rainSeverity(config: any, share: number): number
	local c = cfgRain(config)
	if share < (c.SafeShare or 0.01) then
		return 0
	end
	local x = math.min(1, share / (c.FullShare or 0.25))
	return (c.MaxLoss or 0.6) * x ^ (c.Power or 2)
end

-- Wash `share` (0..1) of colony `id`'s land back to wilderness, outer edge
-- first (a tile is on the edge when any neighbour is not this colony's). At
-- least one tile always stays. Returns the number of tiles lost.
function WorldEvents.peel(sim: any, id: number, share: number): number
	local p = sim.players[id]
	if not p or p.tiles <= 1 or share <= 0 then
		return 0
	end
	local want = math.min(p.tiles - 1, math.floor(p.tiles * share + 0.5))
	local function mine(n: number): boolean
		return n >= 0 and sim:ownerAt(n) == id
	end
	-- Layer by layer: the current edge, then the tiles it uncovers.
	local layer = {}
	for _, i in p.tileList do
		local a, b, c, d = sim:neighbors(i)
		if not (mine(a) and mine(b) and mine(c) and mine(d)) then
			table.insert(layer, i)
		end
	end
	local lost = 0
	while lost < want and #layer > 0 do
		local nextLayer, queued = {}, {}
		for _, i in layer do
			if lost >= want then
				break
			end
			if sim:ownerAt(i) == id then
				sim:setOwner(i, 0) -- NEUTRAL: wilderness anyone can retake
				lost += 1
				local a, b, c, d = sim:neighbors(i)
				for _, n in { a, b, c, d } do
					if mine(n) and not queued[n] then
						queued[n] = true
						table.insert(nextLayer, n)
					end
				end
			end
		end
		layer = nextLayer
	end
	return lost
end

function WorldEvents.new(sim: any, config: any, landTiles: number, seed: number?)
	local self = setmetatable({}, WorldEvents)
	self.sim = sim
	self.config = config
	self.landTiles = math.max(1, landTiles)
	self.seed = (seed or 1) % 2147483647
	self.clock = 0 -- game seconds this match
	local c = cfgRain(config)
	self.rain = {
		phase = "idle",
		left = c.FirstAfter or 300,
		severity = {},
		drain = {},
	} :: RainState
	self.hivefall = { pending = false, left = 0, buyerId = 0, buyerName = "", used = 0 } :: HivefallState
	self.messages = {} :: { { to: number?, text: string, kind: string } } -- to nil = everyone
	self.blasts = {} :: { { x: number, y: number } } -- Hivefall impacts for the map
	local fc = config.Frost or {}
	self.frostSeed = ((self.seed * 69621 + 12345) % 2147483646) + 1
	self.frost = {
		phase = "idle", -- "idle" | "warn" | "frost"
		left = fc.FirstAfter or 480, -- game seconds left in this phase
		dir = "east",
		width = 0, -- band width in tiles
		duration = 0, -- game seconds the band takes to cross
		elapsed = 0, -- game seconds since the band appeared
		from = 0, -- band centre (column for "east", row otherwise) at the start ...
		to = 0, -- ... and at the end
		frozen = {}, -- colony id -> share of its land inside the band
		refresh = 0, -- game seconds until frozen shares are recounted
	} :: FrostState
	return self
end

local function say(self: any, to: number?, text: string, kind: string)
	table.insert(self.messages, { to = to, text = text, kind = kind })
end

local function pct(f: number): string
	return string.format("%d%%", math.floor(f * 100 + 0.5))
end

function WorldEvents.share(self: any, id: number): number
	local p = self.sim.players[id]
	return if p then p.tiles / self.landTiles else 0
end

-- Rain starts: fix each colony's severity and apply the one-off losses.
function WorldEvents.startRain(self: any): { Hit }
	local c = cfgRain(self.config)
	local r: RainState = self.rain
	r.severity = {}
	r.drain = {}
	local hits: { Hit } = {}
	for id, p in self.sim.players do
		if p.alive and p.spawned then
			local f = WorldEvents.rainSeverity(self.config, WorldEvents.share(self, id))
			if f > 0 then
				r.severity[id] = f
				r.drain[id] = p.spores * f
				local nut = p.nutrients * f * (c.NutrientScale or 0.5)
				p.nutrients -= nut
				local tiles = WorldEvents.peel(self.sim, id, f * (c.LandScale or 0.2))
				p.regrowthMul = 1 - f
				table.insert(hits, { id = id, severity = f, spores = r.drain[id], tiles = tiles, nutrients = nut })
				say(
					self,
					id,
					string.format("Antifungal rain hits you: -%s spores, -%d land", pct(f), tiles),
					if f >= 0.1 then "bad" else "info"
				)
			else
				say(self, id, "Antifungal rain: your small colony is sheltered", "good")
			end
		end
	end
	return hits
end

local function endSoak(self: any)
	for id in self.rain.severity do
		local p = self.sim.players[id]
		if p then
			p.regrowthMul = nil
		end
	end
	self.rain.severity = {}
	self.rain.drain = {}
end

-- Can `id` launch a Hivefall right now? (ok, reason shown to the player)
function WorldEvents.canHivefall(self: any, id: number, isPrivateServer: boolean): (boolean, string?)
	local c = cfgHive(self.config)
	if c.Enabled == false then
		return false, "Hivefall is turned off"
	end
	if c.PrivateOnly and not isPrivateServer then
		return false, "Hivefall only works in private servers"
	end
	local p = self.sim.players[id]
	if not p or not p.alive or not p.spawned then
		return false, "Plant your colony first"
	end
	if self.hivefall.pending then
		return false, "A Hivefall is already falling"
	end
	if self.hivefall.used >= (c.MaxPerMatch or 1) then
		return false, "Hivefall was already used this match"
	end
	local minT = c.MinMatchSeconds or 180
	if self.clock < minT then
		return false, string.format("Hivefall unlocks %ds into the match", math.ceil(minT - self.clock))
	end
	local block = c.BlockAboveShare or 0.6
	for oid, op in self.sim.players do
		if op.alive and WorldEvents.share(self, oid) >= block then
			return false, "Someone is close to winning: Hivefall is locked"
		end
	end
	return true, nil
end

function WorldEvents.launchHivefall(self: any, id: number, name: string)
	local c = cfgHive(self.config)
	local h: HivefallState = self.hivefall
	h.pending = true
	h.left = c.WarnSeconds or 10
	h.buyerId = id
	h.buyerName = name
	h.used += 1
	say(self, nil, string.format("%s launched a HIVEFALL! Every colony is hit in %ds", name, h.left), "bad")
end

-- Impact: every living colony loses the same shares. `where` gives each
-- colony's map position for the blast rings ({ [id] = {x, y} }, optional).
function WorldEvents.impactHivefall(self: any, where: { [number]: { x: number, y: number } }?): { Hit }
	local c = cfgHive(self.config)
	local sporeLoss, landLoss = c.SporeLoss or 0.5, c.LandLoss or 0.25
	local hits: { Hit } = {}
	for id, p in self.sim.players do
		if p.alive and p.spawned then
			local s = p.spores * sporeLoss
			p.spores -= s
			local tiles = WorldEvents.peel(self.sim, id, landLoss)
			table.insert(hits, { id = id, severity = sporeLoss, spores = s, tiles = tiles, nutrients = 0 })
			local at = where and where[id]
			if at then
				table.insert(self.blasts, { x = at.x, y = at.y })
			end
		end
	end
	for _, atk in self.sim.attacks do
		atk.spores *= 1 - sporeLoss
	end
	self.hivefall.pending = false
	say(self, nil, string.format("HIVEFALL from %s hit every colony: -%s spores, -%s land", self.hivefall.buyerName, pct(sporeLoss), pct(landLoss)), "bad")
	return hits
end

----------------------------------------------------------------------------
-- Frost Season

local function cfgFrost(config: any): any
	return config.Frost or {}
end

local function frostRand(self: any): number
	self.frostSeed = (self.frostSeed * 48271) % 2147483647
	return self.frostSeed / 2147483647
end

-- Band centre right now (column for "east", row otherwise), in tiles.
function WorldEvents.frostCenter(self: any): number
	local f: FrostState = self.frost
	local t = if f.duration > 0 then math.clamp(f.elapsed / f.duration, 0, 1) else 0
	return f.from + (f.to - f.from) * t
end

-- Is tile (x, y) inside the band? Only meaningful while phase == "frost".
function WorldEvents.inFrost(self: any, x: number, y: number): boolean
	local f: FrostState = self.frost
	local c = WorldEvents.frostCenter(self)
	local half = f.width / 2
	if f.dir == "east" then
		local w = self.sim.width
		local d = math.abs((x + 0.5 - c) % w)
		return math.min(d, w - d) <= half
	end
	return math.abs(y + 0.5 - c) <= half
end

-- Pick the next sweep (direction, width, duration, path) from the frost seed.
local function planFrost(self: any)
	local c = cfgFrost(self.config)
	local f: FrostState = self.frost
	local dirs = c.Directions or { "east", "south", "north" }
	f.dir = dirs[math.clamp(math.floor(frostRand(self) * #dirs) + 1, 1, #dirs)]
	local wlo, whi = c.WidthMin or 60, c.WidthMax or 90
	f.width = math.floor(wlo + frostRand(self) * math.max(0, whi - wlo) + 0.5)
	local dlo, dhi = c.DurationMin or 40, c.DurationMax or 60
	f.duration = dlo + frostRand(self) * math.max(0, dhi - dlo)
	local sim = self.sim
	local half = f.width / 2
	local eq = sim.height * (c.EquatorFrac or 0.5)
	if f.dir == "east" then
		f.from = math.floor(frostRand(self) * sim.width)
		f.to = f.from + sim.width -- one full lap, wrapping
	elseif f.dir == "north" then
		f.from = sim.height + half
		f.to = eq
	else
		f.from = -half
		f.to = eq
	end
	f.elapsed = 0
end

local function frostTotal(self: any): number
	local c = cfgFrost(self.config)
	return (c.WarnSeconds or 30) + (c.DurationMax or 60) + (c.RainGap or 10)
end

-- Recount every colony's frozen share and set its regrowth multiplier.
function WorldEvents.updateFrozen(self: any)
	local f: FrostState = self.frost
	local sim = self.sim
	local w = sim.width
	local c = WorldEvents.frostCenter(self)
	local half = f.width / 2
	local east = f.dir == "east"
	f.frozen = {}
	for id, p in sim.players do
		if p.alive and p.spawned and p.tiles > 0 then
			local n = 0
			for _, i in p.tileList do
				local x = i % w
				local inside
				if east then
					local d = math.abs((x + 0.5 - c) % w)
					inside = math.min(d, w - d) <= half
				else
					inside = math.abs((i - x) // w + 0.5 - c) <= half
				end
				if inside then
					n += 1
				end
			end
			local share = n / p.tiles
			f.frozen[id] = share
			p.frostMul = if share > 0 then 1 - share else nil
		else
			p.frostMul = nil
		end
	end
end

local function startFrost(self: any)
	local c = cfgFrost(self.config)
	local f: FrostState = self.frost
	f.phase = "frost"
	f.left = f.duration
	f.elapsed = 0
	f.refresh = 0
	local mul = c.CostMul or 2
	local sim = self.sim
	local w = sim.width
	sim.tileCostHook = function(i: number): number
		local x = i % w
		return if WorldEvents.inFrost(self, x, (i - x) // w) then mul else 1
	end
	WorldEvents.updateFrozen(self)
	say(self, nil, "Frost season! No regrowth on frozen land, spreading into it costs double", "bad")
end

local function endFrost(self: any)
	local f: FrostState = self.frost
	for _, p in self.sim.players do
		p.frostMul = nil
	end
	if self.sim.tileCostHook then
		self.sim.tileCostHook = nil
	end
	f.frozen = {}
	say(self, nil, "The frost has passed", "good")
end

local DIR_TEXT = {
	east = "west to east across the whole map",
	south = "from the north pole down to the equator",
	north = "from the south pole up to the equator",
}

-- Frost part of tick(). Returns true on a phase change.
local function tickFrost(self: any, dt: number): boolean
	local c = cfgFrost(self.config)
	local f: FrostState = self.frost
	if c.Enabled == false then
		return false
	end
	f.left -= dt
	if f.phase == "frost" then
		f.elapsed += dt
		f.refresh -= dt
		if f.refresh <= 0 then
			f.refresh = c.RefreshSeconds or 0.5
			WorldEvents.updateFrozen(self)
		end
	end
	if f.left > 0 then
		return false
	end
	if f.phase == "idle" then
		-- Never overlap the rain: wait while it is out or due before we'd be done.
		local rc = cfgRain(self.config)
		local r: RainState = self.rain
		if rc.Enabled ~= false and (r.phase ~= "idle" or r.left < frostTotal(self)) then
			f.left = 1
			return false
		end
		planFrost(self)
		f.phase = "warn"
		f.left = c.WarnSeconds or 30
		say(self, nil, string.format("Frost season in %ds! A cold band will sweep %s", math.ceil(f.left), DIR_TEXT[f.dir] or "the map"), "bad")
	elseif f.phase == "warn" then
		startFrost(self)
	else
		endFrost(self)
		f.phase = "idle"
		local lo, hi = c.IntervalMin or 360, c.IntervalMax or 540
		f.left = lo + frostRand(self) * math.max(0, hi - lo)
	end
	return true
end

-- One sim tick of `dt` game seconds. Returns true when the state the
-- clients see changed phase (send :state() now).
function WorldEvents.tick(self: any, dt: number, where: (() -> { [number]: { x: number, y: number } })?): boolean
	self.clock += dt
	local changed = false
	local c = cfgRain(self.config)
	local r: RainState = self.rain
	if c.Enabled ~= false then
		r.left -= dt
		if r.phase == "rain" then
			-- Drain the rest of each colony's loss evenly; regrowth is slowed meanwhile.
			local steps = math.max(1, r.left / dt + 1)
			for id, amount in r.drain do
				local p = self.sim.players[id]
				if p then
					local take = math.min(p.spores, amount / steps)
					p.spores -= take
					r.drain[id] = amount - take
				end
			end
		end
		if r.left <= 0 then
			changed = true
			if r.phase == "idle" and self.frost.phase ~= "idle" then
				r.left = 1 -- Frost Season is out: the rain waits until it has passed
				changed = false
			elseif r.phase == "idle" then
				r.phase = "warn"
				r.left = c.WarnSeconds or 15
				say(self, nil, string.format("Antifungal rain in %ds! The biggest colonies will suffer most", r.left), "bad")
			elseif r.phase == "warn" then
				r.phase = "rain"
				r.left = c.RainSeconds or 12
				self:startRain()
			elseif r.phase == "rain" then
				r.phase = "soak"
				r.left = c.SoakSeconds or 20
			else
				endSoak(self)
				r.phase = "idle"
				local lo, hi = c.IntervalMin or 240, c.IntervalMax or 420
				self.seed = (self.seed * 48271) % 2147483647
				r.left = lo + (self.seed / 2147483647) * math.max(0, hi - lo)
			end
		end
	end
	if tickFrost(self, dt) then
		changed = true
	end
	local h: HivefallState = self.hivefall
	if h.pending then
		h.left -= dt
		if h.left <= 0 then
			self:impactHivefall(if where then where() else nil)
			changed = true
		end
	end
	return changed
end

-- Messages and blast positions since the last call.
function WorldEvents.takeMessages(self: any): { { to: number?, text: string, kind: string } }
	local m = self.messages
	self.messages = {}
	return m
end
function WorldEvents.takeBlasts(self: any): { { x: number, y: number } }
	local b = self.blasts
	self.blasts = {}
	return b
end

-- What clients draw. Times are game seconds; the server divides by game speed.
function WorldEvents.state(self: any, forId: number?): { [string]: any }
	local r: RainState = self.rain
	local h: HivefallState = self.hivefall
	local c = cfgHive(self.config)
	local f: FrostState = self.frost
	return {
		rain = if r.phase == "idle" then nil else r.phase,
		rainLeft = math.max(0, r.left),
		mySeverity = if forId then WorldEvents.rainSeverity(self.config, WorldEvents.share(self, forId)) else 0,
		hivefall = h.pending,
		hivefallLeft = math.max(0, h.left),
		hivefallBuyer = if h.pending then h.buyerName else nil,
		hivefallUsed = h.used,
		hivefallMax = c.MaxPerMatch or 1,
		-- Frost Season (times in game seconds; the server divides by game speed)
		frost = if f.phase == "idle" then nil else f.phase,
		frostLeft = math.max(0, f.left),
		frostDir = f.dir,
		frostWidth = f.width,
		frostFrom = f.from,
		frostTo = f.to,
		frostDuration = f.duration,
		frostElapsed = f.elapsed,
		myFrozen = if forId then f.frozen[forId] or 0 else 0,
	}
end

return WorldEvents
