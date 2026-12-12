-- Headless test for Sim.luau on the real world map.
-- Run from the sporefall folder:  luau tests/sim_test.luau
-- (Uses string requires, which the luau CLI supports; Roblox does not run this file.)

local Config = require("../src/shared/Config")
Config.ShieldSeconds = 0 -- the spawn shield is covered by tests/extras_test.luau
local WorldMap = require("../src/shared/WorldMap")
local Sim = require("../src/shared/Sim")
local Bots = require("../src/shared/Bots")
Config.BuildTimeScale = 0 -- these checks build instantly; tests/match_test.luau covers build times

local passed, failed = 0, 0
-- Ticks per second (10 at TickSeconds 0.1): time-based checks are written in seconds.
local TPS = math.floor(1 / Config.TickSeconds + 0.5)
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
-- Walks the player's own tiles (in their deterministic list order).
local function neutralNeighbor(sim, id: number): number
	local p = sim.players[id]
	if not p then
		return -1
	end
	for _, i in p.tileList do
		local l, r, u, d = sim:neighbors(i)
		for _, n in { l, r, u, d } do
			if n >= 0 and sim:ownerAt(n) == Sim.NEUTRAL then
				return n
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
	for t = 1, 60 * TPS do
		if t % (2 * TPS) == 1 then
			sim:attack(1, neutralNeighbor(sim, 1), 0.5)
			sim:attack(2, neutralNeighbor(sim, 2), 0.5)
		end
		if t == 40 * TPS then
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
local N = sim.width * sim.height
check("map size", sim.width == WorldMap.Width and sim.height == WorldMap.Height and N == WorldMap.Width * WorldMap.Height,
	string.format("%d x %d", sim.width, sim.height))
check("land share 25-35%", land > N * 0.25 and land < N * 0.35, string.format("%d of %d", land, N))
print(string.format("map %d x %d, %d land tiles", sim.width, sim.height, land))
check("Paris is land", sim:ownerAt(tileAt(sim, 48.0, 2.35)) == Sim.NEUTRAL)
check("mid-Atlantic is water", sim:ownerAt(tileAt(sim, 30, -40)) == Sim.WATER)

-- 2. Spawning claims a patch and cannot be done twice or on water.
sim:addPlayer(1, "Alice")
check("cannot spawn on water", not sim:spawn(1, tileAt(sim, 30, -40)))
check("spawn on land", sim:spawn(1, tileAt(sim, 46.5, 2.5)))
local tilesAfterSpawn = sim.players[1].tiles
check("spawn claims a small patch (9-50 tiles)", tilesAfterSpawn >= 9 and tilesAfterSpawn <= 50, tostring(tilesAfterSpawn))
check("cannot spawn twice", not sim:spawn(1, tileAt(sim, 40, -100)))

-- 3. Sending 50% spores spreads into neutral land and spends spores.
local before = sim.players[1].spores
check("attack starts", sim:attack(1, tileAt(sim, 44.0, 4.0), 0.5))
check("spores deducted", sim.players[1].spores == before - math.floor(before * 0.5))
for _ = 1, 6 * TPS do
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
print(string.format("after 60 s: Alice %d tiles, %.0f spores; Bob %d tiles, %.0f spores",
	a.players[1].tiles, a.players[1].spores, a.players[2].tiles, a.players[2].spores))

-- 7. Deterministic: same seed and actions give the same grid.
local b = run(42)
check("deterministic", buffer.tostring(a.owner) == buffer.tostring(b.owner))

check("both colonies grew", a.players[1].tiles > 400 and a.players[2].tiles > 400)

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
	local thriveMul = if e:isThriving(1) then 1 + (Config.ThriveNutrientBonus or 0) else 1 -- green-zone bonus
	check("nutrients income formula", math.abs(small - (Config.BaseNutrients + Config.NutrientsPerTile * t0) * thriveMul) < 1e-9)
	for t = 1, 60 * TPS do
		if t % (2 * TPS) == 1 then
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

-- 12. Regrowth: an optimal amount of spores. Peaks inside Config.OptimalFill,
-- clearly lower at 5% and 95% full, nothing at the cap.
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
	-- The pure curve on a big cap (so MinRegrowth does not flatten it).
	local C = 1e6
	local function f(x)
		return Sim.regrowthPerTick(Config, C * x, C, 0)
	end
	local bestX, best = 0, -1
	for k = 0, 1000 do
		local v = f(k / 1000)
		if v > best then
			bestX, best = k / 1000, v
		end
	end
	local band = Config.OptimalFill
	check("Config.OptimalFill is a band", type(band) == "table" and band.low > 0.1 and band.low < band.high and band.high < 0.9)
	check("regrowth peaks inside OptimalFill", bestX >= band.low and bestX <= band.high,
		string.format("peak at %.3f, band %.2f-%.2f", bestX, band.low, band.high))
	check("regrowth >= 85% of peak across OptimalFill", f(band.low) >= 0.84 * best and f(band.high) >= 0.84 * best
		and f((band.low + band.high) / 2) >= 0.84 * best)
	check("regrowth below 85% of peak outside OptimalFill", f(band.low - 0.05) < 0.85 * best and f(band.high + 0.05) < 0.85 * best)
	check("regrowth at 5% full ~25-30% of peak", f(0.05) >= 0.2 * best and f(0.05) <= 0.35 * best,
		string.format("%.2f", f(0.05) / best))
	check("regrowth at 95% full small, nothing when full", f(0.95) < 0.1 * best and f(1.0) == 0,
		string.format("%.3f", f(0.95) / best))
	check("regrowthPerTick adds the bonus", math.abs(Sim.regrowthPerTick(Config, C * 0.5, C, 7) - f(0.5) - 7) < 1e-6)
	print(string.format("regrowth curve (share of peak): 0%% %.2f, 5%% %.2f, 20%% %.2f, %d%% 1.00, 80%% %.2f, 95%% %.2f; optimal band %.2f-%.2f; peak %.1f%% of cap per second",
		f(0) / best, f(0.05) / best, f(0.2) / best, math.floor(bestX * 100 + 0.5), f(0.8) / best, f(0.95) / best, band.low, band.high,
		best / C * TPS * 100))
end

-- 13. A lone colony spending sensibly (send 40% whenever half full, checked
-- once a second) for 2 minutes at 1x.
do
	local e = Sim.new(WorldMap, Config, 7)
	e:addPlayer(1, "Lone")
	e:spawn(1, tileAt(e, 55, 60)) -- central Russia: room to grow in every direction
	local p1 = e.players[1]
	for t = 1, 120 * TPS do
		if t % TPS == 0 and p1.spores >= e:sporeCap(p1) * 0.5 then
			e:attack(1, neutralNeighbor(e, 1), 0.4)
		end
		e:tick()
	end
	print(string.format("lone colony after 2 min: %d tiles, %.0f nutrients", p1.tiles, p1.nutrients))
	check("lone colony ~ a large country in 2 min (3500-4500 tiles)", p1.tiles >= 3500 and p1.tiles <= 4500, tostring(p1.tiles))

	-- Same on the same land with every land tile plains (terrain stripped).
	local flat = Sim.new({ Width = WorldMap.Width, Height = WorldMap.Height, Runs = WorldMap.Runs }, Config, 7)
	flat:addPlayer(1, "Lone")
	flat:spawn(1, tileAt(flat, 55, 60))
	local f1 = flat.players[1]
	local at1min = 0
	for t = 1, 120 * TPS do
		if t % TPS == 0 and f1.spores >= flat:sporeCap(f1) * 0.5 then
			flat:attack(1, neutralNeighbor(flat, 1), 0.4)
		end
		flat:tick()
		if t == 60 * TPS then
			at1min = f1.tiles
		end
	end
	print(string.format("lone colony on all-plains land: %d tiles at 1 min, %d at 2 min", at1min, f1.tiles))
	check("lone colony on plains 4000-7500 tiles in 2 min", f1.tiles >= 4000 and f1.tiles <= 7500, tostring(f1.tiles))
	check("plains faster than real terrain", f1.tiles > p1.tiles)
end

-- 14. 40 wild colonies for 2 minutes.
local function runBots(seed: number)
	local e = Sim.new(WorldMap, Config, seed)
	local bots = Bots.new(e, Config)
	local n = bots:spawnAll(40)
	local t0 = os.clock()
	for _ = 1, 120 * TPS do
		bots:tick()
		e:tick()
		e:takeChanges()
	end
	return e, n, (os.clock() - t0) / (120 * TPS) * 1000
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
		check("Himalaya is mountains or hills", e:terrainAt(tileAt(e, 31.0, 84.0)) == "m" or e:terrainAt(tileAt(e, 31.0, 84.0)) == "h",
			e:terrainAt(tileAt(e, 31.0, 84.0)))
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
		check("Paris is in France", e:countryAt(tileAt(e, 48.0, 2.35)) == "France", tostring(e:countryAt(tileAt(e, 48.0, 2.35))))
		check("Berlin is in Germany", e:countryAt(tileAt(e, 52.5, 13.4)) == "Germany", tostring(e:countryAt(tileAt(e, 52.5, 13.4))))
		check("mid-Atlantic has no country", e:countryAt(tileAt(e, 30, -40)) == nil)
	else
		check("no CountryRuns: no countries", e:countryAt(tileAt(e, 48.0, 2.35)) == nil)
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

-- 17. Wild colonies: at most one per country, named exactly after it, and
-- started inside it.
do
	local isCountry: { [string]: boolean } = {}
	for _, c in WorldMap.Countries or {} do
		isCountry[c] = true
	end
	local listed = {}
	local nCountry, nOther = 0, 0
	local seen: { [string]: boolean } = {}
	local unique = true
	for k = 0, 39 do
		local p = ba.players[Config.MaxPlayers - k]
		if p then
			if k < 10 then
				table.insert(listed, p.name)
			end
			if isCountry[p.name] then
				nCountry += 1
			else
				nOther += 1
			end
			if seen[p.name] then
				unique = false
			end
			seen[p.name] = true
		end
	end
	print("first 10 bots: " .. table.concat(listed, ", "))
	if WorldMap.CountryRuns then
		check("bot names are exactly country names (WorldMap.Countries)", nCountry == nSpawned and nOther == 0,
			string.format("%d country, %d other", nCountry, nOther))
		check("one bot per country (names unique)", unique)
		local fresh = Sim.new(WorldMap, Config, 99)
		local fb = Bots.new(fresh, Config)
		fb:spawnAll(40)
		local homeOk = true
		for _, p in fresh.players do
			local inside = false
			for _, j in p.tileList do
				if fresh:countryAt(j) == p.name then
					inside = true
				end
			end
			homeOk = homeOk and inside
		end
		check("country bots start inside their country", homeOk)
		check("biggest country gets a bot", fresh.players[Config.MaxPlayers].name == "Russia", fresh.players[Config.MaxPlayers].name)
		-- BotCount is a maximum: asking for more colonies than eligible
		-- countries spawns one per eligible country, no more.
		local eligible = 0
		do
			local counts: { [number]: number } = {}
			local c0 = Sim.new(WorldMap, Config, 1)
			for i = 0, c0.width * c0.height - 1 do
				local c = c0:countryIndexAt(i)
				if c > 0 and c0:ownerAt(i) == Sim.NEUTRAL then
					counts[c] = (counts[c] or 0) + 1
				end
			end
			local names: { [string]: boolean } = {}
			for c, n in counts do
				if n >= Config.BotMinCountryTiles and not names[c0.countries[c]] then
					names[c0.countries[c]] = true
					eligible += 1
				end
			end
		end
		local many = Sim.new(WorldMap, Config, 5)
		local nMany = Bots.new(many, Config):spawnAll(Config.MaxPlayers)
		local manyNames: { [string]: boolean } = {}
		local manyOk = true
		for _, p in many.players do
			manyOk = manyOk and isCountry[p.name] == true and not manyNames[p.name]
			manyNames[p.name] = true
		end
		print(string.format("eligible countries (>= %d tiles): %d; spawnAll(%d) spawned %d", Config.BotMinCountryTiles,
			eligible, Config.MaxPlayers, nMany))
		check("BotCount is a max: at most one bot per eligible country", nMany <= eligible and nMany > 40 and manyOk,
			string.format("%d of %d", nMany, eligible))
	else
		check("no countries: no wild colonies", nSpawned == 0)
	end
end

-- 17b. Names map (what the Names remote and GetSnapshot's 7th value send).
do
	local e = Sim.new(WorldMap, Config, 31)
	e:addPlayer(1, "builderman")
	local nb = Bots.new(e, Config):spawnAll(3)
	local names = e:namesMap()
	local count, ok = 0, true
	for k, v in names do
		count += 1
		local id = tonumber(k)
		ok = ok and type(k) == "string" and id ~= nil and e.players[id :: number] ~= nil and e.players[id :: number].name == v
	end
	check("names map: every colony by tostring(id)", ok and count == 1 + nb and names["1"] == "builderman"
		and names[tostring(Config.MaxPlayers)] == e.players[Config.MaxPlayers].name, tostring(count))
	e:removePlayer(1)
	check("names map drops a colony that left", e:namesMap()["1"] == nil)
end

-- 17c. RLE snapshot round-trips (GetSnapshot's 3rd value).
do
	local e = Sim.new(WorldMap, Config, 32)
	Bots.new(e, Config):spawnAll(10)
	for _ = 1, 5 * TPS do
		e:tick()
	end
	local rle = e:snapshotRLE()
	local n = e.width * e.height
	local total, okRuns = 0, true
	for k = 0, buffer.len(rle) // 5 - 1 do
		local len = buffer.readu32(rle, k * 5 + 1)
		okRuns = okRuns and len > 0 and (k == 0 or buffer.readu8(rle, k * 5) ~= buffer.readu8(rle, k * 5 - 5))
		total += len
	end
	check("RLE snapshot: 5-byte records, runs add up to width * height", buffer.len(rle) % 5 == 0 and total == n and okRuns)
	check("RLE snapshot round-trips", buffer.tostring(Sim.decodeRLE(rle, n)) == buffer.tostring(e:snapshot()))
	print(string.format("snapshot: %d bytes RLE vs %d raw", buffer.len(rle), n))
end

-- 17d. The front advances as a smooth, solid band: on flat plains, after
-- a while every tile within the conquered radius is owned (no holes, no
-- salt-and-pepper), and the edge is round (max radius close to min).
do
	local W, H = 120, 120
	local runs = { "1" }
	for y = 0, H - 1 do
		table.insert(runs, tostring(W - 2))
		table.insert(runs, if y == H - 1 then "1" else "2")
	end
	local e = Sim.new({ Width = W, Height = H, Runs = table.concat(runs, ",") }, Config, 2)
	e:addPlayer(1, "Wave")
	local c = e:index(60, 60)
	assert(e:spawn(1, c), "wave spawn failed")
	e.players[1].spores = 200000
	assert(e:attack(1, c + 4, 0.25), "wave attack failed")
	local holesOk, roundOk, minR, maxR = true, true, 0, 0
	for t = 1, 40 do
		e:tick()
		if t % 10 == 0 then
			-- Radius of the nearest unowned tile vs the farthest owned one.
			minR, maxR = math.huge, 0
			for i = 0, W * H - 1 do
				if e:ownerAt(i) ~= Sim.WATER then
					local d = math.sqrt(Sim.dist2(e, i, c))
					if e:ownerAt(i) == 1 then
						maxR = math.max(maxR, d)
					else
						minR = math.min(minR, d)
					end
				end
			end
			-- A hole: an unowned tile with all four neighbours owned.
			for i = 0, W * H - 1 do
				if e:ownerAt(i) == Sim.NEUTRAL then
					local l, r, u, d = e:neighbors(i)
					if e:ownerAt(l) == 1 and e:ownerAt(r) == 1 and u >= 0 and e:ownerAt(u) == 1 and d >= 0 and e:ownerAt(d) == 1 then
						holesOk = false
					end
				end
			end
			roundOk = roundOk and maxR - minR <= 2.5
		end
	end
	print(string.format("wave after 40 ticks: owned radius %.1f, nearest unowned %.1f, %d tiles", maxR, minR, e.players[1].tiles))
	check("front advances as a solid band (no holes behind it)", holesOk)
	check("front stays round (owned radius - unowned radius <= 2.5)", roundOk, string.format("%.1f vs %.1f", maxR, minR))
	check("front advances about one layer per tick", maxR >= 30 and maxR <= 46, string.format("%.1f", maxR))
end

-- 18. Game speed options.
check("speed options validate", Sim.isValidSpeed(Config, 1) and Sim.isValidSpeed(Config, 5)
	and not Sim.isValidSpeed(Config, 4) and not Sim.isValidSpeed(Config, 0) and not Sim.isValidSpeed(Config, 0 / 0)
	and not Sim.isValidSpeed(Config, "2") and not Sim.isValidSpeed(Config, math.huge))
check("default speed is an option", Sim.isValidSpeed(Config, Config.DefaultSpeed))

-- 19. Phase 3: growth costs (shared by server and client).
local function coastalNear(sim, lat: number, lon: number): number
	local c = tileAt(sim, lat, lon)
	local best, bd = -1, math.huge
	for i = 0, sim.width * sim.height - 1 do
		if sim:isCoastal(i) then
			local d = Sim.dist2(sim, i, c)
			if d < bd then
				best, bd = i, d
			end
		end
	end
	return best
end

do
	check("growth order", #Config.GrowthOrder == 6 and Config.GrowthOrder[1] == "fruiting"
		and Config.GrowthOrder[2] == "wall" and Config.GrowthOrder[3] == "dock")
	local fb = Config.Growths.fruiting.baseCost
	check("growth cost formula", Config.GrowthCost("fruiting", 0) == fb
		and Config.GrowthCost("fruiting", 2) == math.floor(fb * Config.GrowthCostGrowth ^ 2 + 0.5)
		and Config.GrowthCost("wall", 1) > Config.GrowthCost("wall", 0)
		and Config.GrowthCost("nope", 0) == math.huge)
	print(string.format("growth costs (0/1/2/4 owned): fruiting %d/%d/%d/%d, wall %d/%d/%d/%d, dock %d/%d/%d/%d",
		Config.GrowthCost("fruiting", 0), Config.GrowthCost("fruiting", 1), Config.GrowthCost("fruiting", 2), Config.GrowthCost("fruiting", 4),
		Config.GrowthCost("wall", 0), Config.GrowthCost("wall", 1), Config.GrowthCost("wall", 2), Config.GrowthCost("wall", 4),
		Config.GrowthCost("dock", 0), Config.GrowthCost("dock", 1), Config.GrowthCost("dock", 2), Config.GrowthCost("dock", 4)))
end

-- 20. Building, upgrading and refusals; Fruiting Bodies raise the cap.
do
	local e = Sim.new(WorldMap, Config, 11)
	e:addPlayer(1, "Builder")
	e:addPlayer(2, "Other")
	local home = tileAt(e, 55, 60)
	assert(e:spawn(1, home), "builder spawn failed")
	assert(e:spawn(2, home + 40), "other spawn failed")
	local p1 = e.players[1]
	-- Give the builder a 15x15 block so there is room to spread growths out.
	for dy = -7, 7 do
		for dx = -7, 7 do
			e:setOwner(home + dy * e.width + dx, 1)
		end
	end
	p1.nutrients = 0
	local ok, why = e:canBuild(1, home, "fruiting")
	check("build refused without nutrients", not ok and why == "nutrients" and not e:build(1, home, "fruiting"), tostring(why))
	p1.nutrients = 1e6
	local cap0 = e:sporeCap(p1)
	p1.spores = cap0 * 0.5
	local regrow0 = e:regrowth(p1)
	local c1 = e:growthCost(1, "fruiting")
	check("build fruiting body", e:build(1, home, "fruiting") and p1.nutrients == 1e6 - c1
		and e:growthAt(home) ~= nil and (e:growthAt(home) :: any).level == 1)
	check("growth change flagged", e:takeGrowthsChanged() and not e:takeGrowthsChanged())
	local c2 = e:growthCost(1, "fruiting")
	check("next fruiting costs more", c2 > c1 and c2 == Config.GrowthCost("fruiting", 1))
	check("upgrade same kind", e:build(1, home, "fruiting") and (e:growthAt(home) :: any).level == 2
		and p1.growthLevels.fruiting == 2 and p1.nutrients == 1e6 - c1 - c2)
	local fdef = Config.Growths.fruiting
	check("fruiting raises spore cap", e:sporeCap(p1) == cap0 + 2 * fdef.capPerLevel,
		string.format("%d -> %d", cap0, e:sporeCap(p1)))
	p1.spores = e:sporeCap(p1) * 0.5
	check("fruiting raises regrowth", e:regrowth(p1) > regrow0 + 2 * fdef.regrowthPerLevel - 1e-9,
		string.format("%.1f -> %.1f", regrow0, e:regrowth(p1)))
	ok, why = e:canBuild(1, home, "wall")
	check("other kind on an occupied tile refused", not ok and why == "occupied", tostring(why))
	local gap = Config.GrowthMinSpacing
	ok, why = e:canBuild(1, home + gap, "wall")
	check("growth within GrowthMinSpacing refused", not ok and why == "spacing", tostring(why))
	check("growth just beyond GrowthMinSpacing allowed", e:build(1, home + gap + 1, "wall"))
	ok, why = e:canBuild(1, home + 40, "fruiting")
	check("cannot build on another colony's tile", not ok and why == "tile", tostring(why))
	ok, why = e:canBuild(1, home - 6 * e.width, "dock")
	check("dock must be coastal", not ok and why == "coastal", tostring(why))
	for _ = 1, 3 do
		e:build(1, home, "fruiting")
	end
	ok, why = e:canBuild(1, home, "fruiting")
	check("no level cap", (e:growthAt(home) :: any).level == 5 and ok, tostring(why))
	local snap = e:growthsSnapshot()
	check("growths snapshot", #snap == 2 and snap[1].tile == home and snap[1].kind == "fruiting"
		and snap[1].level == 5 and snap[1].owner == 1 and snap[2].kind == "wall")

	-- A coastal dock (Brest) builds.
	local c = Sim.new(WorldMap, Config, 12)
	c:addPlayer(1, "Coast")
	local brest = coastalNear(c, 48.4, -4.5)
	assert(c:spawn(1, brest), "coast spawn failed")
	c.players[1].nutrients = 1e5
	check("dock on a coastal tile", c:isCoastal(brest) and c:build(1, brest, "dock"))
end

-- 21. Chitin Walls slow an enemy front. Synthetic 80x40 map with water edges:
-- the attacker owns columns 1..20, the defender 21..78; count ticks until the
-- attacker reaches column 40, with and without a line of walls at column 30.
do
	local W, H = 80, 40
	local runs = { "1" }
	for y = 0, H - 1 do
		table.insert(runs, tostring(W - 2))
		table.insert(runs, if y == H - 1 then "1" else "2")
	end
	local map = { Width = W, Height = H, Runs = table.concat(runs, ",") }
	local function ticksToReach(walls: boolean): (number, number)
		local e = Sim.new(map, Config, 3)
		e:addPlayer(1, "Attacker")
		e:addPlayer(2, "Defender")
		assert(e:spawn(1, e:index(6, H // 2)), "attacker spawn failed")
		assert(e:spawn(2, e:index(60, H // 2)), "defender spawn failed")
		for y = 0, H - 1 do
			for x = 1, W - 2 do
				e:setOwner(e:index(x, y), if x <= 20 then 1 else 2)
			end
		end
		local d = e.players[2]
		if walls then
			d.nutrients = 1e30
			for y = 1, H - 1, Config.GrowthMinSpacing + 1 do
				for _ = 1, 5 do
					e:build(2, e:index(30, y), "wall")
				end
			end
		end
		local p1 = e.players[1]
		p1.spores = 30000
		assert(e:attack(1, e:index(21, 0), 1.0), "attack failed")
		for t = 1, 3000 do
			d.spores = 500 -- keep the defender's density fixed so only walls differ
			e:tick()
			for y = 0, H - 1 do
				if e:ownerAt(e:index(40, y)) == 1 then
					return t, e:sporesInFlight(1)
				end
			end
		end
		return 3000, 0
	end
	local plain, leftPlain = ticksToReach(false)
	local walled, leftWalled = ticksToReach(true)
	print(string.format("ticks to push to column 40: no walls %d (%.0f spores left), walls %d (%.0f left)",
		plain, leftPlain, walled, leftWalled))
	check("walls slow an enemy front", walled > plain * 1.3, string.format("%d vs %d", walled, plain))
	check("walls cost the attacker more", leftWalled < leftPlain, string.format("%.0f vs %.0f", leftWalled, leftPlain))

	local e = Sim.new(map, Config, 4)
	e:addPlayer(1, "A")
	e:addPlayer(2, "B")
	e:spawn(2, e:index(40, 20))
	e.players[2].nutrients = 1e9
	local wt = e:index(40, 20)
	local m0, s0 = e:defenseAt(wt)
	for _ = 1, 5 do
		e:build(2, wt, "wall")
	end
	local m5, s5 = e:defenseAt(wt)
	local mFar = e:defenseAt(e:index(40 + Config.Growths.wall.radius + 2, 20))
	check("wall defense multiplier, capped", m0 == 1 and s0 == 1 and m5 > 1 and s5 > 1
		and m5 <= Config.MaxDefenseMul and mFar == 1, string.format("%.2f %.2f %.2f", m5, s5, mFar))
end

-- 22. Capturing growths: owner changes and the level drops by one; gone at 0.
-- Docks are kept (at least level 1).
do
	local e = Sim.new(WorldMap, Config, 13)
	e:addPlayer(1, "A")
	e:addPlayer(2, "B")
	local t2 = tileAt(e, 55, 60)
	assert(e:spawn(2, t2))
	assert(e:spawn(1, t2 + 30))
	local a, b = e.players[1], e.players[2]
	b.nutrients = 1e6
	e:build(2, t2, "fruiting")
	e:build(2, t2, "fruiting")
	e:takeGrowthsChanged()
	local capB = e:sporeCap(b)
	e:setOwner(t2, 1)
	local g = e:growthAt(t2) :: any
	check("captured growth changes owner, loses a level", g ~= nil and g.owner == 1 and g.level == 1
		and a.growthLevels.fruiting == 1 and b.growthLevels.fruiting == 0 and #b.growths == 0 and #a.growths == 1)
	check("loser's cap drops", e:sporeCap(b) < capB)
	check("capture flags a growth change", e:takeGrowthsChanged())
	e:setOwner(t2, 2)
	check("level-1 growth destroyed on capture", e:growthAt(t2) == nil and #a.growths == 0
		and (a.growthLevels.fruiting or 0) == 0 and #e.growthList == 0)

	local c = Sim.new(WorldMap, Config, 14)
	c:addPlayer(1, "A")
	c:addPlayer(2, "B")
	local brest = coastalNear(c, 48.4, -4.5)
	assert(c:spawn(2, brest))
	c.players[2].nutrients = 1e5
	assert(c:build(2, brest, "dock"))
	c:setOwner(brest, 1)
	local dg = c:growthAt(brest) :: any
	check("capturing a dock gives you the dock", dg ~= nil and dg.owner == 1 and dg.kind == "dock" and dg.level == 1)
	-- A colony that leaves loses its growths.
	c:removePlayer(1)
	check("growths of a leaving colony are removed", c:growthAt(brest) == nil and #c.growthList == 0)
end

-- 23. Rafts: Brittany to the US east coast, landing and spreading on.
do
	local e = Sim.new(WorldMap, Config, 15)
	e:addPlayer(1, "Sailor")
	e:addPlayer(2, "Yank")
	local brest = coastalNear(e, 48.4, -4.5)
	local ny = coastalNear(e, 40.5, -74.0)
	assert(e:spawn(1, brest), "sailor spawn failed")
	local p1 = e.players[1]
	p1.spores = 5000
	check("raft refused onto water", not e:raft(1, tileAt(e, 30, -40), 0.5))
	check("raft refused onto own land", not e:raft(1, brest, 0.5))
	-- Lenient aiming: an inland click lands on the nearest coast of the same owner (or -1).
	local inland = tileAt(e, 55, 60)
	local snapped = e:raftLanding(1, inland)
	check("inland raft target snaps to a coast", snapped == -1 or (e:isCoastal(snapped) and e:ownerAt(snapped) == e:ownerAt(inland)))
	local before = p1.spores
	local t0 = os.clock()
	check("raft launches without a dock", e:raft(1, ny, 0.5))
	local ms = (os.clock() - t0) * 1000
	local r = e.rafts[1]
	check("raft spores deducted", p1.spores == before - math.floor(before * 0.5) and r.spores == math.floor(before * 0.5))
	check("raft counted in flight", e:sporesInFlight(1) >= r.spores)
	check("raft path from own coast across the ocean", e:ownerAt(r.path[1]) == 1 and e:isCoastal(r.path[1]) and r.path[#r.path] == ny and #r.path > 60,
		tostring(#r.path))
	local nearest, nd = -1, math.huge
	for _, t in p1.tileList do
		if e:isCoastal(t) then
			local d = Sim.dist2(e, t, ny)
			if d < nd then
				nearest, nd = t, d
			end
		end
	end
	check("raft leaves from the coast nearest the landing spot", Sim.dist2(e, r.path[1], ny) == nd)
	local waterOk = true
	for k = 2, #r.path - 1 do
		waterOk = waterOk and e:ownerAt(r.path[k]) == Sim.WATER
	end
	check("raft path is all water", waterOk)
	local snap = e:raftsSnapshot()
	check("raft snapshot", #snap == 1 and snap[1].kind == "raft" and snap[1].owner == 1
		and math.abs(snap[1].x - (r.path[1] % e.width + 0.5)) < 1e-6 and snap[1].spores == r.spores)
	local maxOk = true
	for _ = 2, Config.MaxRaftsPerPlayer do
		maxOk = maxOk and e:raft(1, ny, 0.1)
	end
	check("raft limit per player", maxOk and not e:raft(1, ny, 0.1) and e:raftCount(1) == Config.MaxRaftsPerPlayer)
	local landedAt = -1
	for t = 1, 120 * TPS do
		e:tick()
		if #e.rafts == 0 then
			landedAt = t
			break
		end
	end
	print(string.format("raft Brest -> New York: %d tiles of path, search %.1f ms, landed after %d ticks",
		#r.path - 1, ms, landedAt))
	check("raft lands and claims the tile", landedAt > 0 and e:ownerAt(ny) == 1)
	local tilesAtLanding = p1.tiles
	for _ = 1, 3 * TPS do
		e:tick()
	end
	check("beachhead keeps spreading", p1.tiles > tilesAtLanding + 5, string.format("%d -> %d", tilesAtLanding, p1.tiles))

	-- A raft into an enemy coast takes the landing tile from them.
	local e2 = Sim.new(WorldMap, Config, 16)
	e2:addPlayer(1, "Sailor")
	e2:addPlayer(2, "Yank")
	assert(e2:spawn(1, brest))
	assert(e2:spawn(2, ny))
	e2.players[1].nutrients = 1e5
	assert(e2:build(1, brest, "dock"))
	e2.players[1].spores = 20000
	e2.players[2].spores = 10
	check("raft at an enemy launches", e2:raft(1, ny, 1.0))
	for _ = 1, 120 * TPS do
		e2:tick()
		if #e2.rafts == 0 then
			break
		end
	end
	check("raft takes an enemy beach", e2:ownerAt(ny) == 1)
end

-- 23b. Rivers and Antarctica: rivers are water (they split land, docks go on
-- their banks, rafts cross them) and Antarctica is unclaimed land.
do
	local e = Sim.new(WorldMap, Config, 17)
	local y = tileAt(e, 35.0, -90.1) // e.width
	local west, east = -1, -1
	for x = math.floor((-92 + 180) / 360 * e.width), math.floor((-88 + 180) / 360 * e.width) do
		local i = y * e.width + x
		if e:ownerAt(i) == Sim.NEUTRAL and e:ownerAt(i + 1) == Sim.WATER then
			for k = 2, 3 do
				if e:ownerAt(i + k) == Sim.NEUTRAL then
					west, east = i, i + k
					break
				end
			end
			if west >= 0 then
				break
			end
		end
	end
	check("Mississippi is a narrow river of water near Memphis", west >= 0)
	check("river banks are coastal", e:isCoastal(west) and e:isCoastal(east))
	e:addPlayer(1, "West")
	assert(e:spawn(1, west), "west bank spawn failed")
	e.players[1].nutrients = 1e5
	e.players[1].spores = 5000
	check("a Spore Dock fits on a river bank", e:canBuild(1, west, "dock"))
	check("spawn stays on its own bank", e:ownerAt(east) ~= 1)
	check("raft crosses the river", e:raft(1, east, 0.3) and #e.rafts[1].path <= 8, if e.rafts[1] then tostring(#e.rafts[1].path) else "no raft")
	local ant = tileAt(e, -75.0, 0.0)
	check("Antarctica is land", e:ownerAt(ant) == Sim.NEUTRAL)
	check("Antarctica belongs to no country", e:countryAt(ant) == nil, tostring(e:countryAt(ant)))
end

-- 24. Trade: Drift Pods between two colonies' docks pay both owners.
do
	local e = Sim.new(WorldMap, Config, 17)
	e:addPlayer(1, "Brest")
	e:addPlayer(2, "Lisbon")
	local t1 = coastalNear(e, 48.4, -4.5)
	local t2 = coastalNear(e, 38.7, -9.4)
	assert(e:spawn(1, t1) and e:spawn(2, t2), "trade spawns failed")
	e.players[1].nutrients = 1e4
	e.players[2].nutrients = 1e4
	assert(e:build(1, t1, "dock") and e:build(2, t2, "dock"), "trade docks failed")
	local sawPod = false
	for _ = 1, Config.TradeIntervalTicks * 3 do
		e:tick()
		for _, r in e.rafts do
			if r.kind == "trade" then
				sawPod = true
			end
		end
	end
	local a, b = e.players[1], e.players[2]
	check("drift pods launch", sawPod)
	check("trade nutrients arrive for both owners", a.tradeIncome > 0 and b.tradeIncome > 0,
		string.format("%.1f / %.1f", a.tradeIncome, b.tradeIncome))
	print(string.format("trade Brest <-> Lisbon after %d ticks: %.0f / %.0f nutrients", Config.TradeIntervalTicks * 3,
		a.tradeIncome, b.tradeIncome))
end

-- 25. 40 wild colonies for 5 minutes with growths, rafts and trade: deterministic and fast.
do
	local function runLong(seed: number)
		local e = Sim.new(WorldMap, Config, seed)
		local bots = Bots.new(e, Config)
		bots:spawnAll(40)
		e:seaComponentAt(0) -- the server builds this at startup
		local rafts, pods = 0, 0
		local seen = {}
		local t0 = os.clock()
		for _ = 1, 300 * TPS do
			bots:tick()
			e:tick()
			e:takeChanges()
			for _, r in e.rafts do
				if not seen[r.id] then
					seen[r.id] = true
					if r.kind == "raft" then
						rafts += 1
					else
						pods += 1
					end
				end
			end
		end
		local ms = (os.clock() - t0) / (300 * TPS) * 1000
		local parts = {}
		for _, g in e:growthsSnapshot() do
			table.insert(parts, string.format("%d:%s:%d:%d", g.tile, g.kind, g.level, g.owner))
		end
		for _, r in e:raftsSnapshot() do
			table.insert(parts, string.format("r%d:%d:%.3f:%.3f", r.id, r.owner, r.x, r.y))
		end
		for id = 1, Config.MaxPlayers do
			local p = e.players[id]
			if p then
				table.insert(parts, string.format("p%d:%.3f:%.3f", id, p.spores, p.nutrients))
			end
		end
		return e, table.concat(parts, ","), rafts, pods, ms
	end
	local ea, sa, rafts, pods, msA = runLong(21)
	local eb, sb, _, _, msB = runLong(21)
	local kinds: { [string]: number } = {}
	for _, g in ea.growthList do
		kinds[g.kind] = (kinds[g.kind] or 0) + 1
	end
	print(string.format("bots after 5 min: %d growths (%d fruiting, %d wall, %d dock), %d rafts, %d drift pods, avg %.2f ms per tick",
		#ea.growthList, kinds.fruiting or 0, kinds.wall or 0, kinds.dock or 0, rafts, pods, (msA + msB) / 2))
	check("bots build growths of every kind", (kinds.fruiting or 0) > 0 and (kinds.wall or 0) > 0 and (kinds.dock or 0) > 0)
	check("bots trade", pods > 0, tostring(pods))
	check("deterministic with growths, rafts and bots", sa == sb and buffer.tostring(ea.owner) == buffer.tostring(eb.owner))
	local listsOk = true
	for id, p in ea.players do
		local levels: { [string]: number } = {}
		for _, g in p.growths do
			listsOk = listsOk and g.owner == id and ea:growthAt(g.tile) == g and ea:ownerAt(g.tile) == id
			levels[g.kind] = (levels[g.kind] or 0) + g.level
		end
		for k, v in p.growthLevels do
			listsOk = listsOk and (levels[k] or 0) == v
		end
	end
	check("growth bookkeeping consistent", listsOk)
	check("avg tick with 40 bots and growths < 10 ms", (msA + msB) / 2 < 10, string.format("%.2f", (msA + msB) / 2))
end

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
