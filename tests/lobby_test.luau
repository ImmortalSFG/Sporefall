-- Headless test for phase 7: main menu settings, parties, matchmaking and
-- stand-in bots. Run from the sporefall folder:  luau tests/lobby_test.luau

local Config = require("../src/shared/Config")
local WorldMap = require("../src/shared/WorldMap")
local Sim = require("../src/shared/Sim")
local Bots = require("../src/shared/Bots")
local Lobby = require("../src/shared/Lobby")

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

local L = Config.Lobby
local cfg = table.clone(Config)
cfg.Lobby = table.clone(L)
cfg.Lobby.Slots = 8
cfg.Lobby.FillSeconds = 45

-- 1. Single player settings ---------------------------------------------------
do
	local s = Lobby.cleanSolo({ difficulty = 4, wild = 25, rivals = 5, speed = 3 }, Config)
	check("solo keeps valid sliders", s.difficulty == 4 and s.wild == 25 and s.rivals == 5 and s.mode == "solo")
	check("solo speed slider index -> multiplier", s.speed == Config.SpeedOptions[3], tostring(s.speed))
	local bad = Lobby.cleanSolo({ difficulty = 99, wild = -5, rivals = 1e9, speed = 0 / 0 }, Config)
	check("solo clamps out-of-range values", bad.difficulty == #Config.BotDifficultyOrder and bad.wild == 0 and bad.rivals == L.MaxRivals)
	check("solo NaN speed falls back", bad.speed == Config.SpeedOptions[L.SoloDefaults.speed])
	local junk = Lobby.cleanSolo("hello", Config)
	check("solo junk -> defaults", junk.difficulty == L.SoloDefaults.difficulty and junk.rivals == L.SoloDefaults.rivals)
	check("solo rivals become stand-ins", Lobby.standInCount(s, 1) == 5)
	local m = Lobby.multiSettings(3, cfg)
	check("multi: empty slots become bots", Lobby.standInCount(m, 3) == 5)
	check("multi: no-shows are filled too", Lobby.standInCount(m, 2) == 6)
	check("multi: a full match gets no stand-ins", Lobby.standInCount(Lobby.multiSettings(8, cfg), 8) == 0)
	local back = Lobby.cleanAny({ mode = "solo", difficulty = 3, wild = 10, rivals = 2, speed = 2, humans = 2 }, Config)
	check("stored solo settings round-trip", back ~= nil and back.difficulty == 3 and back.speed == 2 and back.humans == 2)
	local hacked = Lobby.cleanAny({ mode = "solo", speed = 1000 }, Config)
	check("stored settings with a bad speed are clamped", hacked ~= nil and hacked.speed == 1)
	check("unknown mode is rejected", Lobby.cleanAny({ mode = "god" }, Config) == nil)
	local sl = Lobby.sliders(Config)
	check("four sliders", #sl == 4 and sl[1].key == "difficulty" and sl[1].max == 4)
end

-- 2. Stand-in names -----------------------------------------------------------
do
	local seed = 1
	local function rand(): number
		seed = (seed * 16807) % 2147483647
		return seed / 2147483647
	end
	local names = Lobby.standInNames(12, rand, { ["Mosswick [BOT]"] = true })
	local seen, okAll = {}, true
	for _, n in names do
		if seen[n] or not n:find("%[BOT%]$") or n == "Mosswick [BOT]" then
			okAll = false
		end
		seen[n] = true
	end
	check("12 distinct stand-in names ending in [BOT]", #names == 12 and okAll)
	local many = Lobby.standInNames(400, rand)
	check("asking for more names than combos still delivers", #many == 400)
end

-- 3. Parties ------------------------------------------------------------------
do
	local p = Lobby.newParties(cfg)
	local A, B, C, D, E = 1, 2, 3, 4, 5
	check("can't invite yourself", not (Lobby.invite(p, A, A, 0)))
	check("A invites B", (Lobby.invite(p, A, B, 0)))
	check("B sees the invite", #Lobby.invitesFor(p, B, 1) == 1)
	check("B accepts", (Lobby.accept(p, B, A, 1)))
	local leader, members = Lobby.partyOf(p, B)
	check("A leads A+B", leader == A and #members == 2 and members[1] == A)
	check("invite used up", #Lobby.invitesFor(p, B, 1) == 0)
	-- a member can invite too
	Lobby.invite(p, B, C, 2)
	Lobby.accept(p, C, A, 3)
	check("member invite joins the same party", select(1, Lobby.partyOf(p, C)) == A and #select(2, Lobby.partyOf(p, A)) == 3)
	-- expired invite
	Lobby.invite(p, A, D, 10)
	check("expired invite fails", not (Lobby.accept(p, D, A, 10 + p.inviteSeconds + 1)))
	-- full party
	Lobby.invite(p, A, D, 100)
	Lobby.accept(p, D, A, 100)
	local ok, why = Lobby.invite(p, A, E, 101)
	check("party of 4 is full", not ok and why ~= nil)
	-- kick
	check("only the leader kicks", not Lobby.kick(p, B, C))
	check("leader kicks D", Lobby.kick(p, A, D) and select(1, Lobby.partyOf(p, D)) == D)
	-- leader leaves: next member leads
	Lobby.leave(p, A)
	leader, members = Lobby.partyOf(p, B)
	check("B leads after A leaves", leader == B and #members == 2 and select(1, Lobby.partyOf(p, C)) == B)
	check("A is alone", select(1, Lobby.partyOf(p, A)) == A and #select(2, Lobby.partyOf(p, A)) == 1)
	-- invites follow the new leader
	local q = Lobby.newParties(cfg)
	Lobby.invite(q, A, B, 0)
	Lobby.accept(q, B, A, 0)
	Lobby.invite(q, A, C, 0)
	Lobby.leave(q, A)
	check("an open invite still works after the leader leaves", (Lobby.accept(q, C, B, 1)) and select(1, Lobby.partyOf(q, C)) == B)
	-- last member leaving dissolves the party
	Lobby.leave(q, C)
	Lobby.leave(q, B)
	check("party of one dissolves", q.of[B] == nil and q.members[B] == nil)
	-- switching parties
	local r = Lobby.newParties(cfg)
	Lobby.invite(r, A, B, 0)
	Lobby.accept(r, B, A, 0)
	Lobby.invite(r, C, B, 0)
	Lobby.accept(r, B, C, 0)
	check("accepting another invite switches party", select(1, Lobby.partyOf(r, B)) == C and #select(2, Lobby.partyOf(r, A)) == 1)
	-- leaving the server
	Lobby.invite(r, C, D, 0)
	Lobby.forget(r, D)
	check("forget clears invites to a leaver", #Lobby.invitesFor(r, D, 0) == 0)
	Lobby.forget(r, C)
	check("forget removes the leaver from the party", select(1, Lobby.partyOf(r, B)) == B)
end

-- 4. Matchmaking --------------------------------------------------------------
do
	local function e(key: string, size: number, at: number): Lobby.Entry
		return { key = key, size = size, at = at }
	end
	-- a full match starts at once
	local groups, rest = Lobby.formMatches({ e("a", 4, 0), e("b", 2, 1), e("c", 2, 2) }, 3, cfg)
	check("8 humans start at once", #groups == 1 and groups[1].humans == 8 and groups[1].full and #rest == 0)
	-- not full, not timed out: wait
	groups, rest = Lobby.formMatches({ e("a", 3, 0), e("b", 1, 5) }, 20, cfg)
	check("4 of 8 after 20 s keep waiting", #groups == 0 and #rest == 2)
	-- not full but timed out: start, bots fill
	groups, rest = Lobby.formMatches({ e("a", 3, 0), e("b", 1, 5) }, 45, cfg)
	check("after FillSeconds the group starts anyway", #groups == 1 and groups[1].humans == 4 and not groups[1].full and #rest == 0)
	check("...and gets 4 stand-ins", Lobby.standInCount(Lobby.multiSettings(groups[1].humans, cfg), 4) == 4)
	-- a solo player who waited long enough
	groups = Lobby.formMatches({ e("solo", 1, 0) }, 60, cfg)
	check("a lone player starts with 7 bots", #groups == 1 and groups[1].humans == 1)
	-- parties are never split; packing skips one that does not fit
	groups, rest = Lobby.formMatches({ e("a", 4, 0), e("b", 3, 1), e("c", 4, 2), e("d", 1, 3) }, 5, cfg)
	check("4+3+1 fills a match, the 4-party waits", #groups == 1 and groups[1].humans == 8 and #rest == 1 and rest[1].key == "c")
	-- FIFO: a younger group does not start on a timeout ahead of the oldest
	groups = Lobby.formMatches({ e("old", 4, 0), e("big", 4, 1), e("x", 1, 2) }, 2, cfg)
	check("oldest parties pack first", #groups == 1 and groups[1].entries[1].key == "old" and groups[1].humans == 8)
	-- two full matches at once
	local many = {}
	for k = 1, 16 do
		table.insert(many, e("p" .. k, 1, k))
	end
	groups, rest = Lobby.formMatches(many, 17, cfg)
	check("16 solo players make two full matches", #groups == 2 and groups[1].humans == 8 and groups[2].humans == 8 and #rest == 0)
	-- party bigger than a match (defensive)
	groups = Lobby.formMatches({ e("huge", 10, 0) }, 1, cfg)
	check("an oversized party still gets a match", #groups == 1 and groups[1].humans == 8)
	-- status the searching player sees
	local found, fillIn = Lobby.queueStatus({ e("a", 2, 100), e("b", 3, 110) }, "b", 120, cfg)
	check("queue status: 5 found, bots in 25 s", found == 5 and fillIn == 25, found .. " " .. fillIn)
	found, fillIn = Lobby.queueStatus({}, "missing", 0, cfg)
	check("queue status for an unknown party", found == 0 and fillIn == 45)
end

-- 5. Stand-in bots on the real map -------------------------------------------
do
	local e = Sim.new(WorldMap, Config, 7)
	e:addPlayer(1, "Human")
	local bots = Bots.new(e, Config, "Normal")
	bots:spawnAll(20)
	local before = #bots.list
	local names = Lobby.standInNames(6, function()
		return e:random()
	end)
	local ids = bots:addStandIns(names)
	check("6 stand-ins added", #ids == 6 and #bots.list == before + 6)
	local okAll = true
	for k, id in ids do
		local p = e.players[id]
		local b = bots.byId[id] :: any
		if not p or not p.spawned or not p.isBot or p.name ~= names[k] or not b.standIn or b.personality == "turtle" then
			okAll = false
		end
	end
	check("stand-ins are planted bots named as asked, never turtles", okAll)
	check("stand-in ids don't clash with the human", e.players[1].name == "Human" and not table.find(ids, 1))
	local t0 = os.clock()
	for _ = 1, 600 do
		bots:tick()
		e:tick()
	end
	local grew = 0
	for _, id in ids do
		if e.players[id].tiles > 20 then
			grew += 1
		end
	end
	check("stand-ins expand over a minute of play", grew >= 4, tostring(grew))
	print(string.format("   600 ticks with 26 bots: %.1f ms/tick", (os.clock() - t0) / 600 * 1000))
end

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("lobby tests failed")
end
