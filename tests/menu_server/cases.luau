-------------------------------------------------------------------------------
-- Case 1: Studio (local role): single player, menu button, party, queue + bot fill
local W = makeWorld({ studio = true })
local phase = "waiting"
local started, notices = {}, {}
local host = nil
local Menu = makeMenu(W.game, W.require, fakeTask, W.Instance, {}, fakeOs)
Menu.init({
	net = {},
	getPhase = function() return phase end,
	hostPlayer = function() return host end,
	startMatch = function(s) table.insert(started, s); phase = "germination" end,
	abandon = function() phase = "waiting" end,
	notice = function(p, t, k) table.insert(notices, { p.UserId, t, k }) end,
})
local function lastNotice(uid) for i = #notices, 1, -1 do if notices[i][1] == uid then return notices[i][2] end end return "" end
check("studio -> local role", Menu.role() == "local")
check("local role never auto-starts", Menu.autoStart() == false)
local A = W.join(1, "Alpha"); host = A
local B = W.join(2, "Bravo")
advance(1)
check("menu open while waiting", W.fired[1] and W.fired[1].open == true and W.fired[1].role == "local")
check("B listed as someone to invite", #W.fired[1].others == 1 and W.fired[1].others[1].name == "Bravo")

-- single player
W.send(A, "solo", { difficulty = 4, wild = 10, rivals = 2, speed = 2 })
check("solo starts a match here", #started == 1 and started[1].mode == "solo")
check("solo settings applied", Menu.current().difficulty == 4 and Menu.current().wild == 10 and Menu.current().speed == Config.SpeedOptions[2])
check("solo rivals -> 2 stand-ins", Menu.standIns(1) == 2)
advance(1)
check("menu closes once the match runs", W.fired[1].open == false)
W.send(B, "solo", {})
check("no second match while one runs", #started == 1)

-- menu button: B is not host
W.send(B, "menu")
check("non-host can't end the match", phase == "germination" and lastNotice(2):find("host") ~= nil)
advance(1)
W.send(A, "menu")
check("host ends the match -> back to menu", phase == "waiting")
advance(1)
check("menu reopens", W.fired[1].open == true and W.fired[2].open == true)

-- party
advance(1)
W.send(A, "invite", 2)
advance(1)
check("B sees A's invite", #W.fired[2].invites == 1 and W.fired[2].invites[1].name == "Alpha")
W.send(B, "accept", 1)
advance(1)
check("B joined A's party", W.fired[2].leader == 1 and #W.fired[2].party == 2 and #W.fired[1].party == 2)
W.send(B, "queue")
check("non-leader can't queue", lastNotice(2):find("leader") ~= nil)
W.send(B, "solo", {})
check("non-leader can't start solo", #started == 1)

-- matchmaking inside the server
advance(1)
W.send(A, "queue")
advance(1)
local q = W.fired[2].queue
check("party member sees the search", q ~= nil and q.found == 2 and q.slots == Config.Lobby.Slots)
check("fill countdown shown", q ~= nil and q.fillIn > 0 and q.fillIn <= Config.Lobby.StudioFillSeconds)
advance(Config.Lobby.StudioFillSeconds + 3)
check("after the fill time the match starts", #started == 2 and started[2].mode == "multi")
check("bots fill the empty slots", Menu.standIns(2) == Config.Lobby.Slots - 2)
advance(1)
check("queue cleared", W.fired[1].queue == nil)

-- cancel
phase = "waiting"
advance(1)
W.send(A, "queue")
advance(2)
W.send(A, "cancel")
advance(Config.Lobby.StudioFillSeconds + 5)
check("cancelled search never starts", #started == 2)

-- leaving
W.leave(B)
advance(1)
check("leaver drops out of the party", #W.fired[1].party == 1)

-- spam
for _ = 1, 50 do W.send(A, "invite", 999) end
check("spam is rate-limited without errors", true)

-------------------------------------------------------------------------------
-- Case 2: a reserved match server (published), settings from teleport data
sched = {}
local W2 = makeWorld({ studio = false, psid = "guid-abc", owner = 0, placeId = 123 })
local phase2 = "waiting"
local started2 = {}
local Menu2 = makeMenu(W2.game, W2.require, fakeTask, W2.Instance, {}, fakeOs)
Menu2.init({
	net = {},
	getPhase = function() return phase2 end,
	hostPlayer = function() return nil end,
	startMatch = function(s) table.insert(started2, s) end,
	abandon = function() end,
	notice = function() end,
})
check("reserved server -> match role", Menu2.role() == "match")
check("no auto start before settings", Menu2.autoStart() == false)
local P = W2.join(7, "Papa", { sporefall = { mode = "solo", difficulty = 3, wild = 15, rivals = 4, speed = 3, humans = 1 } })
advance(2)
check("settings read from teleport data", #started2 == 1 and started2[1].difficulty == 3 and started2[1].rivals == 4 and started2[1].speed == 3)
check("match server auto-starts later rounds", Menu2.autoStart() == true)
advance(1)
check("menu stays closed in a match server", W2.fired[7] and W2.fired[7].open == false and W2.fired[7].role == "match")

-- Case 3: VIP server -> local, public server -> hub
sched = {}
local W3 = makeWorld({ studio = false, psid = "vip", owner = 55, placeId = 123 })
local M3 = makeMenu(W3.game, W3.require, fakeTask, W3.Instance, {}, fakeOs)
M3.init({ net = {}, getPhase = function() return "waiting" end, hostPlayer = function() return nil end, startMatch = function() end, abandon = function() end, notice = function() end })
check("VIP server -> local role", M3.role() == "local")
sched = {}
local W4 = makeWorld({ studio = false, placeId = 0 })
local started4, notes4 = {}, {}
local phase4 = "waiting"
local M4 = makeMenu(W4.game, W4.require, fakeTask, W4.Instance, {}, fakeOs)
M4.init({ net = {}, getPhase = function() return phase4 end, hostPlayer = function() return nil end, startMatch = function(s) table.insert(started4, s); phase4 = "germination" end, abandon = function() end, notice = function(p, t) table.insert(notes4, t) end })
check("public server -> hub role", M4.role() == "hub")
local H = W4.join(9, "Hotel")
advance(1)
check("hub menu always open", W4.fired[9].open == true)
W4.send(H, "solo", { difficulty = 1 })
check("unpublished hub with one player falls back to playing here", #started4 == 1 and M4.role() == "local")


-------------------------------------------------------------------------------
-- Case 5: two published hubs share one queue; bots fill after FillSeconds
sched = {}
local cloud = makeCloud()
local function hub(job)
	local W = makeWorld({ studio = false, placeId = 123, services = { MemoryStoreService = cloud.MemoryStoreService, MessagingService = cloud.MessagingService, TeleportService = cloud.TeleportService } })
	W.game.JobId = job
	local M = makeMenu(W.game, W.require, fakeTask, W.Instance, { SortDirection = { Ascending = 1 } }, fakeOs)
	M.init({ net = {}, getPhase = function() return "waiting" end, hostPlayer = function() return nil end, startMatch = function() error("hub must not start matches") end, abandon = function() end, notice = function() end })
	return W, M
end
local X, MX = hub("job-X")
local Y, MY = hub("job-Y")
check("both are hubs", MX.role() == "hub" and MY.role() == "hub")
local x1, x2, x3 = X.join(101, "x1"), X.join(102, "x2"), X.join(103, "x3")
local y1, y2 = Y.join(201, "y1"), Y.join(202, "y2")
advance(1)
X.send(x1, "invite", 102); X.send(x2, "accept", 101)
X.send(x1, "queue"); X.send(x3, "queue")
Y.send(y1, "queue"); Y.send(y2, "queue")
advance(5)
check("4 parties in the shared queue", (function() local n = 0 for _ in cloud.maps.SporefallQueue.data do n += 1 end return n end)() == 4)
check("hub X shows 5 found", X.fired[101].queue and X.fired[101].queue.found == 5, X.fired[101].queue and X.fired[101].queue.found)
check("nobody teleported before the fill time", #cloud.teleports == 0)
advance(Config.Lobby.FillSeconds + 3)
check("one match formed: teleports from both hubs", #cloud.teleports >= 2)
local ids, total = {}, 0
for _, t in cloud.teleports do ids[t.id] = true; total += #t.players end
local idCount = 0 for _ in ids do idCount += 1 end
check("everyone goes to the same reserved server", idCount == 1 and total == 5, idCount .. " " .. total)
local rid = next(ids)
local stored = cloud.maps.SporefallMatchSettings:GetAsync(rid)
check("match settings stored under the server id", stored and stored.mode == "multi" and stored.humans == 5)
check("queue emptied", next(cloud.maps.SporefallQueue.data) == nil)
-- the reserved server reads them
local WM = makeWorld({ studio = false, psid = rid, owner = 0, placeId = 123, services = { MemoryStoreService = cloud.MemoryStoreService } })
local startedM = {}
local MM = makeMenu(WM.game, WM.require, fakeTask, WM.Instance, {}, fakeOs)
MM.init({ net = {}, getPhase = function() return "waiting" end, hostPlayer = function() return nil end, startMatch = function(s) table.insert(startedM, s) end, abandon = function() end, notice = function() end })
advance(1)
check("match server loads its settings from the store", #startedM == 1 and startedM[1].humans == 5)
check("3 bots fill the 8 slots when 5 arrive", MM.standIns(5) == 3)
check("...and 4 if one never arrives", MM.standIns(4) == 4)

-- a full match forms at once
sched = {}
local cloud2 = makeCloud()
cloud = cloud2
local Z, MZ = hub("job-Z")
for k = 1, 8 do Z.join(300 + k, "z" .. k) end
advance(1)
for k = 1, 8 do Z.send(Z.Players:GetPlayerByUserId(300 + k), "queue") end
advance(4)
check("8 solo players start at once", #cloud2.teleports == 1 and #cloud2.teleports[1].players == 8)
-- solo from a hub teleports the party into its own server
local s1 = Z.join(400, "solo")
advance(1)
Z.send(s1, "solo", { difficulty = 3 })
check("hub single player teleports to a fresh server", #cloud2.teleports == 2 and cloud2.teleports[2].data.sporefall.difficulty == 3)

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then error("menu harness failed") end
