-- Extras: spawn shield, recall, ally aid, teams, alerts, Hyphal Nodes and
-- Sporeships. Run from the repo root: luau tests/extras_test.luau
local Config = require("../src/shared/Config")
local WorldMap = require("../src/shared/WorldMap")
local Sim = require("../src/shared/Sim")
local Fleet = require("../src/shared/Fleet")
local Hyphae = require("../src/shared/Hyphae")
local Match = require("../src/shared/Match")
Config.BuildTimeScale = 0

local passed, failed = 0, 0
local function check(name: string, ok: boolean, detail: string?)
	if ok then passed += 1; print("PASS " .. name)
	else failed += 1; print("FAIL " .. name .. (if detail then ": " .. detail else "")) end
end

local function tileAt(sim, lat: number, lon: number): number
	local x = math.floor((lon + 180) / 360 * sim.width)
	local y = math.floor((WorldMap.LatTop - lat) / (WorldMap.LatTop - WorldMap.LatBottom) * sim.height)
	return sim:index(x, y)
end

local function cfgWith(over: { [string]: any })
	local c = table.clone(Config)
	for k, v in over do c[k] = v end
	return c
end

local function coastalNear(sim, lat: number, lon: number): number
	local c = tileAt(sim, lat, lon)
	local best, bd = -1, math.huge
	for i = 0, sim.width * sim.height - 1 do
		if sim:isCoastal(i) then
			local d = Sim.dist2(sim, i, c)
			if d < bd then best, bd = i, d end
		end
	end
	return best
end

-- Grow player id by attacking neutral land for n ticks.
local function grow(sim, ids: { number }, ticks: number)
	for t = 1, ticks do
		if t % 10 == 1 then
			for _, id in ids do
				for _, i in sim.players[id].tileList do
					local l, r, u, d = sim:neighbors(i)
					local done = false
					for _, n in { l, r, u, d } do
						if n >= 0 and sim:ownerAt(n) == 0 then sim:attack(id, n, 0.3); done = true; break end
					end
					if done then break end
				end
			end
		end
		sim:tick()
	end
end

-- A tile of `id` touching colony `other`.
local function borderTileOf(sim, other: number, id: number): number
	for _, i in sim.players[other].tileList do
		local l, r, u, d = sim:neighbors(i)
		for _, n in { l, r, u, d } do
			if n >= 0 and sim:ownerAt(n) == id then return i end
		end
	end
	return -1
end

-- Two neighbours in France / Germany that touch.
local function neighbours(cfg)
	local sim = Sim.new(WorldMap, cfg, 3)
	sim:addPlayer(1, "A")
	sim:addPlayer(2, "B")
	assert(sim:spawn(1, tileAt(sim, 48, 3)))
	assert(sim:spawn(2, tileAt(sim, 48, 6)))
	local t = 0
	while borderTileOf(sim, 2, 1) < 0 and t < 2000 do grow(sim, { 1, 2 }, 10); t += 10 end
	return sim
end

-- 1. Spawn shield
do
	local sim = neighbours(cfgWith({ ShieldSeconds = 600 }))
	check("fresh colony is shielded", sim:isShielded(2) and sim:shields()["2"] ~= nil)
	local b = borderTileOf(sim, 2, 1)
	check("shielded colony cannot be attacked", b >= 0 and not sim:attack(1, b, 0.5), tostring(b))
	sim.tickCount += 6001
	b = borderTileOf(sim, 2, 1)
	check("shield wears off after ShieldSeconds", not sim:isShielded(2) and b >= 0 and sim:attack(1, b, 0.5))
	check("attacking ends your own shield", sim.shieldUntil[1] == nil)
end

local cfg0 = cfgWith({ ShieldSeconds = 0 })

-- 2. Recall
do
	local sim = neighbours(cfg0)
	local p = sim.players[1]
	sim:recall(1, -1)
	p.spores = sim:sporeCap(p) * 0.6
	local b = borderTileOf(sim, 2, 1)
	assert(sim:attack(1, b, 0.5))
	local before = p.spores
	local sent = 0
	for _, a in sim.attacks do if a.attacker == 1 and a.target == 2 then sent = a.spores end end
	local back = sim:recall(1, 2)
	local still = false
	for _, a in sim.attacks do if a.attacker == 1 and a.target == 2 then still = true end end
	check("recall stops the attack", not still)
	check("recall returns RecallKeep of the spores", back == math.floor(sent * Config.RecallKeep) and math.abs(p.spores - before - back) < 1e-6,
		string.format("sent %d back %d", sent, back))
	check("recall with nothing out returns 0", sim:recall(1, 2) == 0)
end

-- 3. Aid between allies, refused otherwise
do
	local sim = neighbours(cfg0)
	local a, b = sim.players[1], sim.players[2]
	a.nutrients = 1000
	sim.tickCount += 100
	check("no aid without a pact", sim:sendAid(1, 2, "nutrients", 0.5) == 0)
	sim:requestPact(1, 2)
	sim:requestPact(2, 1)
	local before = b.nutrients
	local n = sim:sendAid(1, 2, "nutrients", 0.5)
	check("nutrients reach an ally", n == 500 and math.abs(b.nutrients - before - 500) < 1e-6 and a.nutrients == 500)
	check("aid is rate limited", sim:sendAid(1, 2, "nutrients", 0.5) == 0)
	sim.tickCount += 20
	b.spores = sim:sporeCap(b) - 100
	a.spores = 5000
	local s = sim:sendAid(1, 2, "spores", 1)
	check("spores never overfill the ally", s == 100 and a.spores == 4900, tostring(s))
	local alerts = sim:takeAlerts()
	check("the ally hears about aid", #alerts >= 1 and alerts[1].to == 2 and alerts[1].kind == "aid")
end

-- 4. Teams
do
	local sim = neighbours(cfg0)
	local b = borderTileOf(sim, 2, 1)
	sim.players[1].spores = sim:sporeCap(sim.players[1]) * 0.6
	assert(sim:attack(1, b, 0.5))
	local p1 = sim.players[1].spores
	sim:setTeams({ [1] = 1, [2] = 1 })
	check("teammates are allied", sim:isAllied(1, 2) and sim:isTeammate(2, 1))
	local between = 0
	for _, a in sim.attacks do if (a.attacker == 1 and a.target == 2) or (a.attacker == 2 and a.target == 1) then between += 1 end end
	check("setting teams stops attacks between teammates", between == 0 and sim.players[1].spores > p1, string.format("%d attacks, %.0f vs %.0f", #sim.attacks, sim.players[1].spores, p1))
	check("teammates cannot attack", not sim:attack(1, borderTileOf(sim, 2, 1), 0.5))
	check("teammates cannot break up", not sim:breakPact(1, 2))
	local pacts = sim:pactsOf(1)
	check("teammates are listed as allies", #pacts.allies == 1 and pacts.allies[1] == 2)
	local land = Match.landTiles(sim)
	check("no team win below the bar", Match.teamCheck(sim, Config, land) == nil)
	check("team win at the bar", Match.teamCheck(sim, cfgWith({ WinLandShare = 0.0001 }), land) ~= nil)
	sim:setTeams({})
	check("teams cleared", not sim:isAllied(1, 2))
end

-- 5. Launch warning
do
	local sim = neighbours(cfg0)
	local own = sim.players[1].tileList[1]
	sim.players[1].nutrients = 1e6
	assert(sim:build(1, own, "pit"))
	local target = sim.players[2].tileList[1]
	assert(sim:launch(1, target, "wither"))
	local got = false
	for _, a in sim:takeAlerts() do if a.to == 2 and a.kind == "bomb" and a.from == 1 then got = true end end
	check("target hears the launch", got)
end

-- 6. Hyphal Node pulses pay nutrients
do
	local sim = Sim.new(WorldMap, cfg0, 5)
	sim:addPlayer(1, "A")
	assert(sim:spawn(1, tileAt(sim, 50, 20)))
	grow(sim, { 1 }, 400)
	local p = sim.players[1]
	p.nutrients = 1e6
	-- a node and a fruiting body ~8 tiles apart on own land
	local nodeTile, fruitTile = -1, -1
	for _, i in p.tileList do
		if sim:canBuild(1, i, "node") then
			for _, j in p.tileList do
				local d = Sim.dist2(sim, i, j)
				if d >= 36 and d <= 100 and sim:ownerAt(j) == 1 then
					nodeTile, fruitTile = i, j
					break
				end
			end
		end
		if nodeTile >= 0 then break end
	end
	assert(nodeTile >= 0, "no node spot")
	assert(sim:build(1, nodeTile, "node"), "node build")
	assert(sim:build(1, fruitTile, "fruiting"), "fruit build")
	local hy = Hyphae.new(sim, cfg0)
	local before = p.tradeIncome
	for _ = 1, cfg0.PulseIntervalTicks * 3 do sim:tick(); hy:tick() end
	check("hyphae link node and building", #hy:linksSnapshot() >= 1)
	check("sap pulses pay nutrients", p.tradeIncome > before, string.format("%.1f", p.tradeIncome - before))
	check("pulse snapshot is well formed", type(hy:pulsesSnapshot(0.5)) == "table")
end

-- 7. Sporeships
do
	local sim = Sim.new(WorldMap, cfg0, 17)
	sim:addPlayer(1, "Brest")
	sim:addPlayer(2, "Lisbon")
	local t1 = coastalNear(sim, 48.4, -4.5)
	local t2 = coastalNear(sim, 38.7, -9.4)
	assert(sim:spawn(1, t1) and sim:spawn(2, t2))
	sim.players[1].nutrients = 1e5
	sim.players[2].nutrients = 1e5
	local fleet = Fleet.new(sim, cfg0)
	local ok, why = fleet:canBuild(1)
	check("no ship without a dock", not ok and why == "nodock")
	assert(sim:build(1, t1, "dock") and sim:build(2, t2, "dock"))
	local c1 = fleet:shipCost(1)
	local n1 = sim.players[1].nutrients
	local s1 = fleet:build(1, t1)
	check("ship builds at a dock", s1 ~= nil and sim.players[1].nutrients == n1 - c1)
	check("second ship costs more", fleet:shipCost(1) > c1)
	fleet:build(1, t1)
	local _, why2 = fleet:canBuild(1)
	check("ships capped by dock levels", why2 == "max")
	-- Order ship 1 off Lisbon: it should start stealing Lisbon's pods / shelling its dock.
	local lisbonWater = sim:waterAround(t2)[1]
	check("ship takes an order", s1 ~= nil and fleet:order(1, (s1 :: any).id, lisbonWater))
	check("ship refuses land-locked orders", not fleet:order(1, (s1 :: any).id, tileAt(sim, 50, 20)))
	local dockLevel = sim.growthByTile[t2].level
	local shots = 0
	for _ = 1, 900 do
		sim:tick()
		fleet:tick()
		shots += #fleet:takeShots()
	end
	check("ship fires", shots > 0, tostring(shots))
	local g2 = sim.growthByTile[t2]
	check("ship shells the enemy dock or gets sunk trying", g2 == nil or g2.level < dockLevel or #fleet.ships < 2,
		string.format("dock %s ships %d", tostring(g2 and g2.level), #fleet.ships))
	-- Steal: put a Lisbon pod right next to a fresh Brest ship.
	local sim2 = Sim.new(WorldMap, cfg0, 17)
	sim2:addPlayer(1, "Brest")
	sim2:addPlayer(2, "Lisbon")
	assert(sim2:spawn(1, t1) and sim2:spawn(2, t2))
	sim2.players[1].nutrients = 1e5
	assert(sim2:build(1, t1, "dock"))
	local f2 = Fleet.new(sim2, cfg0)
	local s = f2:build(1, t1) :: any
	local w0 = s.path[1]
	local pod = { id = 999, owner = 2, kind = "trade", spores = 0, path = { t2, w0, w0 }, pos = 1, speed = 0, dest = t1, value = 100 }
	table.insert(sim2.rafts, pod)
	sim2.tradePods += 1
	local n0 = sim2.players[1].nutrients
	for _ = 1, 30 do sim2:tick(); f2:tick() end
	local stolen = true
	for _, r in sim2.rafts do if r.id == 999 then stolen = false end end
	check("ship steals an enemy pod", stolen and sim2.players[1].nutrients > n0 + 50,
		string.format("%.1f", sim2.players[1].nutrients - n0))
	-- Ship vs ship: two hostile ships side by side; one sinks.
	sim2.players[2].nutrients = 1e5
	assert(sim2:build(2, t2, "dock"))
	local e = f2:build(2, t2) :: any
	e.path, e.pos = { w0 }, 1
	e.patrol = w0
	s.path, s.pos, s.patrol = { w0 }, 1, w0
	local shipShots = 0
	local minHp = math.huge
	for _ = 1, 400 do
		sim2:tick(); f2:tick()
		for _, sh in f2:takeShots() do if sh.kind == "ship" then shipShots += 1 end end
		minHp = math.min(minHp, s.hp, e.hp)
	end
	check("ships shoot each other", shipShots > 0 and minHp < 1000, string.format("%d shots, min hp %d", shipShots, minHp))
	check("hurt ships heal again at their docks", s.hp > minHp or e.hp > minHp or #f2.ships < 2)
	-- Repair: a hurt ship goes home and heals.
	local f3 = Fleet.new(sim2, cfg0)
	local r = f3:build(1, t1) :: any
	r.hp = 100
	for _ = 1, 300 do sim2:tick(); f3:tick() end
	check("hurt ship repairs at its dock", r.hp > 100, tostring(r.hp))
	-- Blasts sink ships
	table.insert(sim2.blastEvents, { x = r.path[#r.path] % sim2.width + 0.5, y = r.path[#r.path] // sim2.width + 0.5, radius = 5, kind = "wither", intercepted = false })
	f3:tick()
	check("weapon blasts sink ships", #f3.ships == 0)
	-- Allies are left alone
	local f4 = Fleet.new(sim2, cfg0)
	sim2:requestPact(1, 2)
	sim2:requestPact(2, 1)
	local a1 = f4:build(1, t1) :: any
	local a2 = f4:build(2, t2) :: any
	a2.path, a2.pos, a2.patrol = { w0 }, 1, w0
	a1.path, a1.pos, a1.patrol = { w0 }, 1, w0
	local fired = 0
	for _ = 1, 100 do sim2:tick(); f4:tick(); fired += #f4:takeShots() end
	check("allied ships hold fire", fired == 0 and a1.hp == a1.maxHp and a2.hp == a2.maxHp)
	check("snapshot lists ships", #f4:snapshot(0.5) == 2)
end

-- 7a. Lenient rafts: a click on the sea next to unclaimed land lands there;
-- a refused raft says why.
do
	local sim = Sim.new(WorldMap, cfg0, 21)
	sim:addPlayer(1, "Brest")
	local t1 = coastalNear(sim, 48.4, -4.5)
	assert(sim:spawn(1, t1))
	sim.players[1].spores = 4000
	-- a sea tile just off south-west Ireland (unclaimed)
	local shore = coastalNear(sim, 51.6, -9.8)
	local W = sim.width
	local sea: number? = nil
	for _, d in { -1, 1, -W, W, -2, 2 } do
		local j = shore + d
		if j >= 0 and buffer.readu8(sim.owner, j) == Sim.WATER then
			sea = j
			break
		end
	end
	check("found a sea tile off Ireland", sea ~= nil)
	if sea then
		local landAt = sim:raftLanding(1, sea)
		check("water click snaps to unclaimed shore", landAt >= 0 and buffer.readu8(sim.owner, landAt) == Sim.NEUTRAL,
			tostring(landAt))
		local ok, why = sim:raft(1, sea, 0.5)
		check("raft to unclaimed land launches", ok == true, tostring(why))
	end
	sim.players[1].spores = 0
	local ok2, why2 = sim:raft(1, shore, 0.5)
	check("raft with too few spores says why", ok2 == false and why2 == "few", tostring(why2))
end

-- 7b. Docks shoot rafts; Sporeships escort your rafts and take the hits.
do
	local sim = Sim.new(WorldMap, cfg0, 17)
	sim:addPlayer(1, "Brest")
	sim:addPlayer(2, "Lisbon")
	local t1 = coastalNear(sim, 48.4, -4.5)
	local t2 = coastalNear(sim, 38.7, -9.4)
	assert(sim:spawn(1, t1) and sim:spawn(2, t2))
	sim.players[1].nutrients = 1e6
	sim.players[2].nutrients = 1e6
	assert(sim:build(1, t1, "dock") and sim:build(2, t2, "dock"))
	local fleet = Fleet.new(sim, cfg0)
	-- A raft at Lisbon without escort loses spores to Lisbon's dock.
	local p1 = sim.players[1]
	p1.spores = 4000
	assert(sim:raft(1, t2, 0.5), "raft launch")
	local raft = sim.rafts[#sim.rafts]
	local start = raft.spores
	local hitByDock = false
	local landed = false
	for _ = 1, 2000 do
		sim:tick(); fleet:tick()
		for _, sh in fleet:takeShots() do if sh.kind == "dock" then hitByDock = true end end
		local still = false
		for _, r in sim.rafts do if r == raft then still = true end end
		if not still then landed = true break end
	end
	check("enemy docks shoot incoming rafts", hitByDock and landed and raft.spores < start,
		string.format("%d -> %d", start, raft.spores))
	-- Now with a ship at home: it escorts the next raft and soaks the dock's shots.
	local ship = fleet:build(1, t1) :: any
	for _ = 1, 5 do sim:tick(); fleet:tick() end
	p1.spores = 4000
	sim:addPlayer(3, "Bilbao")
	local t3 = coastalNear(sim, 43.4, -3.0)
	assert(sim:spawn(3, t3), "spawn 3")
	sim.players[3].nutrients = 1e6
	assert(sim:build(3, t3, "dock"), "dock 3")
	assert(sim:raft(1, t3, 0.5), "raft 2")
	local raft2 = sim.rafts[#sim.rafts]
	local start2 = raft2.spores
	local escorted, carried = false, false
	local atSea = start2
	for _ = 1, 2000 do
		sim:tick(); fleet:tick(); fleet:takeShots()
		if raft2.escort == ship.id then escorted = true end
		if ship.carrying == raft2.id then carried = true end
		local still = false
		for _, r in sim.rafts do if r == raft2 then still = true end end
		if not still then break end
		atSea = raft2.spores -- (landing then spends spores on the beach)
	end
	check("a free Sporeship escorts the raft", escorted and carried)
	check("the escort takes the dock's hits", atSea == start2 and (ship.hp < ship.maxHp or #fleet.ships == 0),
		string.format("raft %d/%d ship %d", atSea, start2, ship.hp))
	for _ = 1, 50 do sim:tick(); fleet:tick() end
	check("the escort goes back on patrol after the landing", ship.hp <= 0 or ship.state ~= "escort", ship.state)
end

-- 8. 40 wild colonies for 6 minutes with ships and hyphae: deterministic and fast.
do
	local Bots = require("../src/shared/Bots")
	local function runLong(seed: number)
		local cfg = cfgWith({ ShieldSeconds = 10, BotShipChance = 0.5 })
		local e = Sim.new(WorldMap, cfg, seed)
		local bots = Bots.new(e, cfg)
		bots:spawnAll(40)
		local fleet = Fleet.new(e, cfg)
		local hy = Hyphae.new(e, cfg)
		local maxShips, shots = 0, 0
		local t0 = os.clock()
		local ticks = 3600
		for _ = 1, ticks do
			bots:tick()
			e:tick()
			fleet:tick()
			hy:tick()
			e:takeChanges()
			e:takeAlerts()
			e:takeBlasts()
			shots += #fleet:takeShots()
			fleet:takeEvents()
			maxShips = math.max(maxShips, #fleet.ships)
		end
		return e, (os.clock() - t0) / ticks * 1000, maxShips, shots
	end
	local a, ms, ships, shots = runLong(42)
	local b = runLong(42)
	check("bots + ships + hyphae deterministic", buffer.tostring(a.owner) == buffer.tostring(b.owner))
	check("wild colonies grow Sporeships", ships > 0, tostring(ships))
	check("avg tick with ships < 10 ms", ms < 10, string.format("%.2f ms", ms))
	print(string.format("6 min of 40 bots: %.2f ms/tick, up to %d ships, %d shots", ms, ships, shots))
end

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("extras tests failed")
end
