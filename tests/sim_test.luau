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
	check("lone colony ~ a large country in 2 min (700-1500 tiles)", p1.tiles >= 700 and p1.tiles <= 1500, tostring(p1.tiles))

	-- Same on the same land with every land tile plains (terrain stripped).
	local flat = Sim.new({ Width = WorldMap.Width, Height = WorldMap.Height, Runs = WorldMap.Runs }, Config, 7)
	flat:addPlayer(1, "Lone")
	flat:spawn(1, tileAt(flat, 55, 60))
	local f1 = flat.players[1]
	local at1min = 0
	for t = 1, 600 do
		if t % 5 == 0 and f1.spores >= flat:sporeCap(f1) * 0.5 then
			flat:attack(1, neutralNeighbor(flat, 1), 0.4)
		end
		flat:tick()
		if t == 300 then
			at1min = f1.tiles
		end
	end
	print(string.format("lone colony on all-plains land: %d tiles at 1 min, %d at 2 min", at1min, f1.tiles))
	check("lone colony on plains 900-1300 tiles in 2 min", f1.tiles >= 900 and f1.tiles <= 1300, tostring(f1.tiles))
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

-- 15. Terrain and countries decode.
do
	local e = Sim.new(WorldMap, Config, 1)
	local waterLetters = { w = true, s = true }
	local ok, bad = true, ""
	local counts: { [string]: number } = {}
	for i = 0, e.width * e.height - 1 do
		local t = e:terrainAt(i)
		counts[t] = (counts[t] or 0) + 1
		local isLand = e:ownerAt(i) ~= Sim.WATER
		if isLand == (waterLetters[t] == true) or Config.Terrain[t] == nil then
			ok, bad = false, string.format("tile %d: %s (land=%s)", i, t, tostring(isLand))
			break
		end
	end
	check("terrain letters: land letters exactly on land", ok, bad)
	local parts = {}
	for _, l in { "p", "f", "j", "d", "t", "h", "m", "i", "s", "w" } do
		table.insert(parts, l .. "=" .. tostring(counts[l] or 0))
	end
	print("terrain counts: " .. table.concat(parts, " "))
	if WorldMap.TerrainRows then
		check("real terrain has mountains", (counts.m or 0) > 100, tostring(counts.m))
		check("Himalaya is mountains or hills", e:terrainAt(tileAt(e, 30.0, 84.0)) == "m" or e:terrainAt(tileAt(e, 30.0, 84.0)) == "h",
			e:terrainAt(tileAt(e, 30.0, 84.0)))
		local desert, total = 0, 0
		for lat = 18, 27 do
			for lon = -5, 24, 2 do
				total += 1
				if e:terrainAt(tileAt(e, lat, lon)) == "d" then
					desert += 1
				end
			end
		end
		check("Sahara is mostly desert", desert > total * 0.6, string.format("%d/%d", desert, total))
	else
		check("no TerrainRows: land defaults to plains", (counts.p or 0) == land, tostring(counts.p))
	end
	if WorldMap.CountryRuns then
		check("Paris is in France", e:countryAt(tileAt(e, 48.9, 2.35)) == "France", tostring(e:countryAt(tileAt(e, 48.9, 2.35))))
		check("Berlin is in Germany", e:countryAt(tileAt(e, 52.5, 13.4)) == "Germany", tostring(e:countryAt(tileAt(e, 52.5, 13.4))))
		check("mid-Atlantic has no country", e:countryAt(tileAt(e, 30, -40)) == nil)
	else
		check("no CountryRuns: no countries", e:countryAt(tileAt(e, 48.9, 2.35)) == nil)
	end
end

-- 16. Mountains slow a front. Synthetic 80x40 map, water on the left and
-- right edges (so nothing wraps), colony on the left, goal column on the right.
do
	local W, H = 80, 40
	local function makeMap(letterAt: (number, number) -> string)
		local runs = { "1" }
		for y = 0, H - 1 do
			table.insert(runs, tostring(W - 2))
			table.insert(runs, if y == H - 1 then "1" else "2")
		end
		local rows = {}
		for y = 0, H - 1 do
			local row = {}
			for x = 0, W - 1 do
				row[x + 1] = if x == 0 or x == W - 1 then "w" else letterAt(x, y)
			end
			rows[y + 1] = table.concat(row)
		end
		return { Width = W, Height = H, Runs = table.concat(runs, ","), TerrainRows = rows }
	end
	-- The colony already owns columns 1..20 and pushes one big attack east;
	-- count ticks until it owns a tile in column 50 (a 12-column band sits at 30..41).
	local function ticksToCross(map): number
		local e = Sim.new(map, Config, 3)
		e:addPlayer(1, "Walker")
		assert(e:spawn(1, e:index(6, H // 2)), "walker spawn failed")
		for y = 0, H - 1 do
			for x = 1, 20 do
				e:setOwner(e:index(x, y), 1)
			end
		end
		local p1 = e.players[1]
		p1.spores = 200000
		assert(e:attack(1, e:index(21, 0), 1.0), "walker attack failed")
		for t = 1, 3000 do
			e:tick()
			for y = 0, H - 1 do
				if e:ownerAt(e:index(50, y)) == 1 then
					return t
				end
			end
		end
		return 3000
	end
	local plains = ticksToCross(makeMap(function() return "p" end))
	local wall = ticksToCross(makeMap(function(x, _) return if x >= 30 and x < 42 then "m" else "p" end))
	local gap = ticksToCross(makeMap(function(x, y)
		return if x >= 30 and x < 42 and y >= 6 and y < H - 6 then "m" else "p"
	end))
	print(string.format("ticks to push 30 columns east: plains %d, mountain gap %d, mountain wall %d", plains, gap, wall))
	check("mountain wall slows the front a lot", wall > plains * 1.5, string.format("%d vs %d", wall, plains))
	check("front flows around a mountain range", gap < wall, string.format("%d vs %d", gap, wall))
	local m = Sim.new(makeMap(function() return "m" end), Config, 1)
	local i = m:index(10, 10)
	check("mountain tile costs more than plains", m:tileCostAt(i, Sim.NEUTRAL) > Config.NeutralTileCost * 2)
	check("terrainAt/countryAt on a map without countries", m:terrainAt(i) == "m" and m:countryAt(i) == nil)
end

-- 17. Wild colonies are named after the countries they start in.
do
	local nCountryNamed, nRegional, nOther = 0, 0, 0
	local isCountry: { [string]: boolean } = {}
	for _, c in WorldMap.Countries or {} do
		isCountry[c] = true
	end
	local listed = {}
	local homeOk = true
	for k = 0, 39 do
		local id = Config.MaxPlayers - k
		local p = ba.players[id]
		if p then
			if k < 10 then
				table.insert(listed, p.name)
			end
			local region, rest = string.match(p.name, "^(%a+) (.+)$")
			if isCountry[p.name] then
				nCountryNamed += 1
			elseif region and isCountry[rest :: string] then
				nRegional += 1
			else
				nOther += 1
			end
		end
	end
	print("first 10 bots: " .. table.concat(listed, ", "))
	print(string.format("bot names: %d country, %d regional, %d fungal", nCountryNamed, nRegional, nOther))
	if WorldMap.CountryRuns then
		check("bot names are country names", nCountryNamed >= 30 and nOther == 0,
			string.format("%d/%d/%d", nCountryNamed, nRegional, nOther))
		-- Each country-named bot spawned inside that country.
		local fresh = Sim.new(WorldMap, Config, 99)
		local fb = Bots.new(fresh, Config)
		fb:spawnAll(40)
		for _, p in fresh.players do
			if isCountry[p.name] then
				local t = p.tileList[1]
				local inside = false
				for _, j in p.tileList do
					if fresh:countryAt(j) == p.name then
						inside = true
					end
				end
				homeOk = homeOk and t ~= nil and inside
			end
		end
		check("country bots start inside their country", homeOk)
		check("biggest country gets a bot", fresh.players[Config.MaxPlayers].name == "Russia", fresh.players[Config.MaxPlayers].name)
	else
		check("no countries: fungal names", nOther == 40)
	end
end

-- 18. Game speed options.
check("speed options validate", Sim.isValidSpeed(Config, 1) and Sim.isValidSpeed(Config, 5)
	and not Sim.isValidSpeed(Config, 4) and not Sim.isValidSpeed(Config, 0) and not Sim.isValidSpeed(Config, 0 / 0)
	and not Sim.isValidSpeed(Config, "2") and not Sim.isValidSpeed(Config, math.huge))
check("default speed is an option", Sim.isValidSpeed(Config, Config.DefaultSpeed))

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
