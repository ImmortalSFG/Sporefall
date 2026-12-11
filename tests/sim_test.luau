-- Headless test for Sim.luau on the real world map.
-- Run from the sporefall folder:  luau tests/sim_test.luau
-- (Uses string requires, which the luau CLI supports; Roblox does not run this file.)

local Config = require("../src/shared/Config")
local WorldMap = require("../src/shared/WorldMap")
local Sim = require("../src/shared/Sim")
local Bots = require("../src/shared/Bots")

local passed, failed = 0, 0
local function check(name: string, ok: boolean, detail: string?)
	if ok then
		passed += 1
		print("PASS " .. name)
	else
		failed += 1
		print("FAIL " .. name .. (if detail then ": " .. detail else ""))
	end
end

-- Tile index of a latitude/longitude on the map.
local function tileAt(sim, lat: number, lon: number): number
	local x = math.floor((lon + 180) / 360 * sim.width)
	local y = math.floor((WorldMap.LatTop - lat) / (WorldMap.LatTop - WorldMap.LatBottom) * sim.height)
	return sim:index(x, y)
end

-- Any neutral land tile touching player `id` (what a player would click).
local function neutralNeighbor(sim, id: number): number
	for i = 0, sim.width * sim.height - 1 do
		if sim:ownerAt(i) == id then
			local l, r, u, d = sim:neighbors(i)
			for _, n in { l, r, u, d } do
				if n >= 0 and sim:ownerAt(n) == Sim.NEUTRAL then
					return n
				end
			end
		end
	end
	return -1
end

local function run(seed: number)
	local sim = Sim.new(WorldMap, Config, seed)
	sim:addPlayer(1, "Alice")
	sim:addPlayer(2, "Bob")
	-- Alice in central France, Bob in central Germany.
	assert(sim:spawn(1, tileAt(sim, 46.5, 2.5)), "Alice spawn failed")
	assert(sim:spawn(2, tileAt(sim, 51.0, 10.5)), "Bob spawn failed")
	for t = 1, 300 do
		if t % 10 == 1 then
			sim:attack(1, neutralNeighbor(sim, 1), 0.5)
			sim:attack(2, neutralNeighbor(sim, 2), 0.5)
		end
		if t == 200 then
			-- Alice sends everything into Bob if they touch.
			local bobTile = -1
			for i = 0, sim.width * sim.height - 1 do
				if sim:ownerAt(i) == 2 then
					bobTile = i
					break
				end
			end
			sim:attack(1, bobTile, 1.0)
		end
		sim:tick()
		sim:takeChanges()
	end
	return sim
end

-- 1. Map decodes to the right size and has plenty of land.
local sim = Sim.new(WorldMap, Config)
local land = 0
for i = 0, sim.width * sim.height - 1 do
	if sim:ownerAt(i) == Sim.NEUTRAL then
		land += 1
	end
end
check("map size", sim.width * sim.height == 100000)
check("land share 25-35%", land > 25000 and land < 35000, tostring(land))
check("Paris is land", sim:ownerAt(tileAt(sim, 48.9, 2.35)) == Sim.NEUTRAL)
check("mid-Atlantic is water", sim:ownerAt(tileAt(sim, 30, -40)) == Sim.WATER)

-- 2. Spawning claims a patch and cannot be done twice or on water.
sim:addPlayer(1, "Alice")
check("cannot spawn on water", not sim:spawn(1, tileAt(sim, 30, -40)))
check("spawn on land", sim:spawn(1, tileAt(sim, 46.5, 2.5)))
local tilesAfterSpawn = sim.players[1].tiles
check("spawn claims 9-21 tiles", tilesAfterSpawn >= 9 and tilesAfterSpawn <= 21, tostring(tilesAfterSpawn))
check("cannot spawn twice", not sim:spawn(1, tileAt(sim, 40, -100)))

-- 3. Sending 50% spores spreads into neutral land and spends spores.
local before = sim.players[1].spores
check("attack starts", sim:attack(1, tileAt(sim, 44.0, 4.0), 0.5))
check("spores deducted", sim.players[1].spores == before - math.floor(before * 0.5))
for _ = 1, 30 do
	sim:tick()
end
check("territory grew", sim.players[1].tiles > tilesAfterSpawn, tostring(sim.players[1].tiles))
check("cannot attack own land", not sim:attack(1, tileAt(sim, 46.5, 2.5), 0.5))
check("cannot attack water", not sim:attack(1, tileAt(sim, 30, -40), 0.5))

-- 4. Spores never exceed cap and stay finite.
local p = sim.players[1]
check("spores within cap", p.spores <= sim:sporeCap(p) + 1e-6 and p.spores == p.spores)

-- 5. Change log packs 5 bytes per changed tile.
local changes = sim:takeChanges()
check("changes recorded", changes ~= nil and buffer.len(changes :: buffer) % 5 == 0)
check("changes drained", sim:takeChanges() == nil)

-- 6. Tile counts match the grid.
local a = run(42)
local counted = { [1] = 0, [2] = 0 }
for i = 0, a.width * a.height - 1 do
	local o = a:ownerAt(i)
	if counted[o] then
		counted[o] += 1
	end
end
check("tile counts match grid", counted[1] == a.players[1].tiles and counted[2] == a.players[2].tiles,
	string.format("%d/%d vs %d/%d", counted[1], a.players[1].tiles, counted[2], a.players[2].tiles))
print(string.format("after 300 ticks: Alice %d tiles, %.0f spores; Bob %d tiles, %.0f spores",
	a.players[1].tiles, a.players[1].spores, a.players[2].tiles, a.players[2].spores))

-- 7. Deterministic: same seed and actions give the same grid.
local b = run(42)
check("deterministic", buffer.tostring(a.owner) == buffer.tostring(b.owner))

check("both colonies grew", a.players[1].tiles > 100 and a.players[2].tiles > 100)

-- 8. Speed of one tick (with a fresh attack call each tick, the slow path).
local t0 = os.clock()
for _ = 1, 50 do
	a:attack(1, neutralNeighbor(a, 1), 0.3)
	a:tick()
end
print(string.format("avg tick incl. attack call: %.2f ms", (os.clock() - t0) / 50 * 1000))

-- 9. Economy: income is BaseNutrients + NutrientsPerTile * tiles per tick.
do
	local e = Sim.new(WorldMap, Config, 5)
	e:addPlayer(1, "Eco")
	e:spawn(1, tileAt(e, 55, 60))
	local p1 = e.players[1]
	local n0, t0 = p1.nutrients, p1.tiles
	e:tick()
	local small = p1.nutrients - n0
	check("nutrients income formula", math.abs(small - (Config.BaseNutrients + Config.NutrientsPerTile * t0)) < 1e-9)
	for t = 1, 300 do
		if t % 10 == 1 then
			e:attack(1, neutralNeighbor(e, 1), 0.5)
		end
		e:tick()
	end
	local n1 = p1.nutrients
	e:tick()
	check("nutrients grow with tiles", p1.nutrients - n1 > small and p1.tiles > t0,
		string.format("%.3f vs %.3f", p1.nutrients - n1, small))
	print(string.format("income at %d tiles: %.2f nutrients/s", p1.tiles, (p1.nutrients - n1) / Config.TickSeconds))
end

-- 10. Taking a colony's last tile takes its nutrients.
do
	local e = Sim.new(WorldMap, Config, 6)
	e:addPlayer(1, "Taker")
	e:addPlayer(2, "Victim")
	local vTile = tileAt(e, 55, 60)
	assert(e:spawn(2, vTile), "victim spawn failed")
	assert(e:spawn(1, vTile + 5), "taker spawn failed")
	local taker, victim = e.players[1], e.players[2]
	victim.nutrients = 500
	victim.spores = 0
	taker.spores = 50000
	local before = taker.nutrients
	for _ = 1, 100 do
		if victim.tiles == 0 then
			break
		end
		e:attack(1, e:randomTileOf(2), 1.0)
		e:tick()
	end
	check("victim eliminated", victim.tiles == 0 and not victim.alive, tostring(victim.tiles))
	check("nutrients transferred", victim.nutrients == 0 and taker.nutrients >= before + 500,
		string.format("taker %.1f (was %.1f), victim %.1f", taker.nutrients, before, victim.nutrients))
end

-- 11. Neutral land is cheaper than any enemy land, even a broke enemy.
do
	local e = Sim.new(WorldMap, Config, 8)
	e:addPlayer(1, "A")
	e:spawn(1, tileAt(e, 55, 60))
	local ok = true
	for _, sp in { 0, 10, 1000, 100000 } do
		e.players[1].spores = sp
		ok = ok and e:tileCost(1) > e:tileCost(Sim.NEUTRAL)
	end
	check("enemy tiles cost more than neutral", ok)
end

-- 12. Regrowth peaks mid-pool.
do
	local e = Sim.new(WorldMap, Config, 9)
	e:addPlayer(1, "A")
	e:spawn(1, tileAt(e, 55, 60))
	local p1 = e.players[1]
	local cap = e:sporeCap(p1)
	local function g(x)
		p1.spores = cap * x
		return e:regrowth(p1)
	end
	check("regrowth peaks mid-pool", g(0.5) > g(0.05) and g(0.5) > g(0.95) and g(0.5) > g(0.25) and g(1.0) == 0,
		string.format("%.2f %.2f %.2f %.2f", g(0.05), g(0.25), g(0.5), g(0.95)))
end

-- 13. A lone colony spending sensibly (send 40% whenever half full) for 2 minutes.
do
	local e = Sim.new(WorldMap, Config, 7)
	e:addPlayer(1, "Lone")
	e:spawn(1, tileAt(e, 55, 60)) -- central Russia: room to grow in every direction
	local p1 = e.players[1]
	for t = 1, 600 do
		if t % 5 == 0 and p1.spores >= e:sporeCap(p1) * 0.5 then
			e:attack(1, neutralNeighbor(e, 1), 0.4)
		end
		e:tick()
	end
	print(string.format("lone colony after 2 min: %d tiles, %.0f nutrients", p1.tiles, p1.nutrients))
	check("lone colony ~ a large country in 2 min (200-1000 tiles)", p1.tiles >= 200 and p1.tiles <= 1000, tostring(p1.tiles))
end

-- 14. 40 wild colonies for 2 minutes (600 ticks).
local function runBots(seed: number)
	local e = Sim.new(WorldMap, Config, seed)
	local bots = Bots.new(e, Config)
	local n = bots:spawnAll(40)
	local t0 = os.clock()
	for _ = 1, 600 do
		bots:tick()
		e:tick()
		e:takeChanges()
	end
	return e, n, (os.clock() - t0) / 600 * 1000
end

local ba, nSpawned, msA = runBots(99)
local bb, _, msB = runBots(99)
check("40 bots spawned", nSpawned == 40, tostring(nSpawned))
local idsOk = true
for id = Config.MaxPlayers - 39, Config.MaxPlayers do
	idsOk = idsOk and ba.players[id] ~= nil and ba.players[id].isBot
end
check("bot ids count down from MaxPlayers", idsOk)
check("bots deterministic", buffer.tostring(ba.owner) == buffer.tostring(bb.owner))

local grid: { [number]: number } = {}
for i = 0, ba.width * ba.height - 1 do
	local o = ba:ownerAt(i)
	grid[o] = (grid[o] or 0) + 1
end
local countsOk, finite, listsOk, alive, largest, largestName, names = true, true, true, 0, 0, "", {}
local uniqueNames = true
for id, p in ba.players do
	if (grid[id] or 0) ~= p.tiles then
		countsOk = false
	end
	if #p.tileList ~= p.tiles then
		listsOk = false
	end
	for _, i in p.tileList do
		if ba:ownerAt(i) ~= id then
			listsOk = false
		end
	end
	if p.spores ~= p.spores or p.spores == math.huge or p.nutrients ~= p.nutrients or p.spores < 0 then
		finite = false
	end
	if p.alive then
		alive += 1
	end
	if p.tiles > largest then
		largest, largestName = p.tiles, p.name
	end
	if names[p.name] then
		uniqueNames = false
	end
	names[p.name] = true
end
check("bot tile counts match grid", countsOk)
check("bot tile lists match grid", listsOk)
check("bot spores finite", finite)
check("bot names unique", uniqueNames)
local top = ba:topColonies(5)
check("top colonies sorted", #top == 5 and top[1].tiles >= top[5].tiles and top[1].tiles == largest)
local avgMs = (msA + msB) / 2
print(string.format("bots after 2 min: largest %d tiles (%s), %d/40 alive, avg %.2f ms per tick", largest, largestName, alive, avgMs))
for k, c in top do
	print(string.format("  #%d %-28s %d tiles", k, c.name, c.tiles))
end
check("avg tick with 40 bots < 10 ms", avgMs < 10, string.format("%.2f", avgMs))

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
