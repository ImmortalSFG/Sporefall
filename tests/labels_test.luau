-- Headless test for Labels.luau (colony name label placement).
-- Run from the sporefall folder:  luau tests/labels_test.luau

local Config = require("../src/shared/Config")
local WorldMap = require("../src/shared/WorldMap")
local Sim = require("../src/shared/Sim")
local Bots = require("../src/shared/Bots")
local Labels = require("../src/shared/Labels")

local passed, failed = 0, 0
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

-- A minimal stand-in for Sim: just what Labels reads.
local function fakeSim(w: number, h: number)
	local s = {
		width = w,
		height = h,
		owner = buffer.create(w * h),
		players = {},
	}
	function s.ownerAt(self, i: number): number
		return buffer.readu8(self.owner, i)
	end
	return s
end

local function paint(s, id: number, x0: number, y0: number, x1: number, y1: number)
	local p = s.players[id]
	if not p then
		p = { id = id, alive = true, tiles = 0, spores = 100 + id, tileList = {} }
		s.players[id] = p
	end
	for y = y0, y1 do
		for x = x0, x1 do
			local i = y * s.width + (x % s.width)
			buffer.writeu8(s.owner, i, id)
			p.tiles += 1
			table.insert(p.tileList, i)
		end
	end
end

local function labelOf(labels, id: number)
	for _, l in labels:list() do
		if l.id == id then
			return l
		end
	end
	return nil
end

-- 1. Square colony: label at the centre, r ~ half the side.
do
	local s = fakeSim(100, 60)
	paint(s, 1, 10, 10, 30, 30) -- 21 x 21, centre tile (20, 20)
	local labels = Labels.new(s)
	labels:update()
	local l = labelOf(labels, 1)
	check("square: has label", l ~= nil)
	if l then
		check("square: label at centre", l.x == 20.5 and l.y == 20.5, string.format("%.1f, %.1f", l.x, l.y))
		check("square: r ~ half size", math.abs(l.r - 10.5) <= 1, tostring(l.r))
		check("square: spores", l.spores == 101, tostring(l.spores))
	end
	-- Spores refresh every call even when the label is not recomputed.
	s.players[1].spores = 555.7
	labels:update()
	l = labelOf(labels, 1)
	check("square: spores refreshed", l ~= nil and l.spores == 555, l and tostring(l.spores))
end

-- 2. Two regions: the label goes into the bigger one.
do
	local s = fakeSim(100, 60)
	paint(s, 2, 5, 5, 14, 14) -- 10 x 10
	paint(s, 2, 50, 20, 79, 49) -- 30 x 30
	local labels = Labels.new(s)
	labels:update()
	local l = labelOf(labels, 2)
	check(
		"two regions: label in bigger one",
		l ~= nil and l.x >= 50 and l.x < 80 and l.y >= 20 and l.y < 50,
		l and string.format("%.1f, %.1f", l.x, l.y)
	)
	check("two regions: r ~ 15", l ~= nil and math.abs(l.r - 15) <= 1, l and tostring(l.r))
end

-- 3. Region crossing the east-west wrap: x near the seam, not mid-map.
do
	local s = fakeSim(100, 60)
	paint(s, 3, 90, 10, 109, 29) -- x 90..99 and 0..9, centre on the seam
	local labels = Labels.new(s)
	labels:update()
	local l = labelOf(labels, 3)
	local ok = l ~= nil and (l.x >= 98 or l.x <= 2) and l.x >= 0 and l.x < 100 and math.abs(l.y - 20) <= 1
	check("wrap: label at the seam", ok, l and string.format("%.1f, %.1f", l.x, l.y))
	check("wrap: r ~ 10", l ~= nil and math.abs(l.r - 10) <= 1, l and tostring(l.r))
end

-- 4. Dead / zero-tile colonies are omitted; ring with a hole avoids the hole.
do
	local s = fakeSim(100, 60)
	paint(s, 4, 10, 10, 20, 20)
	s.players[5] = { id = 5, alive = true, tiles = 0, spores = 9, tileList = {} }
	paint(s, 6, 40, 10, 50, 20)
	s.players[6].alive = false
	local labels = Labels.new(s)
	labels:update()
	local list = labels:list()
	check("only live colonies listed", #list == 1 and list[1].id == 4, tostring(#list))
end

-- 5. Long rectangle: label in the middle of the ridge.
do
	local s = fakeSim(200, 60)
	paint(s, 7, 20, 20, 119, 29) -- 100 x 10
	local labels = Labels.new(s)
	labels:update()
	local l = labelOf(labels, 7)
	check(
		"rectangle: label mid-ridge",
		l ~= nil and math.abs(l.x - 70) <= 1.5 and math.abs(l.y - 25) <= 1,
		l and string.format("%.1f, %.1f", l.x, l.y)
	)
end

-- 6. Cost of one huge colony (40k tiles) on the full-size map.
do
	local s = fakeSim(1000, 400)
	paint(s, 8, 100, 100, 299, 299) -- 200 x 200
	local labels = Labels.new(s)
	local t0 = os.clock()
	local reps = 10
	for _ = 1, reps do
		labels.entries = {}
		labels:update()
	end
	local ms = (os.clock() - t0) / reps * 1000
	print(string.format("40k-tile colony: %.2f ms per recompute", ms))
	local l = labelOf(labels, 8)
	check("big square centred", l ~= nil and math.abs(l.x - 200) <= 0.5 and math.abs(l.y - 200) <= 0.5 and math.abs(l.r - 100) <= 1, l and string.format("%.1f, %.1f r %.1f", l.x, l.y, l.r))
end

-- 7. Real map: 40 wild colonies, labels updated about twice a second.
do
	local sim = Sim.new(WorldMap, Config, 7)
	local bots = Bots.new(sim, Config)
	local n = bots:spawnAll(40)
	local labels = Labels.new(sim)
	labels:update(math.huge) -- as the server does once after bots spawn
	check("every bot labelled at start", #labels:list() == n, string.format("%d / %d", #labels:list(), n))
	local calls, total, worst, maxWork = 0, 0, 0, 0
	local everyTicks = math.max(1, TPS // 2)
	local seconds = 240
	local validSum, countSum = 0, 0
	for t = 1, seconds * TPS do
		bots:tick()
		sim:tick()
		sim:takeChanges()
		if t % everyTicks == 0 then
			local t0 = os.clock()
			labels:update()
			local _ = labels:list()
			local ms = (os.clock() - t0) * 1000
			calls += 1
			total += ms
			worst = math.max(worst, ms)
			maxWork = math.max(maxWork, labels.lastWork)
			for _, l in labels:list() do
				countSum += 1
				if sim:ownerAt(math.floor(l.y) * sim.width + math.floor(l.x)) == l.id then
					validSum += 1
				end
			end
		end
	end
	local avg = total / calls
	local largest = 0
	for _, p in sim.players do
		largest = math.max(largest, p.tiles)
	end
	print(
		string.format(
			"real map %ds: largest colony %d tiles, %d update calls, avg %.2f ms, worst %.2f ms, max work %d tiles, %.1f%% of labels on own land with default budget",
			seconds,
			largest,
			calls,
			avg,
			worst,
			maxWork,
			validSum / countSum * 100
		)
	)
	check("avg update < 5 ms", avg < 5, string.format("%.2f", avg))
	check("labels on own land (default budget) >= 95%", validSum / countSum >= 0.95)

	-- Full recompute: every alive colony has a label inside its own territory.
	labels:update(math.huge)
	local byId = {}
	for _, l in labels:list() do
		byId[l.id] = l
	end
	local alive, ok, bad = 0, 0, {}
	for id, p in sim.players do
		if p.alive and p.tiles > 0 then
			alive += 1
			local l = byId[id]
			local inside = l ~= nil
				and l.x >= 0
				and l.x < sim.width
				and sim:ownerAt(math.floor(l.y) * sim.width + math.floor(l.x)) == id
			if inside and l.spores == math.floor(p.spores) then
				ok += 1
			else
				table.insert(bad, tostring(id))
			end
		end
	end
	check("every alive colony labelled inside its territory", ok == alive and #labels:list() == alive,
		string.format("%d / %d ok, bad: %s", ok, alive, table.concat(bad, ",")))

	-- Determinism: same world, same labels.
	local again = Labels.new(sim)
	again:update(math.huge)
	local a, b = labels:list(), again:list()
	local same = #a == #b
	for k = 1, math.min(#a, #b) do
		same = same and a[k].id == b[k].id and a[k].x == b[k].x and a[k].y == b[k].y and a[k].r == b[k].r
	end
	check("deterministic", same)
end

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
