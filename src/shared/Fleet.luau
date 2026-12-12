--!strict
-- Sporefall Sporeships: fungal warships.
--
-- A colony with a Spore Dock can grow Sporeships (ShipsPerDockLevel per dock
-- level, each dearer than the last). A ship launches from a dock and patrols
-- around a point on the water (click it, then click water, to move it). On
-- its own it:
--   * chases enemy Drift Pods (trade) within huntRange and steals them:
--     its owner gets stealShare of the pod's value, the pod is gone;
--   * shoots enemy ships, enemy spore rafts (knocking spores off) and enemy
--     buildings within range (a building loses a level per BuildingHp damage);
--   * sails home to the nearest own dock on the same water to heal when its
--     hp drops below retreatShare, then returns to its patrol point.
-- Ships can be sunk by enemy ships, by enemy docks (DockGuardRange) and by
-- weapon blasts. Allies, teammates and shielded colonies are left alone.
--
-- Pure Luau (no Roblox APIs, no requires), deterministic, like Bots: the
-- server or a test makes one per Sim and calls fleet:tick() after sim:tick().

local WATER = 255

export type Ship = {
	id: number,
	owner: number,
	kind: string,
	hp: number,
	maxHp: number,
	path: { number }, -- water tiles; path[1] is where it was when the path was made
	pos: number, -- 1-based float index into path
	patrol: number, -- water tile it guards
	state: string, -- "patrol" | "move" | "hunt" | "repair"
	reloadAt: number,
	repathAt: number,
	idleAt: number,
	huntId: number?, -- trade pod it chases
	dock: number?, -- dock tile it is heading to / resting at (repair)
	carrying: number?, -- spore raft it escorts (state "escort"): it rides along and takes the hits
}

export type Shot = { sx: number, sy: number, tx: number, ty: number, kind: string }

local Fleet = {}
Fleet.__index = Fleet

local hitRaft: (any, any, number, number, number, string, string) -> boolean -- defined with shoot()

export type FleetState = typeof(setmetatable(
	{} :: {
		sim: any,
		config: any,
		ships: { Ship },
		nextId: number,
		shots: { Shot },
		buildingDamage: { [any]: number }, -- growth -> damage taken since its last lost level
		blastList: any,
		blastSeen: number,
		events: { { to: number, text: string, kind: string } },
		botsManaged: boolean?, -- Bots.setFleet: the bots build and steer their own ships
	},
	Fleet
))

function Fleet.new(sim: any, config: any): FleetState
	return setmetatable({
		sim = sim,
		config = config,
		ships = {},
		nextId = 1,
		shots = {},
		buildingDamage = {},
		blastList = nil,
		blastSeen = 0,
		events = {},
	}, Fleet)
end

local function shipDef(self: FleetState, kind: string): any
	local defs = self.config.Ships
	return if defs then defs[kind] else nil
end

-- Tile-centre coordinates of a tile.
local function centre(sim: any, i: number): (number, number)
	local w = sim.width
	return i % w + 0.5, i // w + 0.5
end

-- Squared distance between two points on the east-west wrapping map.
local function d2(w: number, ax: number, ay: number, bx: number, by: number): number
	local dx = math.abs(ax - bx)
	if w - dx < dx then
		dx = w - dx
	end
	local dy = ay - by
	return dx * dx + dy * dy
end

-- Position along a tile path (float index pos, 1-based), wrap-aware.
local function pathXY(sim: any, path: { number }, pos: number): (number, number)
	local w = sim.width
	local k = math.clamp(math.floor(pos), 1, #path)
	local f = math.clamp(pos - k, 0, 1)
	local a = path[k]
	local b = path[math.min(k + 1, #path)]
	local ax, ay = a % w, a // w
	local dx = b % w - ax
	if dx > w / 2 then
		dx -= w
	elseif dx < -w / 2 then
		dx += w
	end
	return (ax + 0.5 + dx * f) % w, ay + 0.5 + (b // w - ay) * f
end

function Fleet.shipXY(self: FleetState, s: Ship): (number, number)
	return pathXY(self.sim, s.path, s.pos)
end

-- The water tile a ship is on now.
local function shipTile(s: Ship): number
	return s.path[math.clamp(math.floor(s.pos + 0.5), 1, #s.path)]
end

-- Position of a raft / pod (Sim.Raft: path[1] is a land tile, pos from 0).
local function raftXY(sim: any, r: any): (number, number)
	return pathXY(sim, r.path, r.pos + 1)
end

local function raftTile(r: any): number
	return r.path[math.clamp(math.floor(r.pos + 1.5), 1, #r.path)]
end

-- Would `a` shoot at things of colony `b`?
local function hostile(sim: any, a: number, b: number): boolean
	if a == b or b < 1 or b > 250 then
		return false
	end
	if sim:isAllied(a, b) then
		return false
	end
	return not sim:isShielded(b)
end

----------------------------------------------------------------------------
-- Building ships

function Fleet.shipsOf(self: FleetState, id: number): number
	local n = 0
	for _, s in self.ships do
		if s.owner == id then
			n += 1
		end
	end
	return n
end

-- How many ships colony id may have (its docks' levels x ShipsPerDockLevel).
function Fleet.maxShips(self: FleetState, id: number): number
	local p = self.sim.players[id]
	if not p then
		return 0
	end
	return (p.growthLevels.dock or 0) * (self.config.ShipsPerDockLevel or 2)
end

function Fleet.shipCost(self: FleetState, id: number, kind: string?): number
	local def = shipDef(self, kind or "sporeship") or {}
	return math.floor((def.baseCost or 2500) * (self.config.ShipCostGrowth or 1.5) ^ self:shipsOf(id) + 0.5)
end

-- Can colony id build a ship now? ok, reason ("dead", "nodock", "max",
-- "nutrients", "kind"), cost.
function Fleet.canBuild(self: FleetState, id: number, kind: string?): (boolean, string?, number)
	local k = kind or "sporeship"
	if not shipDef(self, k) then
		return false, "kind", 0
	end
	local p = self.sim.players[id]
	if not p or not p.alive or not p.spawned then
		return false, "dead", 0
	end
	local cost = self:shipCost(id, k)
	if (p.growthLevels.dock or 0) <= 0 then
		return false, "nodock", cost
	end
	if self:shipsOf(id) >= self:maxShips(id) then
		return false, "max", cost
	end
	if p.nutrients < cost then
		return false, "nutrients", cost
	end
	return true, nil, cost
end

-- Grow a ship at the dock of colony id nearest to tile `near` (any tile; -1
-- = its first dock). Returns the ship, or nil and the reason.
function Fleet.build(self: FleetState, id: number, near: number?, kind: string?): (Ship?, string?)
	local k = kind or "sporeship"
	local ok, why, cost = self:canBuild(id, k)
	if not ok then
		return nil, why
	end
	local sim = self.sim
	local p = sim.players[id]
	local w = sim.width
	local best, bd = nil, math.huge
	for _, g in p.growths do
		if g.kind == "dock" then
			local d = 0
			if near and near >= 0 then
				local gx, gy = centre(sim, g.tile)
				local nx, ny = centre(sim, near)
				d = d2(w, gx, gy, nx, ny)
			end
			if d < bd and #sim:waterAround(g.tile) > 0 then
				best, bd = g, d
			end
		end
	end
	if not best then
		return nil, "nodock"
	end
	local water = sim:waterAround(best.tile)
	local start = water[1]
	local def = shipDef(self, k)
	p.nutrients -= cost
	local s: Ship = {
		id = self.nextId,
		owner = id,
		kind = k,
		hp = def.hp or 1000,
		maxHp = def.hp or 1000,
		path = { start },
		pos = 1,
		patrol = start,
		state = "patrol",
		reloadAt = 0,
		repathAt = 0,
		idleAt = sim.tickCount + 5,
		huntId = nil,
		dock = nil,
		carrying = nil,
	}
	self.nextId += 1
	table.insert(self.ships, s)
	return s, nil
end

local function shipById(self: FleetState, shipId: number): Ship?
	for _, s in self.ships do
		if s.id == shipId then
			return s
		end
	end
	return nil
end
Fleet.shipById = shipById

-- Route ship s to water tile `to`. Returns true if a route was found.
local function sail(self: FleetState, s: Ship, to: number, maxNodes: number?): boolean
	local from = shipTile(s)
	if from == to then
		s.path, s.pos = { to }, 1
		return true
	end
	local path = self.sim:waterRoute({ from }, to, maxNodes)
	if not path then
		return false
	end
	-- Keep the ship's exact place: start from where it is now.
	s.path, s.pos = path, 1
	return true
end

-- Player id sends its ship `shipId` to guard water tile `to`. Returns true
-- if the ship can get there. maxNodes (optional) caps the path search
-- (default ShipPathMaxSearch); wild colonies pass a small one.
function Fleet.order(self: FleetState, id: number, shipId: number, to: number, maxNodes: number?): boolean
	local sim = self.sim
	if type(to) ~= "number" or to % 1 ~= 0 or to < 0 or to >= sim.width * sim.height then
		return false
	end
	if sim:ownerAt(to) ~= WATER then
		-- A click on the coast: the nearest water next to it.
		local water = sim:waterAround(to)
		if #water == 0 then
			return false
		end
		to = water[1]
	end
	local s = shipById(self, shipId)
	if not s or s.owner ~= id then
		return false
	end
	if sim:seaComponentAt(to) ~= sim:seaComponentAt(shipTile(s)) then
		return false -- another sea
	end
	if not sail(self, s, to, maxNodes) then
		return false
	end
	s.patrol = to
	s.state = "move"
	s.huntId = nil
	s.dock = nil
	return true
end

----------------------------------------------------------------------------
-- Tick

local function pushShot(self: FleetState, sx: number, sy: number, tx: number, ty: number, kind: string)
	if #self.shots < 256 then
		table.insert(self.shots, { sx = sx, sy = sy, tx = tx, ty = ty, kind = kind })
	end
end

local function event(self: FleetState, to: number, text: string, kind: string)
	if #self.events < 128 then
		table.insert(self.events, { to = to, text = text, kind = kind })
	end
end

-- Nearest own dock on the same water as ship s, and the water tile beside it.
local function homeDock(self: FleetState, s: Ship): (number?, number?)
	local sim = self.sim
	local p = sim.players[s.owner]
	if not p then
		return nil, nil
	end
	local here = shipTile(s)
	local comp = sim:seaComponentAt(here)
	local w = sim.width
	local hx, hy = centre(sim, here)
	local best, bestWater, bd = nil, nil, math.huge
	for _, g in p.growths do
		if g.kind == "dock" then
			for _, j in sim:waterAround(g.tile) do
				if sim:seaComponentAt(j) == comp then
					local jx, jy = centre(sim, j)
					local d = d2(w, hx, hy, jx, jy)
					if d < bd then
						best, bestWater, bd = g.tile, j, d
					end
					break
				end
			end
		end
	end
	return best, bestWater
end

-- Player id sends its ship `shipId` home to the nearest own dock on the
-- same water to heal (as a ship does by itself below retreatShare). Returns
-- true if it is on its way (or already repairing).
function Fleet.retreat(self: FleetState, id: number, shipId: number): boolean
	local s = shipById(self, shipId)
	if not s or s.owner ~= id or s.hp <= 0 then
		return false
	end
	if s.state == "repair" then
		return true
	end
	local dock, water = homeDock(self, s)
	if dock and water and sail(self, s, water) then
		s.state = "repair"
		s.dock = dock
		s.huntId = nil
		return true
	end
	return false
end

local function sink(self: FleetState, s: Ship, by: number?)
	s.hp = 0
	if by then
		event(self, s.owner, "Your Sporeship was sunk", "bad")
	end
end

-- Steal trade pod r (an index into sim.rafts) for ship s.
local function steal(self: FleetState, s: Ship, k: number)
	local sim = self.sim
	local r = sim.rafts[k]
	table.remove(sim.rafts, k)
	sim.tradePods -= 1
	local def = shipDef(self, s.kind) or {}
	local gain = r.value * (def.stealShare or 0.8)
	local p = sim.players[s.owner]
	if p then
		p.nutrients += gain
		p.tradeIncome += gain
	end
	event(self, s.owner, string.format("Your Sporeship stole a Drift Pod: +%d nutrients", math.floor(gain)), "good")
	sim:pushAlert(r.owner, "ship", raftTile(r), s.owner, "steal")
end

-- A shot at raft r (from sx, sy). An escorting Sporeship takes the hit
-- instead while it carries the raft; otherwise the raft loses spores and
-- sinks at 0. Returns true if the raft sank.
hitRaft = function(self: FleetState, r: any, dmg: number, sx: number, sy: number, kind: string, by: string): boolean
	local sim = self.sim
	local rx, ry = raftXY(sim, r)
	pushShot(self, sx, sy, rx, ry, kind)
	local esc = if r.escort then shipById(self, r.escort) else nil
	if esc and esc.hp > 0 and esc.state == "escort" and esc.carrying == r.id then
		esc.hp -= dmg * (self.config.EscortDamageShare or 0.5)
		if esc.hp <= 0 then
			sink(self, esc, 0)
			r.escort = nil
		end
		return false
	end
	r.spores -= dmg
	if r.spores <= 0 then
		for k, q in sim.rafts do
			if q == r then
				table.remove(sim.rafts, k)
				break
			end
		end
		event(self, r.owner, by .. " sank your raft", "bad")
		return true
	end
	return false
end

-- Pick and shoot one target in range (ships > rafts > buildings).
local function shoot(self: FleetState, s: Ship, x: number, y: number, def: any)
	local sim = self.sim
	local w = sim.width
	local range2 = (def.range or 12) ^ 2
	-- Enemy ships
	local target: Ship? = nil
	local bd = range2
	for _, o in self.ships do
		if o ~= s and o.hp > 0 and hostile(sim, s.owner, o.owner) then
			local ox, oy = pathXY(sim, o.path, o.pos)
			local d = d2(w, x, y, ox, oy)
			if d <= bd then
				target, bd = o, d
			end
		end
	end
	if target then
		local ox, oy = pathXY(sim, target.path, target.pos)
		target.hp -= def.damage or 90
		pushShot(self, x, y, ox, oy, "ship")
		if target.hp <= 0 then
			sink(self, target, s.owner)
			event(self, s.owner, "Enemy Sporeship sunk", "good")
		end
		return true
	end
	-- Enemy spore rafts
	local raft: any = nil
	bd = range2
	for _, r in sim.rafts do
		if r.kind == "raft" and hostile(sim, s.owner, r.owner) then
			local rx, ry = raftXY(sim, r)
			local d = d2(w, x, y, rx, ry)
			if d <= bd then
				raft, bd = r, d
			end
		end
	end
	if raft then
		hitRaft(self, raft, def.raftDamage or 150, x, y, "raft", "A Sporeship")
		return true
	end
	-- Enemy buildings
	local bg: any = nil
	bd = range2
	for _, g in sim.growthList do
		if hostile(sim, s.owner, g.owner) then
			local gx, gy = centre(sim, g.tile)
			local d = d2(w, x, y, gx, gy)
			if d <= bd then
				bg, bd = g, d
			end
		end
	end
	if bg then
		local gx, gy = centre(sim, bg.tile)
		local dmg = (self.buildingDamage[bg] or 0) + (def.buildingDamage or 60)
		local per = self.config.BuildingHp or 300
		pushShot(self, x, y, gx, gy, "building")
		if dmg >= per then
			self.buildingDamage[bg] = nil
			sim:pushAlert(bg.owner, "ship", bg.tile, s.owner, "shell")
			sim:damageGrowth(bg)
		else
			self.buildingDamage[bg] = dmg
			if dmg <= (def.buildingDamage or 60) then
				sim:pushAlert(bg.owner, "ship", bg.tile, s.owner, "shell")
			end
		end
		return true
	end
	return false
end

-- Nearest enemy trade pod within huntRange of both the ship and its patrol point.
local function findPod(self: FleetState, s: Ship, x: number, y: number, def: any): (any, number)
	local sim = self.sim
	local w = sim.width
	local hunt2 = (def.huntRange or 24) ^ 2
	local px, py = centre(sim, s.patrol)
	local comp = sim:seaComponentAt(shipTile(s))
	local best, bk, bd = nil, 0, hunt2
	for k, r in sim.rafts do
		if r.kind == "trade" and hostile(sim, s.owner, r.owner) then
			local rx, ry = raftXY(sim, r)
			local d = d2(w, x, y, rx, ry)
			if d <= bd and d2(w, px, py, rx, ry) <= hunt2 * 1.5 then
				local t = raftTile(r)
				if sim:ownerAt(t) == WATER and sim:seaComponentAt(t) == comp then
					best, bk, bd = r, k, d
				end
			end
		end
	end
	return best, bk
end

-- A random water tile near the patrol point on the same water.
local function wanderTile(self: FleetState, s: Ship, def: any): number?
	local sim = self.sim
	local w, h = sim.width, sim.height
	local r = def.patrolRadius or 12
	local comp = sim:seaComponentAt(s.patrol)
	local cx, cy = s.patrol % w, s.patrol // w
	for _ = 1, 8 do
		local x = (cx + math.floor((sim:random() * 2 - 1) * r + 0.5)) % w
		local y = cy + math.floor((sim:random() * 2 - 1) * r + 0.5)
		if y >= 0 and y < h then
			local i = y * w + x
			if sim:ownerAt(i) == WATER and sim:seaComponentAt(i) == comp then
				return i
			end
		end
	end
	return nil
end

local function raftById(sim: any, id: number?): any
	if not id then
		return nil
	end
	for _, r in sim.rafts do
		if r.id == id then
			return r
		end
	end
	return nil
end

-- New spore rafts get an escort: the owner's nearest healthy, free ship on
-- the same water within EscortRange sails to the raft (fast), then carries it
-- to the landing, taking the hits meant for it.
local function assignEscorts(self: FleetState)
	local sim = self.sim
	if #self.ships == 0 or #sim.rafts == 0 then
		return
	end
	local w = sim.width
	local range2 = (self.config.EscortRange or 40) ^ 2
	for _, r in sim.rafts do
		if r.kind ~= "raft" or r.escort ~= nil or r.escortTried then
			continue
		end
		r.escortTried = true
		local rx, ry = raftXY(sim, r)
		local rt = raftTile(r)
		local comp = if sim:ownerAt(rt) == WATER then sim:seaComponentAt(rt) else -1
		local best, bd = nil, range2
		for _, s in self.ships do
			if s.owner == r.owner and s.hp >= s.maxHp * 0.5 and (s.state == "patrol" or s.state == "move") then
				local x, y = pathXY(sim, s.path, s.pos)
				local d = d2(w, x, y, rx, ry)
				if d <= bd and (comp < 0 or sim:seaComponentAt(shipTile(s)) == comp) then
					best, bd = s, d
				end
			end
		end
		if best then
			r.escort = best.id
			best.state = "escort"
			-- Close by: it picks the raft up at once; otherwise it sails to it first.
			local join = (self.config.EscortJoinRange or 6) ^ 2
			best.carrying = if bd <= join then r.id else nil
			best.huntId = if bd <= join then nil else r.id
			best.repathAt = 0
		end
	end
end

local function stepShip(self: FleetState, s: Ship)
	local sim = self.sim
	local t = sim.tickCount
	local def = shipDef(self, s.kind) or {}
	local p = sim.players[s.owner]
	if not p or not p.alive then
		s.hp = 0
		return
	end

	-- Hurt: go home to heal.
	if s.state ~= "repair" and s.hp < s.maxHp * (def.retreatShare or 0.35) then
		local dock, water = homeDock(self, s)
		if dock and water and sail(self, s, water) then
			s.state = "repair"
			s.dock = dock
			s.huntId = nil
		end
	end

	-- Escort: join the raft, then ride with it until it lands.
	if s.state == "escort" then
		local r = raftById(sim, s.carrying or s.huntId)
		if not r or r.escort ~= s.id then
			s.state = "move"
			s.carrying = nil
			s.huntId = nil
			sail(self, s, s.patrol)
		elseif s.carrying then
			-- riding along: sit on the raft's water tile
			local tile = raftTile(r)
			if sim:ownerAt(tile) == WATER then
				s.path, s.pos = { tile }, 1
			end
		else
			local rx, ry = raftXY(sim, r)
			local x0, y0 = pathXY(sim, s.path, s.pos)
			if d2(sim.width, x0, y0, rx, ry) <= 9 then
				s.carrying = r.id
				s.huntId = nil
			else
				if t >= s.repathAt then
					s.repathAt = t + 3
					local tile = raftTile(r)
					if sim:ownerAt(tile) ~= WATER or not sail(self, s, tile, 6000) then
						r.escort = nil
						s.state = "move"
						s.huntId = nil
						sail(self, s, s.patrol)
					end
				end
				if s.pos < #s.path then
					s.pos = math.min(#s.path, s.pos + (self.config.EscortCatchUpSpeed or 2))
				end
			end
		end
		local x, y = pathXY(sim, s.path, s.pos)
		if t >= s.reloadAt then
			s.reloadAt = t + (if shoot(self, s, x, y, def) then def.reloadTicks or 10 else self.config.ShipScanTicks or 5)
		end
		return
	end

	-- Move along the path.
	local speed = def.speed or 1
	if s.pos < #s.path then
		s.pos = math.min(#s.path, s.pos + speed)
	end
	local x, y = pathXY(sim, s.path, s.pos)
	local arrived = s.pos >= #s.path

	if s.state == "repair" then
		local g = if s.dock then sim.growthByTile[s.dock] else nil
		if not g or g.owner ~= s.owner or g.kind ~= "dock" then
			-- The dock is gone: find another or give up.
			local dock, water = homeDock(self, s)
			if dock and water and sail(self, s, water) then
				s.dock = dock
			else
				s.state = "move"
				s.dock = nil
				sail(self, s, s.patrol)
			end
		elseif arrived then
			s.hp = math.min(s.maxHp, s.hp + (def.repairPerTick or 8) * math.max(1, g.level))
			if s.hp >= s.maxHp then
				s.state = "move"
				s.dock = nil
				sail(self, s, s.patrol)
			end
		end
	elseif s.state == "hunt" then
		-- Chase the pod; steal it when alongside.
		local pod, pk = nil, 0
		for k, r in sim.rafts do
			if r.id == s.huntId then
				pod, pk = r, k
				break
			end
		end
		if not pod then
			s.state = "move"
			s.huntId = nil
			sail(self, s, s.patrol)
		else
			local rx, ry = raftXY(sim, pod)
			if d2(sim.width, x, y, rx, ry) <= 2.25 then
				steal(self, s, pk)
				s.state = "move"
				s.huntId = nil
				sail(self, s, s.patrol)
			elseif t >= s.repathAt then
				s.repathAt = t + 8
				local tile = raftTile(pod)
				if sim:ownerAt(tile) ~= WATER or not sail(self, s, tile, 6000) then
					s.state = "move"
					s.huntId = nil
					sail(self, s, s.patrol)
				end
			end
		end
	else
		if arrived then
			if s.state == "move" then
				s.state = "patrol"
				s.idleAt = t + 20
			elseif s.state == "patrol" and t >= s.idleAt then
				local to = wanderTile(self, s, def)
				if to then
					sail(self, s, to, 3000)
				end
				s.idleAt = t + 30 + math.floor(sim:random() * 30)
			end
		end
		-- Look for trade pods to steal.
		if (t + s.id) % (self.config.ShipScanTicks or 5) == 0 then
			local pod = findPod(self, s, x, y, def)
			if pod then
				local tile = raftTile(pod)
				if sail(self, s, tile, 6000) then
					s.state = "hunt"
					s.huntId = pod.id
					s.repathAt = t + 8
				end
			end
		end
	end

	-- Shoot.
	if t >= s.reloadAt then
		if shoot(self, s, x, y, def) then
			s.reloadAt = t + (def.reloadTicks or 10)
		else
			s.reloadAt = t + (self.config.ShipScanTicks or 5)
		end
	end
end

-- Docks fire at enemy ships close by.
local function stepDocks(self: FleetState)
	local sim = self.sim
	local t = sim.tickCount
	local w = sim.width
	-- Rafts: every DockRaftReloadTicks, each dock fires at the nearest enemy
	-- spore raft within DockRaftRange (its escort takes the hit if it has one).
	local rr = self.config.DockRaftReloadTicks or 5
	if #sim.rafts > 0 and t % rr == 0 then
		local range2 = (self.config.DockRaftRange or 12) ^ 2
		for _, g in sim.growthList do
			if g.kind ~= "dock" then
				continue
			end
			local gx, gy = centre(sim, g.tile)
			local best, bd = nil, range2
			for _, r in sim.rafts do
				if r.kind == "raft" and hostile(sim, g.owner, r.owner) then
					local rx, ry = raftXY(sim, r)
					local d = d2(w, gx, gy, rx, ry)
					if d <= bd then
						best, bd = r, d
					end
				end
			end
			if best then
				hitRaft(self, best, (self.config.DockRaftDamage or 120) * g.level, gx, gy, "dock", "A Spore Dock")
			end
		end
	end
	local reload = (shipDef(self, "sporeship") or {}).reloadTicks or 10
	if #self.ships == 0 or t % reload ~= 0 then
		return
	end
	local r2 = (self.config.DockGuardRange or 8) ^ 2
	for _, g in sim.growthList do
		if g.kind ~= "dock" then
			continue
		end
		local gx, gy = centre(sim, g.tile)
		for _, s in self.ships do
			if s.hp > 0 and hostile(sim, g.owner, s.owner) then
				local x, y = pathXY(sim, s.path, s.pos)
				if d2(w, gx, gy, x, y) <= r2 then
					s.hp -= (self.config.DockGuardDamage or 30) * g.level
					pushShot(self, gx, gy, x, y, "dock")
					if s.hp <= 0 then
						sink(self, s, g.owner)
					end
					break
				end
			end
		end
	end
end

-- Weapon blasts sink ships inside them.
local function stepBlasts(self: FleetState)
	local sim = self.sim
	local list = sim.blastEvents
	if list ~= self.blastList then
		self.blastList = list
		self.blastSeen = 0
	end
	local w = sim.width
	for k = self.blastSeen + 1, #list do
		local ev = list[k]
		if not ev.intercepted then
			local r2 = (ev.radius + 0.5) ^ 2
			for _, s in self.ships do
				if s.hp > 0 then
					local x, y = pathXY(sim, s.path, s.pos)
					if d2(w, ev.x, ev.y, x, y) <= r2 then
						sink(self, s, 0)
					end
				end
			end
		end
	end
	self.blastSeen = #list
end

-- Wild colonies with a dock and spare nutrients sometimes grow a ship.
local function stepBots(self: FleetState)
	local sim = self.sim
	local every = (self.config.BotThinkTicks or 20) * 5
	local chance = self.config.BotShipChance or 0
	if chance <= 0 or self.botsManaged then
		return
	end
	for id, p in sim.players do
		if p.isBot and p.alive and (sim.tickCount + id) % every == 0 and (p.growthLevels.dock or 0) > 0 then
			local ok, _, cost = self:canBuild(id)
			if ok and p.nutrients >= cost * 2 and sim:random() < chance then
				self:build(id, -1)
			end
		end
	end
end

function Fleet.tick(self: FleetState)
	stepBlasts(self)
	stepBots(self)
	assignEscorts(self)
	for _, s in self.ships do
		if s.hp > 0 then
			stepShip(self, s)
		end
	end
	stepDocks(self)
	-- Sunk ships go.
	local keep: { Ship } = {}
	for _, s in self.ships do
		if s.hp > 0 then
			table.insert(keep, s)
		end
	end
	self.ships = keep
end

-- A colony left: its ships sink.
function Fleet.removePlayer(self: FleetState, id: number)
	for k = #self.ships, 1, -1 do
		if self.ships[k].owner == id then
			table.remove(self.ships, k)
		end
	end
end

-- Every ship as { id, owner, kind, x, y, hp, maxHp, state } (Ships remote),
-- x / y in tile coordinates; alpha moves each that share of a tick ahead.
function Fleet.snapshot(self: FleetState, alpha: number?): { any }
	local out = {}
	for k, s in self.ships do
		local def = shipDef(self, s.kind) or {}
		local pos = math.min(#s.path, s.pos + (if s.pos < #s.path then (def.speed or 1) * (alpha or 0) else 0))
		local x, y = pathXY(self.sim, s.path, pos)
		out[k] = { id = s.id, owner = s.owner, kind = s.kind, x = x, y = y, hp = math.max(0, math.floor(s.hp)), maxHp = s.maxHp, state = s.state }
	end
	return out
end

-- Shots fired since the last call: { sx, sy, tx, ty, kind }.
function Fleet.takeShots(self: FleetState): { Shot }
	local list = self.shots
	self.shots = {}
	return list
end

-- Messages for single colonies since the last call: { to, text, kind }.
function Fleet.takeEvents(self: FleetState): { { to: number, text: string, kind: string } }
	local list = self.events
	self.events = {}
	return list
end

return Fleet
