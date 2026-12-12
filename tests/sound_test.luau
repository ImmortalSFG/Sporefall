-- Headless test for the phase 6 sound helpers (src/shared/SoundLogic.luau)
-- and the Config.Sounds table. Run from the sporefall folder:  luau tests/sound_test.luau

local Config = require("../src/shared/Config")
local SoundLogic = require("../src/shared/SoundLogic")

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
	return math.abs(a - b) < 1e-6
end

-- Throttle
do
	local t = SoundLogic.newThrottle()
	check("throttle first play", SoundLogic.allow(t, "hover", 10, 0.1))
	check("throttle blocks inside gap", not SoundLogic.allow(t, "hover", 10.05, 0.1))
	check("throttle keys are separate", SoundLogic.allow(t, "click", 10.05, 0.1))
	check("throttle opens after gap", SoundLogic.allow(t, "hover", 10.11, 0.1))
	check("blocked try does not reset clock", not SoundLogic.allow(t, "hover", 10.15, 0.1) and SoundLogic.allow(t, "hover", 10.22, 0.1))
	local firstPlay = SoundLogic.allow(t, "x", 1, 0)
	check("zero gap always plays", firstPlay and SoundLogic.allow(t, "x", 1, 0))
end

-- Volume / pitch
check("clamp01 number", SoundLogic.clamp01(1.5, 0.3) == 1 and SoundLogic.clamp01(-1, 0.3) == 0)
check("clamp01 junk -> default", SoundLogic.clamp01("loud", 0.3) == 0.3 and SoundLogic.clamp01(0 / 0, 0.4) == 0.4)
check("stepVolume up", near(SoundLogic.stepVolume(0.7, 0.1), 0.8))
check("stepVolume clamps", SoundLogic.stepVolume(0.95, 0.1) == 1 and SoundLogic.stepVolume(0.05, -0.1) == 0)
check("stepVolume rounds float drift", near(SoundLogic.stepVolume(0.30000001, -0.1), 0.2))
check("volumeFor multiplies", near(SoundLogic.volumeFor(0.5, 0.6, false), 0.3))
check("volumeFor muted", SoundLogic.volumeFor(0.5, 1, true) == 0)
check("pitch centre", near(SoundLogic.pitchFor(1.2, 0.1, 0.5), 1.2))
check("pitch spread low", near(SoundLogic.pitchFor(1, 0.1, 0), 0.9))
check("pitch spread high", SoundLogic.pitchFor(1, 0.1, 0.999999) < 1.1 + 1e-6)
check("pitch never <= 0", SoundLogic.pitchFor(0.01, 0, 0.5) > 0)

-- newIds
do
	local fresh, seen = SoundLogic.newIds({}, { { id = 1, owner = 3 }, { id = 2, owner = 4 } })
	check("newIds all new", #fresh == 2 and seen[1] and seen[2] or false)
	local fresh2, seen2 = SoundLogic.newIds(seen, { { id = 2 }, { id = 5 } })
	check("newIds only new one", #fresh2 == 1 and fresh2[1].id == 5)
	check("newIds forgets gone ids", seen2[1] == nil and seen2[2] == true)
	local fresh3 = SoundLogic.newIds(seen2, "junk")
	check("newIds junk payload", #fresh3 == 0)
	local byTile, tiles = SoundLogic.newIds({ [40] = true }, { { tile = 40 }, { tile = 41 } }, "tile")
	check("newIds by custom key", #byTile == 1 and byTile[1].tile == 41 and tiles[40] == true)
end

-- attackSent
check("attack: new attack", SoundLogic.attackSent({}, { { target = 0, spores = 100 } }))
check("attack: spending is not a send", not SoundLogic.attackSent({ { spores = 100 } }, { { spores = 80 } }))
check("attack: reinforcing is a send", SoundLogic.attackSent({ { spores = 100 } }, { { spores = 300 } }))
check("attack: finished is not a send", not SoundLogic.attackSent({ { spores = 5 } }, {}))
check("attack: nil payload", not SoundLogic.attackSent({}, nil))

-- countdown
do
	local shown, tick = SoundLogic.countdown(nil, 12.3, 5)
	check("countdown silent above from", shown == 13 and not tick)
	shown, tick = SoundLogic.countdown(6, 4.2, 5)
	check("countdown ticks at 5", shown == 5 and tick)
	local s2, t2 = SoundLogic.countdown(5, 4.01, 5)
	check("countdown once per second", s2 == 5 and not t2)
	local s3, t3 = SoundLogic.countdown(1, 0, 5)
	check("countdown no tick at zero", s3 == 0 and not t3)
	local s4, t4 = SoundLogic.countdown(4, 4.2, 5)
	check("countdown resync up by one keeps second", s4 == 4 and not t4)
	local s5, t5 = SoundLogic.countdown(0, 30, 5)
	check("countdown new phase resets", s5 == 30 and not t5)
end

-- resultFor
check("result winner", SoundLogic.resultFor({ winner = 3 }, 3) == "win")
check("result team win", SoundLogic.resultFor({ winner = 1, winners = { 1, 3 } }, 3) == "win")
check("result lose", SoundLogic.resultFor({ winner = 1, winners = { 1 } }, 3) == "lose")
check("result none", SoundLogic.resultFor(nil, 3) == nil and SoundLogic.resultFor({ winner = 3 }, nil) == nil)

-- pactDiff
do
	local d = SoundLogic.pactDiff({ allies = { 4 }, incoming = {} }, { allies = { 4, 7 }, incoming = { 9 } })
	check("pact request + accept", d.requests == 1 and d.accepted == 1 and d.lost == 0)
	local d2 = SoundLogic.pactDiff({ allies = { 4, 7 } }, { allies = { 7 } })
	check("pact lost = betrayal", d2.lost == 1 and d2.accepted == 0)
	local d3 = SoundLogic.pactDiff(nil, nil)
	check("pact nil safe", d3.requests == 0 and d3.accepted == 0 and d3.lost == 0)
end

-- layers + Config.Sounds
do
	local one = SoundLogic.layers({ id = "a", volume = 0.2, vary = 0.1 })
	check("layers single", #one == 1 and one[1].id == "a" and one[1].volume == 0.2 and one[1].pitch == 1)
	local seq = SoundLogic.layers({ seq = { { id = "a", delay = 0.1 }, { id = "" }, { id = "b", volume = 0.9 } }, volume = 0.4 })
	check("layers seq inherits volume, drops empty ids", #seq == 2 and seq[1].volume == 0.4 and seq[1].delay == 0.1 and seq[2].volume == 0.9)
	check("layers junk", #SoundLogic.layers(nil) == 0)

	local S = (Config :: any).Sounds
	check("Config.Sounds exists", type(S) == "table")
	local needed = {
		"Hover", "Click", "AttackSend", "Capture", "CaptureBuilding", "Incoming", "Plant", "Build",
		"WeaponLaunch", "Explosion", "Intercept", "RaftLaunch", "ShipLaunch", "ShipHit",
		"PactRequest", "PactAccept", "Betrayal", "RainWarn", "HivefallWarn", "Win", "Lose", "Tick",
	}
	local missing = {}
	for _, k in needed do
		if #SoundLogic.layers(S[k]) == 0 then
			table.insert(missing, k)
		end
	end
	check("every event has a playable sound", #missing == 0, table.concat(missing, ","))
	local bad = {}
	for k, e in S do
		if type(e) == "table" then
			for _, l in SoundLogic.layers(e) do
				if not (string.match(l.id, "^rbxasset://") or string.match(l.id, "^rbxassetid://%d+$")) then
					table.insert(bad, k)
				end
			end
		end
	end
	for phase, e in S.Ambient or {} do
		if #SoundLogic.layers(e) ~= 1 then
			table.insert(bad, "Ambient." .. phase)
		end
	end
	check("all ids are asset urls", #bad == 0, table.concat(bad, ","))
	check("ambient for every phase", S.Ambient and S.Ambient.waiting and S.Ambient.germination and S.Ambient.playing and S.Ambient.ended and true or false)
end

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("sound tests failed")
end
