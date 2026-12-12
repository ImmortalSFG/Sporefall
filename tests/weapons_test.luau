-- Phase 4 superweapon checks. Run from the repo root: luau tests/weapons_test.luau
local Config = require("../src/shared/Config")
local WorldMap = require("../src/shared/WorldMap")
local Sim = require("../src/shared/Sim")
Config.BuildTimeScale = 0 -- build instantly here

local passed, failed = 0, 0
local function check(name: string, ok: boolean, detail: string?)
	if ok then passed += 1; print("PASS " .. name)
	else failed += 1; print("FAIL " .. name .. (if detail then ": " .. detail else "")) end
end

local function tileAt(sim, lat: number, lon: number): number
	local x = math.floor((lon + 180) / 360 * sim.width)
	local y = math.floor((WorldMap.LatTop - lat) / (WorldMap.LatTop - WorldMap.LatBottom) * sim.height)
	return sim:index(x, y)
end

local function cfgWith(over: { [string]: any })
	local c = table.clone(Config)
	for k, v in over do c[k] = v end
	return c
end

local function setup(cfg)
	local sim = Sim.new(WorldMap, cfg, 7)
	sim:addPlayer(1, "A")
	sim:addPlayer(2, "B")
	assert(sim:spawn(1, tileAt(sim, 50, 10)), "spawn A")
	assert(sim:spawn(2, tileAt(sim, 55, 40)), "spawn B")
	-- grow both for a while
	for t = 1, 400 do
		if t % 20 == 1 then
			for id = 1, 2 do
				local p = sim.players[id]
				for _, i in p.tileList or {} do
					local l, r, u, d = sim:neighbors(i)
					local done = false
					for _, n in { l, r, u, d } do
						if n >= 0 and sim:ownerAt(n) == 0 then sim:attack(id, n, 0.5); done = true; break end
					end
					if done then break end
				end
			end
		end
		sim:tick()
	end
	sim:takeChanges()
	return sim
end

local function ownTile(sim, id)
	local best = -1
	local p = sim.players[id]
	-- an own tile whose 3x3 block is all own (good build spot)
	for i = 0, sim.width * sim.height - 1 do
		if sim:ownerAt(i) == id then
			best = i
			local x, y = i % sim.width, i // sim.width
			if x > 2 and y > 2 and sim:ownerAt(i - 1) == id and sim:ownerAt(i + 1) == id then
				return i
			end
		end
	end
	return best
end

local cfg = cfgWith({ LaunchGraceSeconds = 0 })
local sim = setup(cfg)
local a, b = sim.players[1], sim.players[2]
check("both colonies grew", a.tiles > 200 and b.tiles > 200, a.tiles .. "/" .. b.tiles)

-- Launch refused without a pit
a.nutrients = 1e6
local target = ownTile(sim, 2)
local ok, why = sim:launch(1, target, "wither")
check("launch refused without pit", not ok and why == "nopit", tostring(why))

-- Build a pit and a net
local pitTile = ownTile(sim, 1)
check("build pit", sim:build(1, pitTile, "pit") == true)
local pits = 0
for _, g in a.growths do if g.kind == "pit" then pits += 1 end end
check("pit exists", pits == 1)

-- Not enough nutrients
a.nutrients = 0
ok, why = sim:launch(1, target, "wither")
check("launch refused without nutrients", not ok and why == "nutrients", tostring(why))

-- Grace period
local gsim = setup(cfgWith({ LaunchGraceSeconds = 3600 }))
gsim.players[1].nutrients = 1e6
gsim:build(1, ownTile(gsim, 1), "pit")
ok, why = gsim:launch(1, ownTile(gsim, 2), "wither")
check("launch refused in grace period", not ok and why == "grace", tostring(why))

-- Launch and blast: hit land becomes neutral wilderness
a.nutrients = 1e6
local bTilesBefore, bSporesBefore = b.tiles, b.spores
local bOwned: { [number]: boolean } = {}
for _, i in b.tileList do bOwned[i] = true end
ok, why = sim:launch(1, target, "wither")
check("launch ok", ok == true, tostring(why))
check("bomb in flight", #sim:bombsSnapshot() == 1)
sim:takeChanges()
local blasts = {}
for _ = 1, 400 do
	sim:tick()
	for _, e in sim:takeBlasts() do table.insert(blasts, e) end
	if #sim:bombsSnapshot() == 0 then break end
end
local withered, wild = 0, 0
for i = 0, sim.width * sim.height - 1 do
	local o = sim:ownerAt(i)
	if o == Sim.WITHERED then withered += 1 end
	if bOwned[i] and o == Sim.FLORA then wild += 1 end
end
check("blast event", #blasts == 1 and blasts[1].intercepted == false)
check("no withered tiles", withered == 0, tostring(withered))
check("blasted land turned into superflora", wild > 50, tostring(wild))
check("target tile is superflora", sim:ownerAt(target) == Sim.FLORA)
local delta = sim:takeChanges()
local deltaHasTarget = false
if delta then
	for o = 0, buffer.len(delta) - 5, 5 do
		if buffer.readu32(delta, o) == target and buffer.readu8(delta, o + 4) == Sim.FLORA then deltaHasTarget = true end
	end
end
check("blast emits deltas", deltaHasTarget)
check("victim lost tiles", b.tiles < bTilesBefore, bTilesBefore .. " -> " .. b.tiles)
check("victim lost spores", b.spores < bSporesBefore + 1e-6)
-- tile counts still match the grid
local count = { [1] = 0, [2] = 0 }
for i = 0, sim.width * sim.height - 1 do local o = sim:ownerAt(i); if count[o] then count[o] += 1 end end
check("tile counts match grid", count[1] == a.tiles and count[2] == b.tiles)

-- Wilderness can be retaken by normal expansion
local wt = -1
for i = 0, sim.width * sim.height - 1 do
	if bOwned[i] and sim:ownerAt(i) == Sim.FLORA then
		local l, r, u, d = sim:neighbors(i)
		for _, n in { l, r, u, d } do
			if n >= 0 and sim:ownerAt(n) == 2 then wt = i; break end
		end
		if wt >= 0 then break end
	end
end
check("found wilderness next to the victim", wt >= 0)
b.spores = math.max(b.spores, 5000)
check("victim can attack superflora", sim:attack(2, wt, 0.5))
check("superflora costs more than unclaimed land", sim:tileCostAt(wt, Sim.FLORA) > sim:tileCostAt(wt, 0))
local nut0 = b.nutrients
for _ = 1, 100 do sim:tick() end
check("superflora retaken", sim:ownerAt(wt) == 2, tostring(sim:ownerAt(wt)))
check("taking superflora pays nutrients", b.nutrients - nut0 > sim:income(b) * 100 + 1, string.format("%.1f", b.nutrients - nut0))

-- Interception with a certain net
local isim = setup(cfgWith({ LaunchGraceSeconds = 0 }))
isim.config = table.clone(isim.config)
isim.config.Growths = table.clone(isim.config.Growths)
isim.config.Growths.net = table.clone(isim.config.Growths.net)
isim.config.Growths.net.interceptChance = { 1, 1, 1 }
isim.players[1].nutrients = 1e6
isim.players[2].nutrients = 1e6
isim:build(1, ownTile(isim, 1), "pit")
local netTile = ownTile(isim, 2)
check("build net", isim:build(2, netTile, "net") == true)
isim:launch(1, netTile, "wither")
local ib = {}
for _ = 1, 400 do
	isim:tick()
	for _, e in isim:takeBlasts() do table.insert(ib, e) end
	if #isim:bombsSnapshot() == 0 then break end
end
check("net intercepts", #ib >= 1 and ib[1].intercepted == true and isim:ownerAt(netTile) == 2, #ib .. " events, net tile owner " .. isim:ownerAt(netTile))

-- Net charges: a level-2 net stops 2 missiles in a salvo, the 3rd gets
-- through; after NetRechargeTicks it is ready again.
do
	local nsim = setup(cfgWith({ LaunchGraceSeconds = 0 }))
	nsim.config = table.clone(nsim.config)
	nsim.config.Growths = table.clone(nsim.config.Growths)
	nsim.config.Growths.net = table.clone(nsim.config.Growths.net)
	nsim.config.Growths.net.interceptChance = { 1, 1, 1 }
	nsim.config.Growths.pit = table.clone(nsim.config.Growths.pit)
	nsim.players[1].nutrients = 1e7
	nsim.players[2].nutrients = 1e7
	local pit = ownTile(nsim, 1)
	for _ = 1, 3 do nsim:build(1, pit, "pit") end -- 3 launch slots
	local nt = ownTile(nsim, 2)
	nsim:build(2, nt, "net")
	nsim:build(2, nt, "net") -- level 2: 2 charges
	local function salvo(n: number): (number, number)
		for _ = 1, n do assert(nsim:launch(1, nt, "wither"), "launch") end
		local stopped, hit = 0, 0
		for _ = 1, 600 do
			nsim:tick()
			for _, e in nsim:takeBlasts() do
				if e.intercepted then stopped += 1 else hit += 1 end
			end
			if #nsim:bombsSnapshot() == 0 then break end
		end
		return stopped, hit
	end
	local s1, h1 = salvo(3)
	check("level-2 net stops 2 of 3 missiles, then must recharge", s1 == 2 and h1 == 1, s1 .. " stopped, " .. h1 .. " hit")
	nsim:setOwner(nt, 2) -- keep the net's tile (the blast may have withered it)
	if not nsim:growthAt(nt) then
		nsim:build(2, nt, "net"); nsim:build(2, nt, "net")
	end
	for _ = 1, nsim.config.NetRechargeTicks + nsim:pitReloadTicks(3) do nsim:tick() end
	nsim:takeBlasts()
	local s2 = salvo(1)
	check("recharged net stops missiles again", s2 == 1, tostring(s2))
end

-- Great Wither destroys growths; Spore Burst makes several blasts
local gsim2 = setup(cfgWith({ LaunchGraceSeconds = 0 }))
gsim2.players[1].nutrients = 1e6
gsim2.players[2].nutrients = 1e6
gsim2:build(1, ownTile(gsim2, 1), "pit")
gsim2:build(1, ownTile(gsim2, 1), "pit") -- upgrade: 2 slots
local fbTile = ownTile(gsim2, 2)
gsim2:build(2, fbTile, "fruiting")
check("great launch", (gsim2:launch(1, fbTile, "great")))
check("burst launch", (gsim2:launch(1, fbTile, "burst")))
local gb = {}
for _ = 1, 600 do
	gsim2:tick()
	for _, e in gsim2:takeBlasts() do table.insert(gb, e) end
	if #gsim2:bombsSnapshot() == 0 then break end
end
local fbLeft = 0
for _, g in gsim2.players[2].growths do if g.kind == "fruiting" then fbLeft += 1 end end
check("great wither destroys growths", fbLeft == 0)
check("spore burst makes several blasts", #gb >= 1 + (Config.Weapons.burst.count or 8), tostring(#gb))


-- Spore Burst never hits the launcher's own land or buildings
local ssim = setup(cfgWith({ LaunchGraceSeconds = 0 }))
ssim.players[1].nutrients = 1e6
local pitTile = ownTile(ssim, 1)
ssim:build(1, pitTile, "pit")
local myTiles = ssim.players[1].tiles
local target = ssim.players[1].tileList[math.floor(#ssim.players[1].tileList / 2) + 1]
check("burst on own land launches", (ssim:launch(1, target, "burst")))
for _ = 1, 600 do
	ssim:tick()
	ssim:takeBlasts()
	if #ssim:bombsSnapshot() == 0 then break end
end
check("burst spared own land", ssim.players[1].tiles >= myTiles, myTiles .. " -> " .. ssim.players[1].tiles)
check("burst spared own pit", ssim:growthAt(pitTile) ~= nil)

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then error("tests failed") end
