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
		print("PASS " .. name .. (if detail then " (" .. detail .. ")" else ""))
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
	local start = landTile(sim:index(x, y)) -- first land tile from there (the spot itself may be water)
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

----------------------------------------------------------------------------
-- Frost Season

local function cfgWith(rainOn: boolean): any
	local c = table.clone(Config)
	c.Rain = table.clone(Config.Rain)
	c.Rain.Enabled = rainOn
	return c
end
local FC = Config.Frost
check("frost enabled by default", FC.Enabled == true)

-- A fresh world with two colonies, grown by hand around two far-apart spots.
local fsim = Sim.new(WorldMap, Config, 5)
local FLAND = Match.landTiles(fsim)
fsim:addPlayer(1, "North")
fsim:addPlayer(2, "South")
local function grow(id: number, x: number, y: number, want: number)
	local start = -1
	for dx = 0, 200 do
		local i = fsim:index((x + dx) % fsim.width, y)
		if fsim:ownerAt(i) == Sim.NEUTRAL then
			start = i
			break
		end
	end
	assert(start >= 0 and fsim:spawn(id, start))
	local q, head = table.clone(fsim.players[id].tileList), 1
	while head <= #q and fsim.players[id].tiles < want do
		local l, r, u, d = fsim:neighbors(q[head])
		head += 1
		for _, n in { l, r, u, d } do
			if n >= 0 and fsim:ownerAt(n) == Sim.NEUTRAL and fsim.players[id].tiles < want then
				fsim:setOwner(n, id)
				table.insert(q, n)
			end
		end
	end
end
grow(1, 520, 90, 3000) -- Eurasia
grow(2, 300, 330, 3000) -- South America
local fdt = Config.TickSeconds
local function runEv(e: any, seconds: number)
	for _ = 1, math.floor(seconds / fdt + 0.5) do
		e:tick(fdt)
	end
end

-- Timeline and movement (rain off so it cannot delay the frost)
local fe = WorldEvents.new(fsim, cfgWith(false), FLAND, 7)
runEv(fe, FC.FirstAfter - 1)
check("frost idle before FirstAfter", fe.frost.phase == "idle")
runEv(fe, 1.05)
check("frost warning after FirstAfter", fe.frost.phase == "warn")
local fm = fe:takeMessages()
check("frost warning names the sweep", #fm == 1 and string.find(fm[1].text, "sweep") ~= nil, fm[1] and fm[1].text)
local f = fe.frost
check("band width in range", f.width >= FC.WidthMin and f.width <= FC.WidthMax, tostring(f.width))
check("duration in range", f.duration >= FC.DurationMin and f.duration <= FC.DurationMax, tostring(f.duration))
check("no frost effects during the warning", fsim.tileCostHook == nil and fsim.players[1].frostMul == nil)
runEv(fe, FC.WarnSeconds + 0.05)
check("band out after the warning", f.phase == "frost" and fsim.tileCostHook ~= nil)
local c0 = WorldEvents.frostCenter(fe)
runEv(fe, f.duration / 2)
local c1 = WorldEvents.frostCenter(fe)
check("band drifts toward its end", math.abs(c1 - f.to) < math.abs(c0 - f.to) and math.abs(c1 - (f.from + f.to) / 2) < 0.03 * math.abs(f.to - f.from), string.format("%s %.1f -> %.1f (to %.1f)", f.dir, c0, c1, f.to))
runEv(fe, f.duration / 2 + 0.2)
check("band gone after its duration", f.phase == "idle")
check("frost effects cleared", fsim.tileCostHook == nil and fsim.players[1].frostMul == nil and fsim.players[2].frostMul == nil)
check("next frost scheduled in range", f.left >= FC.IntervalMin - 1 and f.left <= FC.IntervalMax)

-- Force a known band: put it out by hand and let one tick start it.
local function forceBand(e: any, dir: string, width: number, center: number)
	local b = e.frost
	b.phase, b.left = "warn", 0.01
	b.dir, b.width, b.duration = dir, width, 50
	b.from, b.to = center, center
	e:tick(fdt)
	assert(b.phase == "frost")
end

-- Regrowth scaling
local north, south = fsim.players[1], fsim.players[2]
north.spores, south.spores = 100, 100
local base1, base2 = fsim:regrowth(north), fsim:regrowth(south)
local fr = WorldEvents.new(fsim, cfgWith(false), FLAND, 8)
forceBand(fr, "south", 2000, 230) -- covers the whole map
check("fully frozen colony regrows nothing", fsim:regrowth(north) == 0 and fsim:regrowth(south) == 0 and fr.frost.frozen[1] == 1)
-- A band through the middle of North's land only.
local ys = {}
for _, i in north.tileList do
	table.insert(ys, i // fsim.width)
end
table.sort(ys)
local midY = ys[#ys // 2 + 1]
forceBand(fr, "south", 20, midY + 0.5)
local inside = 0
for _, i in north.tileList do
	if WorldEvents.inFrost(fr, i % fsim.width, i // fsim.width) then
		inside += 1
	end
end
local share = inside / north.tiles
check("partly frozen share counted", share > 0.05 and share < 0.95 and near(fr.frost.frozen[1], share), string.format("%.3f vs %.3f", share, fr.frost.frozen[1] or -1))
check("regrowth scales by land outside the band", near(fsim:regrowth(north), base1 * (1 - share)), string.format("%.4f vs %.4f", fsim:regrowth(north), base1 * (1 - share)))
check("colony outside the band unaffected", near(fsim:regrowth(south), base2) and south.frostMul == nil)
check("state reports my frozen share", near(fr:state(1).myFrozen, share) and fr:state(2).myFrozen == 0 and fr:state(1).frost == "frost")

-- Double cost (tileCostAt and real attacks)
local function neutralNear(id: number): number
	for _, i in fsim.players[id].tileList do
		local l, r, u, d = fsim:neighbors(i)
		for _, n in { l, r, u, d } do
			if n >= 0 and fsim:ownerAt(n) == Sim.NEUTRAL then
				return n
			end
		end
	end
	return -1
end
local tn = neutralNear(1)
local tnx, tny = tn % fsim.width, tn // fsim.width
forceBand(fr, "east", 60, tnx + 0.5)
local frozenCost = fsim:tileCostAt(tn, Sim.NEUTRAL)
local hook = fsim.tileCostHook
fsim.tileCostHook = nil
local normalCost = fsim:tileCostAt(tn, Sim.NEUTRAL)
fsim.tileCostHook = hook
check("frozen tile costs double", near(frozenCost, normalCost * FC.CostMul), string.format("%.2f vs %.2f", frozenCost, normalCost))
local far = fsim:index((tnx + 500) % fsim.width, tny)
check("tile outside the band costs normal", hook ~= nil and (hook :: any)(far) == 1)
check("east band wraps the date line", (function()
	forceBand(fr, "east", 60, 2)
	return WorldEvents.inFrost(fr, fsim.width - 5, 100) and not WorldEvents.inFrost(fr, 100, 100)
end)())

-- Same attack in two identical worlds, one fully frozen: about half the tiles.
local function attackTiles(frozen: boolean): number
	local s2 = Sim.new(WorldMap, Config, 11)
	s2:addPlayer(1, "A")
	local i0 = fsim.players[1].tileList[1]
	assert(s2:spawn(1, i0))
	s2.graceTicks = 0
	local e2 = WorldEvents.new(s2, cfgWith(false), FLAND, 9)
	if frozen then
		forceBand(e2, "south", 2000, 230)
	end
	local p = s2.players[1]
	p.spores = 4000
	local before = p.tiles
	local target = -1
	for _, i in p.tileList do
		local l, r, u, d = s2:neighbors(i)
		for _, n in { l, r, u, d } do
			if n >= 0 and s2:ownerAt(n) == Sim.NEUTRAL then
				target = n
			end
		end
	end
	assert(s2:attack(1, target, 0.5))
	p.spores = 0
	for _ = 1, 400 do
		p.spores = 0 -- no regrowth refills: only the attack's own spores count
		s2:tick()
		if #s2.attacks == 0 then
			break
		end
	end
	return p.tiles - before
end
local warmTiles, coldTiles = attackTiles(false), attackTiles(true)
check("attack into frost takes about half the land", coldTiles > 0 and math.abs(coldTiles / warmTiles - 0.5) < 0.12, string.format("%d warm, %d cold", warmTiles, coldTiles))

-- Never overlaps the rain, and is deterministic for a seed
local function history(seed: number, hours: number): ({ string }, boolean, number, number)
	local e = WorldEvents.new(fsim, Config, FLAND, seed)
	local log, overlap, frosts, rains = {}, false, 0, 0
	local lastF, lastR = "idle", "idle"
	for _ = 1, math.floor(hours * 3600 / 1) do
		e:tick(1)
		local fp, rp = e.frost.phase, e.rain.phase
		if fp ~= "idle" and rp ~= "idle" then
			overlap = true
		end
		if fp == "warn" and lastF == "idle" then
			frosts += 1
			table.insert(log, string.format("%d %s %d %.2f %.1f", e.clock, e.frost.dir, e.frost.width, e.frost.duration, e.frost.from))
		end
		if rp == "warn" and lastR == "idle" then
			rains += 1
		end
		lastF, lastR = fp, rp
	end
	e:takeMessages()
	return log, overlap, frosts, rains
end
local h1, ov1, nf, nr = history(42, 3)
local h2 = history(42, 3)
local h3 = history(43, 3)
check("frost never overlaps the rain", not ov1)
check("frost and rain both happen", nf >= 12 and nr >= 15, string.format("%d frosts, %d rains", nf, nr))
check("frost first ~8 min in", h1[1] ~= nil and tonumber(string.match(h1[1], "^%d+")) :: number >= FC.FirstAfter, h1[1])
check("same seed, same frosts", table.concat(h1, "|") == table.concat(h2, "|"))
check("other seed, other frosts", table.concat(h1, "|") ~= table.concat(h3, "|"))
local dirs = {}
for _, line in h1 do
	dirs[string.match(line, "^%d+ (%a+)") :: string] = true
end
check("sweeps in several directions", (dirs.east and 1 or 0) + (dirs.south and 1 or 0) + (dirs.north and 1 or 0) >= 2)
local ffix = WorldEvents.new(fsim, Config, FLAND, 42)
runEv(ffix, 1)
check("rain schedule unchanged by frost", ffix.rain.left > 0 and WorldEvents.new(fsim, Config, FLAND, 1).rain.left == Config.Rain.FirstAfter)

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
