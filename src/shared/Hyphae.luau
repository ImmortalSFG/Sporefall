--!strict
-- Sporefall hyphae: living rails grown by Hyphal Nodes (growth kind "node").
--
-- Each node links to every building (any kind) of its owner or of an ally
-- within `radius` tiles, as long as the straight line between them crosses
-- only land held by the owner or that ally. Every PulseIntervalTicks each
-- node sends a sap pulse down one of its links; on arrival the node's owner
-- earns (PulseBaseNutrients + PulseNutrientsPerTile * length) * node level,
-- and a pulse to an ally's building pays that ally too (PulseAllyBonus).
-- A pulse whose line has been cut by an enemy (land lost, or the building
-- gone) when it arrives is lost. Like OpenFront-style trains, but grown.
--
-- Pure Luau (no Roblox APIs, no requires), deterministic, like Bots: the
-- server or a test makes one per Sim and calls hyphae:tick() after sim:tick().

local WATER = 255

export type Link = { a: number, b: number, owner: number, ally: number, len: number, level: number }
export type Pulse = {
	id: number,
	owner: number,
	from: number,
	to: number,
	pos: number, -- tiles travelled
	len: number,
	value: number,
	ally: number, -- owner of the destination building (may be the sender)
}

local Hyphae = {}
Hyphae.__index = Hyphae

export type HyphaeState = typeof(setmetatable(
	{} :: {
		sim: any,
		config: any,
		links: { Link },
		byNode: { [number]: { Link } },
		pulses: { Pulse },
		nextId: number,
		dirty: boolean, -- links changed since takeChanged
		key: string, -- links fingerprint, to spot changes
	},
	Hyphae
))

function Hyphae.new(sim: any, config: any): HyphaeState
	return setmetatable({
		sim = sim,
		config = config,
		links = {},
		byNode = {},
		pulses = {},
		nextId = 1,
		dirty = false,
		key = "",
	}, Hyphae)
end

-- Shortest east-west offset from x0 to x1 on a map that wraps.
local function wrapDx(w: number, x0: number, x1: number): number
	local dx = x1 - x0
	if dx > w / 2 then
		dx -= w
	elseif dx < -w / 2 then
		dx += w
	end
	return dx
end

-- Does the straight line from tile a to tile b cross only land owned by
-- `owner` or `ally`?
local function lineHeld(sim: any, a: number, b: number, owner: number, ally: number): boolean
	local w = sim.width
	local ax, ay = a % w, a // w
	local dx = wrapDx(w, ax, b % w)
	local dy = b // w - ay
	local steps = math.max(math.abs(dx), math.abs(dy))
	for k = 1, steps - 1 do
		local x = math.floor(ax + dx * k / steps + 0.5) % w
		local y = math.floor(ay + dy * k / steps + 0.5)
		local o = sim:ownerAt(y * w + x)
		if o == WATER or (o ~= owner and o ~= ally) then
			return false
		end
	end
	return true
end

local function rebuild(self: HyphaeState)
	local sim = self.sim
	local def = (self.config.Growths or {}).node or {}
	local r = def.radius or 30
	local r2 = r * r
	local w = sim.width
	local links: { Link } = {}
	local byNode: { [number]: { Link } } = {}
	local parts: { string } = {}
	local drawn: { [number]: boolean } = {}
	for _, n in sim.growthList do
		if n.kind ~= "node" then
			continue
		end
		local nx, ny = n.tile % w, n.tile // w
		local list: { Link } = {}
		for _, g in sim.growthList do
			if g == n then
				continue
			end
			local same = g.owner == n.owner
			if not same and not sim:isAllied(n.owner, g.owner) then
				continue
			end
			local dx = wrapDx(w, nx, g.tile % w)
			local dy = g.tile // w - ny
			local d2 = dx * dx + dy * dy
			if d2 > r2 then
				continue
			end
			if lineHeld(sim, n.tile, g.tile, n.owner, g.owner) then
				local l: Link = {
					a = n.tile,
					b = g.tile,
					owner = n.owner,
					ally = g.owner,
					len = math.sqrt(d2),
					level = n.level,
				}
				table.insert(list, l)
				-- Two nodes linked both ways are drawn once (both still send pulses).
				local pk = math.min(n.tile, g.tile) * sim.width * sim.height + math.max(n.tile, g.tile)
				if not drawn[pk] then
					drawn[pk] = true
					table.insert(links, l)
					table.insert(parts, string.format("%d-%d-%d", n.tile, g.tile, n.owner))
				end
			end
		end
		byNode[n.tile] = list
	end
	self.links = links
	self.byNode = byNode
	local key = table.concat(parts, ",")
	if key ~= self.key then
		self.key = key
		self.dirty = true
	end
end

local function launch(self: HyphaeState, n: any)
	local list = self.byNode[n.tile]
	if not list or #list == 0 then
		return
	end
	local l = list[math.floor(self.sim:random() * #list) + 1]
	local cfg = self.config
	local value = ((cfg.PulseBaseNutrients or 20) + (cfg.PulseNutrientsPerTile or 1) * l.len) * math.max(1, n.level)
	table.insert(self.pulses, {
		id = self.nextId,
		owner = n.owner,
		from = n.tile,
		to = l.b,
		pos = 0,
		len = math.max(1, l.len),
		value = value,
		ally = l.ally,
	})
	self.nextId += 1
end

local function arrive(self: HyphaeState, p: Pulse)
	local sim = self.sim
	local g = sim.growthByTile[p.to]
	local sender = sim.players[p.owner]
	if not g or not sender or not sender.alive then
		return
	end
	if g.owner ~= p.owner and not sim:isAllied(p.owner, g.owner) then
		return -- the building changed hands
	end
	if not lineHeld(sim, p.from, p.to, p.owner, g.owner) then
		return -- cut by an enemy on the way
	end
	sender.nutrients += p.value
	sender.tradeIncome += p.value
	if g.owner ~= p.owner then
		local q = sim.players[g.owner]
		if q and q.alive then
			local v = p.value * (self.config.PulseAllyBonus or 1)
			q.nutrients += v
			q.tradeIncome += v
		end
	end
end

function Hyphae.tick(self: HyphaeState)
	local sim = self.sim
	local cfg = self.config
	local t = sim.tickCount
	if t % (cfg.HyphaeRelinkTicks or 10) == 0 then
		rebuild(self)
	end
	-- Pulses move, then new ones leave.
	if #self.pulses > 0 then
		local speed = cfg.PulseSpeed or 1.5
		local keep: { Pulse } = {}
		for _, p in self.pulses do
			p.pos += speed
			if p.pos >= p.len then
				arrive(self, p)
			else
				table.insert(keep, p)
			end
		end
		self.pulses = keep
	end
	local interval = cfg.PulseIntervalTicks or 80
	for _, g in sim.growthList do
		if g.kind == "node" and (t + g.tile) % interval == 0 then
			launch(self, g)
		end
	end
end

-- Links to draw: { {a, b, owner} } (tile indices).
function Hyphae.linksSnapshot(self: HyphaeState): { { a: number, b: number, owner: number } }
	local out = {}
	for k, l in self.links do
		out[k] = { a = l.a, b = l.b, owner = l.owner }
	end
	return out
end

-- Pulses in flight: { {id, owner, x, y} } in tile coordinates (centre = +0.5).
function Hyphae.pulsesSnapshot(self: HyphaeState, alpha: number?): { { id: number, owner: number, x: number, y: number } }
	local w = self.sim.width
	local speed = self.config.PulseSpeed or 1.5
	local out = {}
	for k, p in self.pulses do
		local f = math.clamp((p.pos + speed * (alpha or 0)) / p.len, 0, 1)
		local ax, ay = p.from % w, p.from // w
		local dx = wrapDx(w, ax, p.to % w)
		local dy = p.to // w - ay
		out[k] = { id = p.id, owner = p.owner, x = (ax + 0.5 + dx * f) % w, y = ay + 0.5 + dy * f }
	end
	return out
end

-- True once after the set of links changed.
function Hyphae.takeChanged(self: HyphaeState): boolean
	local d = self.dirty
	self.dirty = false
	return d
end

-- A colony left: its pulses vanish (links go at the next rebuild).
function Hyphae.removePlayer(self: HyphaeState, id: number)
	for k = #self.pulses, 1, -1 do
		if self.pulses[k].owner == id then
			table.remove(self.pulses, k)
		end
	end
end

return Hyphae
