-- Headless test for phase 5: Symbiosis pacts, Parasites and the win rules.
-- Run from the sporefall folder:  luau tests/match_test.luau

local Config = require("../src/shared/Config")
Config.ShieldSeconds = 0 -- the spawn shield is covered by tests/extras_test.luau
local WorldMap = require("../src/shared/WorldMap")
local Sim = require("../src/shared/Sim")
local Bots = require("../src/shared/Bots")
local Match = require("../src/shared/Match")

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

local function tileAt(sim, lat: number, lon: number): number
	local x = math.floor((lon + 180) / 360 * sim.width)
	local y = math.floor((WorldMap.LatTop - lat) / (WorldMap.LatTop - WorldMap.LatBottom) * sim.height)
	return sim:index(x, y)
end

local function neutralNeighbor(sim, id: number): number
	for _, i in sim.players[id].tileList do
		local l, r, u, d = sim:neighbors(i)
		for _, n in { l, r, u, d } do
			if n >= 0 and sim:ownerAt(n) == Sim.NEUTRAL then
				return n
			end
		end
	end
	return -1
end

local function tileTouching(sim, id: number, other: number): number
	for _, i in sim.players[id].tileList do
		local l, r, u, d = sim:neighbors(i)
		for _, n in { l, r, u, d } do
			if n >= 0 and sim:ownerAt(n) == other then
				return n
			end
		end
	end
	return -1
end

-- Two colonies grown until they share a border (France and Belgium-ish, close together).
local function neighbours()
	local sim = Sim.new(WorldMap, Config, 7)
	sim:addPlayer(1, "Alice")
	sim:addPlayer(2, "Bob")
	assert(sim:spawn(1, tileAt(sim, 48.0, 2.5)))
	assert(sim:spawn(2, tileAt(sim, 48.0, 5.5)))
	for t = 1, 60 * TPS do
		if t % TPS == 1 and tileTouching(sim, 1, 2) < 0 then
			sim:attack(1, neutralNeighbor(sim, 1), 0.5)
			sim:attack(2, neutralNeighbor(sim, 2), 0.5)
		end
		sim:tick()
		sim:takeChanges()
	end
	return sim
end

-- 1. Requests and pacts
do
	local sim = neighbours()
	check("colonies touch", tileTouching(sim, 1, 2) >= 0)
	local res = sim:requestPact(1, 2)
	check("request sent", res == "sent")
	local p2 = sim:pactsOf(2)
	check("Bob sees the request", #p2.incoming == 1 and p2.incoming[1] == 1)
	check("Alice sees it as outgoing", sim:pactsOf(1).outgoing[1] == 2)
	check("not allied yet", not sim:isAllied(1, 2))

	-- Bob attacks Alice before accepting; the pact calls the attack off.
	local before = sim.players[2].spores
	check("Bob can attack before the pact", sim:attack(2, tileTouching(sim, 2, 1), 0.5))
	local sent = before - sim.players[2].spores
	res = sim:requestPact(2, 1)
	check("accepting forms the pact", res == "formed" and sim:isAllied(1, 2) and sim:isAllied(2, 1))
	local back = sim.players[2].spores
	check("attack between allies cancelled", #sim:attacksOf(2) == 0)
	check("spores came home", back >= before - 1 or back >= sim:sporeCap(sim.players[2]) - 1, string.format("%d of %d sent", back, sent))
	check("requests cleared", #sim:pactsOf(1).outgoing == 0 and #sim:pactsOf(2).incoming == 0)

	-- Allies cannot attack each other.
	local t = tileTouching(sim, 1, 2)
	check("ally attack refused", not sim:attack(1, t, 0.5))
	check("ally launch refused", select(2, sim:canLaunch(1, t, "wither")) == "ally")

	-- Breaking it: Bob becomes a Parasite; his land costs less.
	local costBefore = sim:tileCostAt(t, 2)
	check("break pact", sim:breakPact(2, 1))
	check("no longer allied", not sim:isAllied(1, 2))
	check("Bob is a Parasite", sim:isParasite(2) and not sim:isParasite(1))
	local costAfter = sim:tileCostAt(t, 2)
	check(
		"Parasite land is cheaper",
		math.abs(costAfter - costBefore * Config.ParasiteCostMul) < 1e-6,
		string.format("%.2f -> %.2f", costBefore, costAfter)
	)
	check("Parasite listed", sim:parasites()["2"] ~= nil)
	check("attack allowed again", sim:attack(1, t, 0.3))
	for _ = 1, Config.ParasiteSeconds * TPS + 1 do
		sim:tick()
	end
	check("Parasite mark wears off", not sim:isParasite(2) and sim:parasites()["2"] == nil)
end

-- 2. Requests expire; declining; dead colonies drop pacts
do
	local sim = neighbours()
	sim:requestPact(1, 2)
	for _ = 1, Config.PactRequestSeconds * TPS + 1 do
		sim:tick()
	end
	check("request expires", #sim:pactsOf(2).incoming == 0)
	check("late accept is a new request", sim:requestPact(2, 1) == "sent")
	check("decline", sim:declinePact(1, 2) and #sim:pactsOf(1).incoming == 0)
	check("self pact refused", sim:requestPact(1, 1) == nil)
	sim:requestPact(1, 2)
	sim:requestPact(2, 1)
	check("allied again", sim:isAllied(1, 2))
	sim:removePlayer(2)
	check("leaving drops the pact", not sim:isAllied(1, 2) and #sim:pactsOf(1).allies == 0)
end

-- 3. Rafts turn back from allied land
do
	local sim = Sim.new(WorldMap, Config, 3)
	sim:addPlayer(1, "Alice")
	sim:addPlayer(2, "Bob")
	assert(sim:spawn(1, tileAt(sim, 48.0, 2.5)))
	assert(sim:spawn(2, tileAt(sim, 40.7, -74.0) + 2) or sim:spawn(2, tileAt(sim, 40.0, -76.0)))
	sim:requestPact(1, 2)
	sim:requestPact(2, 1)
	check("raft at an ally refused", not sim:raft(1, sim.players[2].tileList[1], 0.5))
end

-- 4. Bots answer requests deterministically, and leave allies alone
do
	local function answers(seed: number)
		local sim = Sim.new(WorldMap, Config, seed)
		local bots = Bots.new(sim, Config)
		bots:spawnAll(20)
		sim:addPlayer(1, "Alice")
		assert(sim:spawn(1, tileAt(sim, 48.0, 2.5)))
		local out = {}
		for _, b in bots.list do
			table.insert(out, if bots:answerPact(b.id, 1) then "y" else "n")
		end
		return table.concat(out)
	end
	local a, b = answers(11), answers(11)
	check("bot answers deterministic", a == b, a .. " vs " .. b)
	check("some bots accept", string.find(a, "y") ~= nil, a)

	local sim = Sim.new(WorldMap, Config, 5)
	local bots = Bots.new(sim, Config)
	bots:spawnAll(30)
	sim:addPlayer(1, "Alice")
	assert(sim:spawn(1, tileAt(sim, 48.0, 2.5)))
	for _, b in bots.list do
		sim:requestPact(1, b.id)
		sim:requestPact(b.id, 1)
	end
	local alliedBots = 0
	for _, b in bots.list do
		if sim:isAllied(1, b.id) then
			alliedBots += 1
		end
	end
	check("allied with every bot", alliedBots == #bots.list)
	local tilesBefore = sim.players[1].tiles
	for _ = 1, 60 * TPS do
		bots:tick()
		sim:tick()
		sim:takeChanges()
	end
	check("allied bots never took Alice's land", sim.players[1].tiles >= tilesBefore, tostring(sim.players[1].tiles))
end

-- 5. Win rules: holding WinLandShare of the land is the only way to win
do
	local sim = neighbours()
	local land = Match.landTiles(sim)
	check("land tiles counted", land > 100000, tostring(land))
	check("no winner mid-game", Match.check(sim, Config, land, 10, true) == nil)
	check("no time limit", Match.check(sim, Config, land, 10 * 3600, true) == nil)
	local r = Match.check(sim, Config, math.max(sim.players[1].tiles, sim.players[2].tiles), 10, true)
	check(
		"land share wins",
		r ~= nil and r.reason == "land" and r.winner == (if sim.players[1].tiles >= sim.players[2].tiles then 1 else 2)
	)
	sim:requestPact(1, 2)
	sim:requestPact(2, 1)
	check("last two allied: no win", Match.check(sim, Config, land, 10, true) == nil)
	sim:breakPact(1, 2)
	-- Wipe Bob: Alice is the last colony, but far from 80% of the land.
	local list = sim.players[2].tileList
	while #list > 0 do
		sim:setOwner(list[#list], 1)
	end
	sim:tick()
	check("last colony standing: no win", Match.check(sim, Config, land, 10, true) == nil)
	check("eliminated colony is not alive", sim.players[2].alive == false and sim.players[2].spawned)
	local share = Config.WinLandShare or 0.8
	r = Match.check(sim, Config, math.floor(sim.players[1].tiles / share), 10, true)
	check("last colony wins only with the land share", r ~= nil and r.reason == "land" and r.winner == 1)
	local st = Match.standings(sim)
	check("standings: winner first, dead last", st[1].id == 1 and st[#st].id == 2 and not st[#st].alive)

	-- Only bots left: the match keeps going (players can respawn).
	local sim2 = Sim.new(WorldMap, Config, 9)
	local bots = Bots.new(sim2, Config)
	bots:spawnAll(5)
	sim2:addPlayer(1, "Alice")
	check("every human gone: keeps going", Match.check(sim2, Config, land, 10, true) == nil)
	check("no human ever planted: keeps going", Match.check(sim2, Config, land, 10, false) == nil)
	local summary = Match.summary(Match.standings(sim2), 3)
	check("summary keeps top 3", #summary == 3)
end

-- 6. Auto-spawn
do
	local sim = Sim.new(WorldMap, Config, 21)
	local bots = Bots.new(sim, Config)
	bots:spawnAll(40)
	sim:addPlayer(1, "Late")
	local t = Match.autoSpawnTile(sim, Config.AutoSpawnDistance)
	check("auto-spawn finds neutral land", t >= 0 and sim:ownerAt(t) == Sim.NEUTRAL)
	check("auto-spawn plants", sim:spawn(1, t))
end


-- 7. Floating count: each attack reports a front tile near where it was aimed
do
	local sim = Sim.new(WorldMap, Config, 7)
	sim:addPlayer(1, "Alice")
	assert(sim:spawn(1, tileAt(sim, 48.0, 2.5)))
	local aim = neutralNeighbor(sim, 1)
	sim:attack(1, aim, 0.5)
	local before = sim:attacksOf(1)[1]
	check("mark starts at the click", before ~= nil and before.tile == aim)
	for _ = 1, 5 do
		sim:tick()
	end
	local a = sim:attacksOf(1)[1]
	check(
		"mark rides the front",
		a ~= nil and a.tile >= 0 and sim:ownerAt(a.tile) == 1,
		if a then string.format("tile %d owner %d aim %d", a.tile, sim:ownerAt(a.tile), aim) else "no attack"
	)
end

-- 8. Moods
do
	local sim = Sim.new(WorldMap, Config, 5)
	local bots = Bots.new(sim, Config)
	bots:spawnAll(30)
	sim:addPlayer(1, "Alice")
	assert(sim:spawn(1, tileAt(sim, 48.0, 2.5)))
	local bot = bots.list[1].id
	check("mood starts neutral", bots:mood(bot, 1) == 0)
	bots:adjustMood(bot, 1, -60)
	check("hostile bot refuses a pact", not bots:answerPact(bot, 1))
	bots:adjustMood(bot, 1, 200)
	check("mood clamps at 100", bots:mood(bot, 1) == 100)
	local yes = 0
	for _ = 1, 20 do
		if bots:answerPact(bot, 1) then
			yes += 1
		end
	end
	check("friendly bot accepts", yes >= 15, tostring(yes))
	bots:onBetrayal(1, bot)
	check("betrayed bot is hostile", bots:mood(bot, 1) <= -40)
	check("others grow wary", bots:mood(bots.list[2].id, 1) < 0)
	check("moodsFor lists them", bots:moodsFor(1)[tostring(bot)] ~= nil)
	-- moods drift back toward 0 over time
	local other = bots.list[3].id
	bots:adjustMood(other, 1, -10)
	local otherBefore = bots:mood(other, 1)
	for _ = 1, 10 * TPS do
		bots:tick()
		sim:tick()
	end
	check("moods drift back", bots:mood(other, 1) > otherBefore, tostring(bots:mood(other, 1)))
	-- attacking a bot angers it
	local target = -1
	local sim2 = Sim.new(WorldMap, Config, 5)
	local bots2 = Bots.new(sim2, Config)
	bots2:spawnAll(30)
	sim2:addPlayer(1, "Alice")
	local victim = bots2.list[1]
	local vt = sim2.players[victim.id].tileList[1]
	-- plant Alice right next to the bot
	for _, i in sim2.players[victim.id].tileList do
		local l, r, u, d = sim2:neighbors(i)
		for _, n in { l, r, u, d } do
			if n >= 0 and sim2:ownerAt(n) == Sim.NEUTRAL and sim2:spawn(1, n) then
				target = i
				break
			end
		end
		if target >= 0 then
			break
		end
	end
	check("planted next to a bot", target >= 0 and vt ~= nil)
	sim2.players[1].spores = 1e6
	sim2:attack(1, target, 1.0)
	for _ = 1, 2 * TPS do
		bots2:tick()
		sim2:tick()
	end
	check("attacking a bot angers it", bots2:mood(victim.id, 1) < 0, tostring(bots2:mood(victim.id, 1)))
end


-- 9. Build times, no level cap, launching as soon as a pit is done
do
	local sim = Sim.new(WorldMap, Config, 7)
	sim:addPlayer(1, "Alice")
	sim:addPlayer(2, "Bob")
	assert(sim:spawn(1, tileAt(sim, 46.5, 2.5)))
	assert(sim:spawn(2, tileAt(sim, 52.0, 13.0)))
	sim.players[1].nutrients = 1e7
	-- home on the edge of the spawn blob, so the far edge is free for a pit
	local centre = sim.players[1].tileList[1]
	local home, hd = centre, -1
	for _, t in sim.players[1].tileList do
		local d = Sim.dist2(sim, t, centre)
		if d > hd then
			home, hd = t, d
		end
	end
	check("build starts", sim:build(1, home, "fruiting"))
	check("not built yet", sim:growthAt(home) == nil and #sim:constructionSnapshot() == 1)
	local ok, why = sim:canBuild(1, home, "fruiting")
	check("tile busy while building", not ok and why == "building", tostring(why))
	local ticks = sim:buildTicks("fruiting")
	check("build time from config", ticks == math.floor(Config.Growths.fruiting.buildSeconds / Config.TickSeconds + 0.5))
	for _ = 1, ticks do
		sim:tick()
	end
	check("built after its time", sim:growthAt(home) ~= nil and #sim:constructionSnapshot() == 0)
	for _ = 1, 6 do
		sim:build(1, home, "fruiting")
		for _ = 1, ticks do
			sim:tick()
		end
	end
	check("no level cap", (sim:growthAt(home) :: any).level == 7, tostring((sim:growthAt(home) :: any).level))
	-- a pit can launch the moment it is finished
	local pitTile, far = home, -1
	for _, t in sim.players[1].tileList do
		local d = Sim.dist2(sim, t, home)
		if d > far then
			pitTile, far = t, d
		end
	end
	check("pit build starts", sim:build(1, pitTile, "pit"))
	local target = sim.players[2].tileList[1]
	check("cannot launch before the pit is done", not sim:launch(1, target, "wither"))
	for _ = 1, sim:buildTicks("pit") do
		sim:tick()
	end
	check("launch right after the pit is done", (sim:launch(1, target, "wither")))
	-- losing the tile loses the build
	local spot = sim.players[1].tileList[math.floor(#sim.players[1].tileList / 2)]
	if sim:canBuild(1, spot, "wall") then
		sim:build(1, spot, "wall")
		sim:setOwner(spot, 0)
		sim:tick()
		check("build lost with its tile", sim:growthAt(spot) == nil and #sim:constructionSnapshot() == 0)
	end
end

-- 10. Betrayers' attacks cost more while they are Parasites
do
	local sim = neighbours()
	sim:requestPact(1, 2)
	sim:requestPact(2, 1)
	local t = tileTouching(sim, 1, 2)
	check("cannot attack an ally", not sim:attack(1, t, 0.5))
	sim:breakPact(1, 2)
	check("can attack after betraying", sim:attack(1, t, 0.5))
	-- compare the spores one tick of the betrayer's attack spends with an honest colony's
	local function spentPerTile(parasite: boolean): number
		local s2 = neighbours()
		if parasite then
			s2:requestPact(1, 2)
			s2:requestPact(2, 1)
			s2:breakPact(1, 2)
		end
		local tile = tileTouching(s2, 1, 2)
		s2.players[1].spores = 50000
		s2:attack(1, tile, 1.0)
		local before = s2.players[1].tiles
		local a0 = s2.attacks[1].spores
		s2:tick()
		local a = s2.attacks[1]
		local taken = s2.players[1].tiles - before
		return if a and taken > 0 then (a0 - a.spores) / taken else 0
	end
	local honest, betrayer = spentPerTile(false), spentPerTile(true)
	check(
		"betrayer pays more per tile",
		betrayer > honest * 1.2,
		string.format("%.1f vs %.1f", betrayer, honest)
	)
end

-- 11. Respawn after being wiped out
do
	local sim = neighbours()
	local bob = sim.players[2]
	check("respawn refused while alive", not sim:respawnPlayer(2, neutralNeighbor(sim, 1)))
	sim:requestPact(1, 2)
	sim:requestPact(2, 1)
	check("pact before wipe", sim:isAllied(1, 2))
	sim:breakPact(1, 2)
	sim:requestPact(1, 2)
	sim:requestPact(2, 1)
	-- Bob attacks Alice, then is wiped out.
	bob.spores = 500
	sim:attack(2, tileTouching(sim, 2, 1), 0.5)
	local list = bob.tileList
	while #list > 0 do
		sim:setOwner(list[#list], 1)
	end
	sim:tick()
	check("wiped colony is dead", not bob.alive and bob.tiles == 0)
	check("not spawned tile refused", not sim:respawnPlayer(2, sim.players[1].tileList[1]))
	local spot = Match.autoSpawnTile(sim, Config.AutoSpawnDistance)
	check("respawn plants", spot >= 0 and sim:respawnPlayer(2, spot))
	check("respawned colony alive with land", bob.alive and bob.spawned and bob.tiles > 0 and sim:ownerAt(spot) == 2)
	check("spores reset", bob.spores == Config.StartSpores, tostring(bob.spores))
	check("nutrients reset", bob.nutrients == (Config.StartNutrients or 0), tostring(bob.nutrients))
	check("pacts dropped", not sim:isAllied(1, 2) and #sim:pactsOf(2).allies == 0)
	check("no attacks left", #sim:attacksOf(2) == 0)
	check("no growths or construction", #bob.growths == 0 and #sim:constructionSnapshot() == 0)
	check("respawn refused once alive again", not sim:respawnPlayer(2, Match.autoSpawnTile(sim, 0)))
	for _ = 1, 3 * TPS do
		sim:tick()
	end
	check("respawned colony survives ticks", bob.alive and bob.tiles > 0)
	local count = 0
	for i = 0, sim.width * sim.height - 1 do
		if sim:ownerAt(i) == 2 then
			count += 1
		end
	end
	check("tile count matches grid after respawn", count == bob.tiles, count .. " vs " .. bob.tiles)
	check("never-planted colony cannot respawn", (function()
		sim:addPlayer(3, "Late")
		return not sim:respawnPlayer(3, Match.autoSpawnTile(sim, 0))
	end)())
end

-- 12. Wilderness: a blast leaves neutral land anyone can retake
do
	local cfg = table.clone(Config)
	cfg.BuildTimeScale = 0
	cfg.LaunchGraceSeconds = 0
	local sim = Sim.new(WorldMap, cfg, 7)
	sim:addPlayer(1, "Alice")
	sim:addPlayer(2, "Bob")
	assert(sim:spawn(1, tileAt(sim, 48.0, 2.5)))
	assert(sim:spawn(2, tileAt(sim, 48.0, 5.5)))
	for t = 1, 40 * TPS do
		if t % TPS == 1 then
			sim:attack(1, neutralNeighbor(sim, 1), 0.5)
			sim:attack(2, neutralNeighbor(sim, 2), 0.5)
		end
		sim:tick()
	end
	local alice = sim.players[1]
	alice.nutrients = 1e6
	check("wild: pit built", sim:build(1, alice.tileList[1], "pit"))
	local target = sim.players[2].tileList[math.floor(#sim.players[2].tileList / 2) + 1]
	check("wild: launch", (sim:launch(1, target, "wither")))
	for _ = 1, 400 do
		sim:tick()
		sim:takeBlasts()
		if #sim:bombsSnapshot() == 0 then
			break
		end
	end
	check("nuked tile is superflora", sim:ownerAt(target) == Sim.FLORA, tostring(sim:ownerAt(target)))
	sim.players[2].spores = 5000
	-- Bob grows back into his scar by normal expansion.
	local retaken = false
	for t = 1, 30 * TPS do
		if t % TPS == 1 then
			local n = neutralNeighbor(sim, 2)
			if n >= 0 then
				sim:attack(2, n, 0.5)
			end
		end
		sim:tick()
		if sim:ownerAt(target) ~= Sim.NEUTRAL then
			retaken = true
			break
		end
	end
	check("wilderness retaken", retaken, tostring(sim:ownerAt(target)))
end

-- 13. Thriving: the green zone pays nutrients, cheaper attacks, tougher land
do
	print("-- thriving")
	local sim = Sim.new(WorldMap, Config, 7)
	sim:addPlayer(1, "Alice")
	assert(sim:spawn(1, tileAt(sim, 48.0, 2.5)))
	local p = sim.players[1]
	local cap = sim:sporeCap(p)
	local band = Config.OptimalFill
	p.spores = cap * (band.low + band.high) / 2
	check("thriving in the band", sim:isThriving(1))
	local rich = sim:income(p)
	p.spores = cap * 0.98
	check("not thriving when too full", not sim:isThriving(1))
	local plain = sim:income(p)
	check(
		"thriving income bonus",
		math.abs(rich / plain - (1 + Config.ThriveNutrientBonus)) < 1e-6,
		string.format("%.3f vs %.3f", rich, plain)
	)
	p.spores = cap * 0.05
	check("not thriving when nearly empty", not sim:isThriving(1))
end

-- 14. Conquest bonus: taking a colony's last tile pays its nutrients plus a bonus
do
	print("-- conquest")
	local sim = neighbours()
	local a, b = sim.players[1], sim.players[2]
	b.nutrients = 300
	local peak = b.peakTiles
	check("peak tiles tracked", peak >= b.tiles and peak > 0, tostring(peak))
	local before = a.nutrients
	while #b.tileList > 0 do
		sim:setOwner(b.tileList[#b.tileList], 1)
	end
	local list = sim:takeConquests()
	local expect = math.floor(Config.ConquestBonusBase + Config.ConquestBonusPerTile * peak + 0.5)
	check("one conquest reported", #list == 1 and list[1].winner == 1 and list[1].loser == 2)
	check("bonus size", #list == 1 and list[1].bonus == expect and list[1].loot == 300)
	check("winner paid", math.abs(a.nutrients - (before + 300 + expect)) < 1e-6, string.format("%d", a.nutrients - before))
	check("conquests cleared", #sim:takeConquests() == 0)
end

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("tests failed")
end
