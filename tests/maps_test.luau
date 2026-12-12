-- Every map in Config.Maps loads, and continent maps (Wrap = false) wall off
-- their edge: nothing spreads, sails or spawns across it.
-- Run from the repo root: luau tests/maps_test.luau
local Config = require("../src/shared/Config")
local Sim = require("../src/shared/Sim")
local Bots = require("../src/shared/Bots")
local Match = require("../src/shared/Match")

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

local mods = {
	WorldMap = require("../src/shared/WorldMap"),
	MapEurope = require("../src/shared/MapEurope"),
	MapNorthAmerica = require("../src/shared/MapNorthAmerica"),
	MapSouthAmerica = require("../src/shared/MapSouthAmerica"),
	MapAfrica = require("../src/shared/MapAfrica"),
	MapAsia = require("../src/shared/MapAsia"),
	MapOceania = require("../src/shared/MapOceania"),
}

for k, entry in Config.Maps do
	local map = mods[entry.module]
	check(entry.module .. " exists", map ~= nil)
	if not map then
		continue
	end
	local sim = Sim.new(map, Config, k)
	local w, h = sim.width, sim.height
	check(entry.module .. " fits an EditableImage", w <= 1024 and h <= 1024, w .. "x" .. h)
	local land = Match.landTiles(sim)
	check(entry.module .. " has plenty of land", land > 100000, tostring(land))
	check(entry.module .. " has countries", #sim.countries >= 8, tostring(#sim.countries))
	if map.Wrap == false then
		local allVoid = true
		for y = 0, h - 1 do
			allVoid = allVoid and sim:ownerAt(y * w) == Sim.VOID
		end
		check(entry.module .. " edge column is void", allVoid)
		-- A colony on the east edge never spreads over the wrap to the west.
		local east = -1
		for y = math.floor(h / 4), h - 1 do
			local i = y * w + (w - 1)
			if sim:ownerAt(i) == Sim.NEUTRAL and sim:ownerAt(i - 1) == Sim.NEUTRAL then
				east = i
				break
			end
		end
		if east >= 0 then
			sim:addPlayer(1, "Edge")
			sim:spawn(1, east)
			sim.players[1].spores = 1e6
			for _ = 1, 100 do
				sim:attack(1, east - 6, 1)
				sim:tick()
			end
			local leaked = false
			for y = 0, h - 1 do
				for x = 0, 3 do
					leaked = leaked or sim:ownerAt(y * w + x) == 1
				end
			end
			check(entry.module .. " no spreading over the edge", not leaked and sim:ownerAt(east - w * 0) == 1)
			check(entry.module .. " void is not a raft target", not sim:raft(1, 5 * w, 0.5))
		end
	end
	local t0 = os.clock()
	local bots = Bots.new(sim, Config)
	local n = bots:spawnAll(Config.BotCount or 0)
	for _ = 1, 50 do
		bots:tick()
		sim:tick()
	end
	print(string.format("%s: %dx%d, %d land, %d countries, %d bots, 50 ticks %.0f ms", entry.module, w, h, land, #sim.countries, n, (os.clock() - t0) * 1000))
	check(entry.module .. " bots spawn", n >= math.min(8, #sim.countries))
end

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
