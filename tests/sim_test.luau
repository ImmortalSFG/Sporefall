-- Headless test for Sim.luau on the real world map.
-- Run from the sporefall folder:  luau tests/sim_test.luau
-- (Uses string requires, which the luau CLI supports; Roblox does not run this file.)

local Config = require("../src/shared/Config")
local WorldMap = require("../src/shared/WorldMap")
local Sim = require("../src/shared/Sim")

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

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
