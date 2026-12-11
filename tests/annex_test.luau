-- Annex and attack-info checks on a small synthetic all-land map.
-- Run from the repo root: luau tests/annex_test.luau
local Config = require("../src/shared/Config")
local Sim = require("../src/shared/Sim")

local passed, failed = 0, 0
local function check(name: string, ok: boolean, detail: string?)
	if ok then passed += 1; print("PASS " .. name)
	else failed += 1; print("FAIL " .. name .. (if detail then ": " .. detail else "")) end
end

local W, H = 40, 20
local map = { Width = W, Height = H, LatTop = 10, LatBottom = -10, Runs = "0," .. (W * H) }
local cfg = table.clone(Config)
cfg.SpawnRadius = 0

local sim = Sim.new(map, cfg, 1)
sim:addPlayer(1, "Ring")
sim:addPlayer(2, "Pocket")
sim:spawn(1, sim:index(1, 1))
-- Player 1 owns a ring (rows 3..12, cols 5..14 border); inside is neutral.
for y = 3, 12 do
	for x = 5, 14 do
		if y == 3 or y == 12 or x == 5 or x == 14 then
			sim:setOwner(sim:index(x, y), 1)
		end
	end
end
local before = sim.players[1].tiles
check("annex neutral pocket", sim:attack(1, sim:index(9, 7), 0.1))
check("pocket taken at once", sim.players[1].tiles == before + 8 * 8, tostring(sim.players[1].tiles - before))

-- An enemy pocket inside a second ring.
for y = 3, 12 do
	for x = 20, 29 do
		sim:setOwner(sim:index(x, y), if (y == 3 or y == 12 or x == 20 or x == 29) then 1 else 2)
	end
end
sim.players[2].spawned = true
sim.players[2].spores = 1000
local p2Before = sim.players[2].tiles
check("annex enemy pocket", sim:attack(1, sim:index(24, 7), 0.1))
check("enemy pocket fully taken", sim.players[2].tiles == p2Before - 64, sim.players[2].tiles .. " left")

-- Not surrounded: open neutral land is a normal attack, not an annex.
local t0 = sim.players[1].tiles
check("normal attack on open land", sim:attack(1, sim:index(1, 2), 0.5))
check("no instant grab of open land", sim.players[1].tiles == t0)
local info = sim:attacksOf(1)
check("attack info listed", #info == 1 and info[1].target == 0 and info[1].spores > 0 and info[1].enemy == 0)

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then error("tests failed") end
