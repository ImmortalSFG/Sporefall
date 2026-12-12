-- Phase 6 wild colonies: weapons, naval invasions, Sporeships, Hyphal Nodes
-- and host-picked difficulties. Run from the repo root: luau tests/bots_test.luau
local Config = require("../src/shared/Config")
local WorldMap = require("../src/shared/WorldMap")
local Sim = require("../src/shared/Sim")
local Bots = require("../src/shared/Bots")
local Fleet = require("../src/shared/Fleet")
local Hyphae = require("../src/shared/Hyphae")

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

-- 1. Difficulty table and lookups.
do
	check("four difficulties", #Config.BotDifficultyOrder == 4)
	for _, n in Config.BotDifficultyOrder do
		check("difficulty " .. n .. " defined", Config.BotDifficulties[n] ~= nil)
	end
	local e = Sim.new(WorldMap, Config, 1)
	local b = Bots.new(e, Config)
	check("default difficulty is Normal", b:difficulty() == "Normal", b:difficulty())
	b:setDifficulty(4)
	check("setDifficulty by index", b:difficulty() == "Brutal")
	b:setDifficulty("Easy")
	check("setDifficulty by name", b:difficulty() == "Easy" and b.diff.weapons == false)
	b:setDifficulty("Nonsense")
	check("unknown difficulty falls back to Easy", b:difficulty() == "Easy")
	check("only Brutal gets a regrowth bonus", (Config.BotDifficulties.Easy.regrowthBonus or 0) == 0
		and (Config.BotDifficulties.Normal.regrowthBonus or 0) == 0
		and (Config.BotDifficulties.Hard.regrowthBonus or 0) == 0
		and (Config.BotDifficulties.Brutal.regrowthBonus or 0) > 0)
end

-- 2. Long headless matches: 40 wild colonies with a fleet and hyphae.
type Result = {
	owner: string,
	launches: number,
	byKind: { [string]: number },
	builds: { [string]: number },
	ships: number,
	invasions: number,
	shots: number,
	pulses: number,
	ms: number,
	friendlyFire: number,
}

local function run(diff: string, seed: number, ticks: number): Result
	local cfg = Config
	local e = Sim.new(WorldMap, cfg, seed)
	local bots = Bots.new(e, cfg, diff)
	bots:spawnAll(40)
	local fleet = Fleet.new(e, cfg)
	local hy = Hyphae.new(e, cfg)
	bots:setFleet(fleet)
	local res: Result = {
		owner = "",
		launches = 0,
		byKind = {},
		builds = {},
		ships = 0,
		invasions = 0,
		shots = 0,
		pulses = 0,
		ms = 0,
		friendlyFire = 0,
	}
	-- Count what the bots do through the same public calls players use.
	local launch, build = e.launch, e.build
	e.launch = function(s: any, id: number, target: number, kind: string)
		local ok, why = launch(s, id, target, kind)
		if ok then
			res.launches += 1
			res.byKind[kind] = (res.byKind[kind] or 0) + 1
			local o = s:ownerAt(target)
			if o == id or s:isAllied(id, o) then
				res.friendlyFire += 1
			end
		end
		return ok, why
	end
	e.build = function(s: any, id: number, i: number, kind: string)
		local ok = build(s, id, i, kind)
		if ok then
			res.builds[kind] = (res.builds[kind] or 0) + 1
		end
		return ok
	end
	local t0 = os.clock()
	local pulseSeen = 0
	for _ = 1, ticks do
		bots:tick()
		e:tick()
		fleet:tick()
		hy:tick()
		e:takeChanges()
		e:takeAlerts()
		e:takeBlasts()
		res.shots += #fleet:takeShots()
		fleet:takeEvents()
		if hy.nextId - 1 > pulseSeen then
			pulseSeen = hy.nextId - 1
		end
	end
	res.ms = (os.clock() - t0) / ticks * 1000
	res.ships = fleet.nextId - 1
	res.pulses = pulseSeen
	for _, b in bots.list do
		res.invasions += b.invasions
	end
	res.owner = buffer.tostring(e.owner)
	return res
end

local function show(name: string, r: Result)
	local k = {}
	for kind, n in r.byKind do
		table.insert(k, kind .. "=" .. n)
	end
	table.sort(k)
	local bl = {}
	for kind, n in r.builds do
		table.insert(bl, kind .. "=" .. n)
	end
	table.sort(bl)
	print(string.format(
		"%-7s launches %d (%s), builds {%s}, ships %d, invasions %d, shots %d, pulses %d, %.2f ms/tick",
		name, r.launches, table.concat(k, " "), table.concat(bl, " "), r.ships, r.invasions, r.shots, r.pulses, r.ms
	))
end

local TICKS = 6000 -- 10 game minutes
local easy = run("Easy", 7, TICKS)
show("Easy", easy)
local normal = run("Normal", 7, TICKS)
show("Normal", normal)
local brutal = run("Brutal", 7, TICKS)
show("Brutal", brutal)

check("Easy launches no weapons", easy.launches == 0, tostring(easy.launches))
check("Easy builds no pits", (easy.builds.pit or 0) == 0)
check("Normal bots build Blight Pits", (normal.builds.pit or 0) > 0)
check("Normal bots launch weapons", normal.launches > 0, tostring(normal.launches))
check("Brutal bots build Blight Pits", (brutal.builds.pit or 0) > 0)
check("Brutal launches more than Easy", brutal.launches > easy.launches)
check("Brutal launches at least as much as Normal", brutal.launches >= normal.launches,
	string.format("%d vs %d", brutal.launches, normal.launches))
check("bots never bomb their own or allied land", normal.friendlyFire == 0 and brutal.friendlyFire == 0,
	string.format("%d / %d", normal.friendlyFire, brutal.friendlyFire))
check("bots build Sporeships", normal.ships > 0 and brutal.ships > 0,
	string.format("%d / %d", normal.ships, brutal.ships))
check("Sporeships fire", brutal.shots > 0)
check("bots launch naval invasions", normal.invasions > 0 and brutal.invasions > 0,
	string.format("%d / %d", normal.invasions, brutal.invasions))
check("bots build Hyphal Nodes", (normal.builds.node or 0) + (brutal.builds.node or 0) > 0)
check("Easy builds no Hyphal Nodes", (easy.builds.node or 0) == 0)
check("avg tick with weapons and ships < 10 ms", brutal.ms < 10, string.format("%.2f ms", brutal.ms))

-- 3. Determinism: same seed and difficulty, same world.
do
	local again = run("Brutal", 7, 3000)
	local again2 = run("Brutal", 7, 3000)
	check("same seed => same result (Brutal)", again.owner == again2.owner and again.launches == again2.launches
		and again.ships == again2.ships)
end

-- 4. Pacts and shields: an ally and a shielded colony are never bombed.
do
	local e = Sim.new(WorldMap, Config, 5)
	local bots = Bots.new(e, Config, "Brutal")
	bots:spawnAll(40)
	local bombedAlly = 0
	local launch = e.launch
	e.launch = function(s: any, id: number, target: number, kind: string)
		local o = s:ownerAt(target)
		if s:isAllied(id, o) or s:isShielded(o) then
			bombedAlly += 1
		end
		return launch(s, id, target, kind)
	end
	-- Ally everyone in pairs.
	local ids = {}
	for _, b in bots.list do
		table.insert(ids, b.id)
	end
	for k = 1, #ids - 1, 2 do
		e:requestPact(ids[k], ids[k + 1])
		e:requestPact(ids[k + 1], ids[k])
	end
	for _ = 1, 4000 do
		bots:tick()
		e:tick()
		e:takeChanges()
		e:takeAlerts()
		e:takeBlasts()
	end
	check("no launch at allies or shielded colonies", bombedAlly == 0, tostring(bombedAlly))
end

-- 5. A colony nearing the win becomes everyone's target.
do
	local cfg = table.clone(Config)
	cfg.BuildTimeScale = 0
	cfg.BotLeaderAlarmShare = 0.1 -- one continent's worth stands in for "near 80%"
	local e = Sim.new(WorldMap, cfg, 11)
	local bots = Bots.new(e, cfg, "Brutal")
	bots:spawnAll(40)
	-- Player 1 takes half the neutral land (sea-to-sea flood fill from Siberia).
	e:addPlayer(1, "Leader")
	local want = math.floor(bots.landTiles * 0.5)
	local start = -1
	for i = e.width * 60 + 700, e.width * e.height - 1 do
		if e:ownerAt(i) == 0 then
			start = i
			break
		end
	end
	assert(e:spawn(1, start))
	local q, head = table.clone(e.players[1].tileList), 1
	while head <= #q and e.players[1].tiles < want do
		local l, r, u, d = e:neighbors(q[head])
		head += 1
		for _, n in { l, r, u, d } do
			if n >= 0 and e:ownerAt(n) == 0 then
				e:setOwner(n, 1)
				table.insert(q, n)
			end
		end
	end
	e.shieldUntil[1] = nil
	-- Rich bots: everyone can afford a pit and a few blasts.
	for _, b in bots.list do
		e.players[b.id].nutrients = 60000
	end
	local atLeader, total = 0, 0
	local alarmSeen = false
	local launch = e.launch
	e.launch = function(s: any, id: number, target: number, kind: string)
		local ok, why = launch(s, id, target, kind)
		if ok then
			total += 1
			if s:ownerAt(target) == 1 then
				atLeader += 1
			end
		end
		return ok, why
	end
	for _ = 1, 600 do
		bots:tick()
		alarmSeen = alarmSeen or (bots.world.alarm and bots.world.leader == 1)
		e:tick()
		e:takeChanges()
		e:takeAlerts()
		e:takeBlasts()
	end
	print(string.format("leader at %.0f%% of land: %d of %d launches at it", e.players[1].tiles / bots.landTiles * 100, atLeader, total))
	check("leader alarm raised", alarmSeen)
	check("bots bomb the colony nearing the win", total > 0 and atLeader >= total * 0.8, string.format("%d / %d", atLeader, total))
end

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("bots tests failed")
end
