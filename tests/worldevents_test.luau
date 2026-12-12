-- Headless test for world events: Antifungal Rain and the Hivefall strike.
-- Run from the sporefall folder:  luau tests/worldevents_test.luau

local Config = require("../src/shared/Config")
local WorldMap = require("../src/shared/WorldMap")
local Sim = require("../src/shared/Sim")
local Match = require("../src/shared/Match")
local WorldEvents = require("../src/shared/WorldEvents")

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

local function near(a: number, b: number): boolean
	return math.abs(a - b) < 1e-3
end

-- The equation
local sev = function(s)
	return WorldEvents.rainSeverity(Config, s)
end
check("tiny colony untouched", sev(0.005) == 0)
check("1% land ~0.1%", near(sev(0.01), 0.6 * 0.04 ^ 2))
check("10% land 9.6%", near(sev(0.10), 0.096))
check("25% land max 60%", near(sev(0.25), 0.6))
check("80% land capped at 60%", near(sev(0.8), 0.6))
check("monotonic", sev(0.05) < sev(0.1) and sev(0.1) < sev(0.2))

-- A world with one big colony (grown by hand) and one small one.
local sim = Sim.new(WorldMap, Config, 3)
local LAND = Match.landTiles(sim)
sim:addPlayer(1, "Big")
sim:addPlayer(2, "Small")
local function landTile(from: number): number
	for i = from, sim.width * sim.height - 1 do
		if sim:ownerAt(i) == Sim.NEUTRAL then
			return i
		end
	end
	return -1
end
assert(sim:spawn(2, landTile(sim.width * 120 + 600)))
-- Big: flood-fill neutral land from a start tile up to 20% of the world's land.
do
	local x = math.floor((90 + 180) / 360 * sim.width)
	local y = math.floor((WorldMap.LatTop - 60) / (WorldMap.LatTop - WorldMap.LatBottom) * sim.height)
	local start = sim:index(x, y)
	assert(sim:spawn(1, start))
	local want = math.floor(LAND * 0.2)
	local q, head = table.clone(sim.players[1].tileList), 1
	while head <= #q and sim.players[1].tiles < want do
		local l, r, u, d = sim:neighbors(q[head])
		head += 1
		for _, n in { l, r, u, d } do
			if n >= 0 and sim:ownerAt(n) == Sim.NEUTRAL and sim.players[1].tiles < want then
				sim:setOwner(n, 1)
				table.insert(q, n)
			end
		end
	end
end
local big, small = sim.players[1], sim.players[2]
big.spores, small.spores = 10000, 400
big.nutrients, small.nutrients = 1000, 1000
local bigTiles, smallTiles = big.tiles, small.tiles
check("big colony is ~20% of land", math.abs(big.tiles / LAND - 0.2) < 0.01, tostring(big.tiles / LAND))

local ev = WorldEvents.new(sim, Config, LAND, 1)
local dt = Config.TickSeconds
local function run(seconds: number)
	for _ = 1, math.floor(seconds / dt + 0.5) do
		ev:tick(dt)
	end
end

-- Rain timeline
run(Config.Rain.FirstAfter - 1)
check("idle before FirstAfter", ev.rain.phase == "idle")
run(1.05)
check("warning after FirstAfter", ev.rain.phase == "warn")
check("warning announced", #ev:takeMessages() == 1)
run(Config.Rain.WarnSeconds + 0.05)
check("rain started", ev.rain.phase == "rain")
local f = sev(bigTiles / LAND)
check("big loses land", big.tiles < bigTiles and near((bigTiles - big.tiles) / bigTiles, f * Config.Rain.LandScale), string.format("%d -> %d", bigTiles, big.tiles))
check("big loses nutrients", near(big.nutrients, 1000 * (1 - f * Config.Rain.NutrientScale)))
check("small untouched", small.tiles == smallTiles and small.nutrients == 1000 and small.regrowthMul == nil)
check("big regrowth slowed", big.regrowthMul ~= nil and near(big.regrowthMul :: number, 1 - f))
run(Config.Rain.RainSeconds + 0.05)
check("rain over, soaking", ev.rain.phase == "soak")
check("big drained f of spores", math.abs(big.spores - 10000 * (1 - f)) < 1, tostring(big.spores))
check("small kept spores", small.spores == 400)
run(Config.Rain.SoakSeconds + 0.05)
check("back to idle", ev.rain.phase == "idle" and big.regrowthMul == nil)
check("next rain scheduled in range", ev.rain.left >= Config.Rain.IntervalMin - 1 and ev.rain.left <= Config.Rain.IntervalMax)

-- Hivefall
local ev2 = WorldEvents.new(sim, Config, LAND, 2)
local ok, why = ev2:canHivefall(2, false)
check("hivefall locked early", not ok and why ~= nil)
ev2.clock = Config.Hivefall.MinMatchSeconds + 1
check("hivefall unlocks", (ev2:canHivefall(2, false)))
local cfgPriv = table.clone(Config)
cfgPriv.Hivefall = table.clone(Config.Hivefall)
cfgPriv.Hivefall.PrivateOnly = true
local evP = WorldEvents.new(sim, cfgPriv, LAND, 2)
evP.clock = 1e6
check("private-only toggle", not (evP:canHivefall(2, false)) and (evP:canHivefall(2, true)))

big.spores, small.spores = 8000, 600
local b0, s0 = big.tiles, small.tiles
ev2:launchHivefall(2, "Small")
check("second hivefall blocked", not (ev2:canHivefall(1, false)))
ev2:takeMessages()
run(0) -- no-op
for _ = 1, math.floor(Config.Hivefall.WarnSeconds / dt + 0.5) + 1 do
	ev2:tick(dt, function()
		return { [1] = { x = 1, y = 1 }, [2] = { x = 2, y = 2 } }
	end)
end
check("hivefall landed", not ev2.hivefall.pending)
check("equal spore share", near(big.spores / 8000, small.spores / 600), string.format("%.3f %.3f", big.spores / 8000, small.spores / 600))
check("buyer hit too", small.spores < 600)
check("equal land share", math.abs((b0 - big.tiles) / b0 - Config.Hivefall.LandLoss) < 0.01 and math.abs((s0 - small.tiles) / s0 - Config.Hivefall.LandLoss) < 0.1, string.format("%d->%d %d->%d", b0, big.tiles, s0, small.tiles))
check("ring per colony", #ev2:takeBlasts() == 2)
check("max per match", not (ev2:canHivefall(2, false)))

-- Locked near a win
local ev3 = WorldEvents.new(sim, Config, math.floor(big.tiles / 0.65), 3)
ev3.clock = 1e6
check("locked while someone is near 80%", not (ev3:canHivefall(2, false)))

-- Peel never kills
local one = WorldEvents.peel(sim, 2, 1.0)
check("peel keeps a tile", small.tiles == 1 and one > 0)

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
