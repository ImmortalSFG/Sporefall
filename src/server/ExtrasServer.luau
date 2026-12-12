--!strict
-- Server side of the "missing basics" and Sporeships, kept out of
-- GameServer so the main loop stays small. GameServer calls:
--   Extras.init(ctx)                  once, with the shared state accessors below
--   Extras.onAction(plr, id, kind, a, b, c) -> handled?   from Action.OnServerEvent
--   Extras.beforeTick()               in step(), after GameServer's own queue
--   Extras.afterTick()                in step(), after sim:tick()
--   Extras.flush()                    once per frame that ran ticks
--   Extras.heartbeat(alpha)           every frame (ships / pulses ~10x a second)
--   Extras.newMatch()                 after a fresh Sim was made
--   Extras.startPlaying()             when germination ends
--   Extras.teamResult(landTiles)      -> Match.Result? (team mode win), once a second
--   Extras.playerLeft(id)
--
-- Remotes (in ReplicatedStorage.SporefallNet):
--   Ships  (all, <= 10/s while any ship exists, then one {}): { {id, owner, kind, x, y, hp, maxHp, state} }
--   Shots  (all, per frame): { {sx, sy, tx, ty, kind} } kind "ship" | "raft" | "building" | "dock"
--   Hyphae (all): { links = { {a, b, owner} }?, pulses = { {id, owner, x, y} } }
--          links only when they changed (and on join)
--   Alert  (one player): { kind, tile, from, fromName, detail } kind "bomb" | "raft" | "ship" | "aid"
--   Emote  (all, or allies for chat): { from, emote?, chat?, target? }
--   Mode   (all, on change and once a second): { mode, modes, teams = { [tostring(id)] = team },
--          teamNames, shields = { [tostring(id)] = seconds }, shipCost, ships, maxShips (per player),
--          difficulty, difficulties (phase 6: wild colony difficulty index / names) }
--
-- Actions (Action:FireServer(kind, a, b, c)):
--   ("recall", ownerId)          ownerId -1 = every attack
--   ("aid", allyId, kind, share) kind 1 = spores, 2 = nutrients; share 0..1 (default 0.25)
--   ("emote", emoteIndex, targetId)          Config.Emotes
--   ("chat", chatIndex, targetId)            Config.QuickChat (to allies, or the target)
--   ("ship", nearTile)           grow a Sporeship at your dock nearest that tile
--   ("fleet", waterTile, shipId) send your ship there (it patrols around it)
--   ("mode", modeIndex)          host only, before play: Config.GameModes
--   ("difficulty", index)        host only, before play: Config.BotDifficultyOrder (phase 6)

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local Fleet = require(Shared:WaitForChild("Fleet"))
local Hyphae = require(Shared:WaitForChild("Hyphae"))
local Match = require(Shared:WaitForChild("Match"))

export type Context = {
	net: Folder,
	getSim: () -> any,
	getPhase: () -> string,
	playerOfId: { [number]: Player },
	idOf: { [Player]: number },
	hostPlayer: () -> Player?,
	notify: (number, string, string) -> (),
	allow: (Player) -> boolean, -- the shared action rate limit
	getBots: (() -> any)?, -- phase 6: the match's Bots (difficulty, ships)
}

local Extras = {}

local ctx: Context = nil :: any
local fleet: any = nil
local hyphae: any = nil
local queue: { any } = {}
local mode = 1 -- index into Config.GameModes (1 = free for all)
local teams: { [number]: number } = {}
local lastEmote: { [number]: number } = {}
local modeDirty = true
local difficulty = Config.BotDefaultDifficulty or 2 -- index into Config.BotDifficultyOrder (phase 6)

local remotes: { [string]: RemoteEvent } = {}
local function remote(name: string): RemoteEvent
	local r = Instance.new("RemoteEvent")
	r.Name = name
	r.Parent = ctx.net
	remotes[name] = r
	return r
end

local function sim(): any
	return ctx.getSim()
end

local function finite(v: any): boolean
	return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function whole(v: any, lo: number, hi: number): boolean
	return finite(v) and v % 1 == 0 and v >= lo and v <= hi
end

local function nameOf(id: number): string
	local p = sim().players[id]
	return if p then p.name else "?"
end

----------------------------------------------------------------------------
-- Teams

local function teamCount(): number
	return if mode <= 1 then 0 else mode
end

-- Spread the players over the teams in join order (ids are a stable order).
local function assignTeams()
	teams = {}
	local n = teamCount()
	if n > 0 then
		local ids = {}
		for id in ctx.playerOfId do
			table.insert(ids, id)
		end
		table.sort(ids)
		for k, id in ids do
			teams[id] = (k - 1) % n + 1
		end
	end
	sim():setTeams(table.clone(teams))
	modeDirty = true
end

-- A latecomer joins the smallest team.
local function ensureTeam(id: number)
	local n = teamCount()
	if n == 0 or teams[id] then
		return
	end
	local size = {}
	for t = 1, n do
		size[t] = 0
	end
	for _, t in teams do
		size[t] = (size[t] or 0) + 1
	end
	local best = 1
	for t = 2, n do
		if size[t] < size[best] then
			best = t
		end
	end
	teams[id] = best
	sim():setTeams(table.clone(teams))
	modeDirty = true
end

----------------------------------------------------------------------------
-- Phase 6: wild colony difficulty (host pick) and bot Sporeships

-- Hand the current difficulty and fleet to the match's bots.
local function applyBots()
	local bots = if ctx.getBots then ctx.getBots() else nil
	if bots then
		bots:setDifficulty(difficulty)
		bots:setFleet(fleet)
	end
end

----------------------------------------------------------------------------

function Extras.init(c: Context)
	ctx = c
	for _, name in { "Ships", "Shots", "Hyphae", "Alert", "Emote", "Mode" } do
		remote(name)
	end
	fleet = Fleet.new(sim(), Config)
	hyphae = Hyphae.new(sim(), Config)
	sim():seaComponentAt(0)
	applyBots()
end

-- A player's action. Returns true if it was one of ours (handled or refused).
local OURS = { emote = true, chat = true, mode = true, difficulty = true, recall = true, aid = true, ship = true, fleet = true }

function Extras.onAction(plr: Player, id: number, kind: any, a: any, b: any, c: any): boolean
	if type(kind) ~= "string" or not OURS[kind] then
		return false
	end
	if not ctx.allow(plr) then
		return true
	end
	if kind == "emote" or kind == "chat" then
		local list = if kind == "emote" then Config.Emotes else Config.QuickChat
		if not whole(a, 1, #list) then
			return true
		end
		local target = if whole(b, 0, 255) then b else 0
		local now = os.clock()
		if now - (lastEmote[id] or -math.huge) < (Config.EmoteCooldownSeconds or 1.5) then
			return true
		end
		lastEmote[id] = now
		local msg = { from = id, target = if target > 0 then target else nil }
		if kind == "emote" then
			msg.emote = a
			remotes.Emote:FireAllClients(msg)
		else
			msg.chat = a
			-- Quick chat goes to your allies (and the colony you named, unless
			-- it is the target of "Attack X!").
			local targeted = (Config.QuickChatTargeted or {})[a] == true
			for oid, op in ctx.playerOfId do
				local s = sim()
				if oid == id or s:isAllied(id, oid) or (target > 0 and oid == target and not targeted) then
					remotes.Emote:FireClient(op, msg)
				end
			end
		end
		return true
	end
	if kind == "mode" then
		local phase = ctx.getPhase()
		if not whole(a, 1, #(Config.GameModes or {})) then
			return true
		end
		if phase ~= "waiting" and phase ~= "germination" then
			ctx.notify(id, "The mode can only change before the match starts", "bad")
			return true
		end
		if plr ~= ctx.hostPlayer() and not RunService:IsStudio() then
			ctx.notify(id, "Only the host can change the mode", "bad")
			return true
		end
		mode = a
		assignTeams()
		for oid in ctx.playerOfId do
			ctx.notify(oid, "Mode: " .. Config.GameModes[mode], "info")
		end
		return true
	end
	if kind == "difficulty" then
		local order = Config.BotDifficultyOrder or {}
		if not whole(a, 1, #order) then
			return true
		end
		local phase = ctx.getPhase()
		if phase ~= "waiting" and phase ~= "germination" then
			ctx.notify(id, "The difficulty can only change before the match starts", "bad")
			return true
		end
		if plr ~= ctx.hostPlayer() and not RunService:IsStudio() then
			ctx.notify(id, "Only the host can change the difficulty", "bad")
			return true
		end
		difficulty = a
		applyBots()
		modeDirty = true
		for oid in ctx.playerOfId do
			ctx.notify(oid, "Wild colonies: " .. order[difficulty], "info")
		end
		return true
	end
	if kind ~= "recall" and kind ~= "aid" and kind ~= "ship" and kind ~= "fleet" then
		return false
	end
	if ctx.getPhase() ~= "playing" then
		return true
	end
	if kind == "recall" and whole(a, -1, 255) then
		table.insert(queue, { id = id, kind = kind, a = a, b = 0, c = 0 })
	elseif kind == "aid" and whole(a, 1, 255) and whole(b, 1, 2) then
		local share = if finite(c) then math.clamp(c, 0, 1) else Config.DefaultSend or 0.25
		table.insert(queue, { id = id, kind = kind, a = a, b = b, c = share })
	elseif kind == "ship" and whole(a, -1, sim().width * sim().height - 1) then
		table.insert(queue, { id = id, kind = kind, a = a, b = 0, c = 0 })
	elseif kind == "fleet" and whole(a, 0, sim().width * sim().height - 1) and whole(b, 1, 2 ^ 30) then
		table.insert(queue, { id = id, kind = kind, a = a, b = b, c = 0 })
	end
	return true
end

local SHIP_REASONS = {
	nodock = "Build a Spore Dock first",
	max = "Upgrade or build docks for more Sporeships",
	nutrients = "Not enough nutrients for a Sporeship",
	dead = "Plant your colony first",
}

function Extras.beforeTick()
	local list = queue
	queue = {}
	local s = sim()
	for _, q in list do
		if not s.players[q.id] then
			continue
		end
		if q.kind == "recall" then
			local back = s:recall(q.id, q.a)
			if back > 0 then
				ctx.notify(q.id, string.format("Recalled: %d spores came home", back), "info")
			end
		elseif q.kind == "aid" then
			local what = if q.b == 1 then "spores" else "nutrients"
			local n = s:sendAid(q.id, q.a, what, q.c)
			if n > 0 then
				ctx.notify(q.id, string.format("Sent %d %s to %s", n, what, nameOf(q.a)), "good")
			elseif not s:isAllied(q.id, q.a) then
				ctx.notify(q.id, "You can only send help to allies", "bad")
			end
		elseif q.kind == "ship" then
			local ship, why = fleet:build(q.id, q.a)
			if ship then
				ctx.notify(q.id, "Sporeship launched. Click it, then click water to move it", "good")
			else
				ctx.notify(q.id, SHIP_REASONS[why or ""] or "Can't build a Sporeship", "bad")
			end
			modeDirty = true
		elseif q.kind == "fleet" then
			if not fleet:order(q.id, q.b, q.a) then
				ctx.notify(q.id, "Your Sporeship can't sail there", "bad")
			end
		end
	end
	-- Team mode: anyone without a team (joined late) gets one.
	if teamCount() > 0 then
		for id in ctx.playerOfId do
			if not teams[id] then
				ensureTeam(id)
			end
		end
	end
end

function Extras.afterTick()
	fleet:tick()
	hyphae:tick()
end

local function alertText(a: any): (string, string)
	local who = nameOf(a.from)
	if a.kind == "bomb" then
		local def = (Config.Weapons or {})[a.detail]
		return string.format("%s INCOMING from %s!", string.upper(if def then def.name else "Weapon"), who), "bad"
	elseif a.kind == "raft" then
		return string.format("Raft with %d spores incoming from %s", tonumber(a.detail) or 0, who), "bad"
	elseif a.kind == "ship" then
		if a.detail == "steal" then
			return string.format("%s's Sporeship stole your Drift Pod", who), "bad"
		end
		return string.format("%s's Sporeship is shelling your coast", who), "bad"
	elseif a.kind == "aid" then
		local d = a.detail or {}
		return string.format("%s sent you %d %s", who, tonumber(d.amount) or 0, tostring(d.kind)), "good"
	end
	return "", "info"
end

local lastShellAlert: { [string]: number } = {}

function Extras.flush()
	local s = sim()
	for _, a in s:takeAlerts() do
		local plr = ctx.playerOfId[a.to]
		if plr then
			-- Shelling repeats every shot: warn at most every 10 s per attacker.
			if a.kind == "ship" and a.detail == "shell" then
				local key = a.to .. ":" .. a.from
				local now = os.clock()
				if now - (lastShellAlert[key] or -math.huge) < 10 then
					continue
				end
				lastShellAlert[key] = now
			end
			local text, tone = alertText(a)
			remotes.Alert:FireClient(plr, {
				kind = a.kind,
				tile = a.tile,
				from = a.from,
				fromName = nameOf(a.from),
				detail = if type(a.detail) == "table" then a.detail else tostring(a.detail),
				text = text,
				tone = tone,
			})
		end
	end
	for _, e in fleet:takeEvents() do
		ctx.notify(e.to, e.text, e.kind)
	end
	local shots = fleet:takeShots()
	if #shots > 0 then
		remotes.Shots:FireAllClients(shots)
	end
	if hyphae:takeChanged() then
		remotes.Hyphae:FireAllClients({ links = hyphae:linksSnapshot(), pulses = hyphae:pulsesSnapshot(0) })
	end
end

local lastMoveSend = -math.huge
local shipsActive, pulsesActive = false, false
local lastModeSend = -math.huge

local function sendMode()
	lastModeSend = os.clock()
	modeDirty = false
	local s = sim()
	local t = {}
	for id, team in teams do
		t[tostring(id)] = team
	end
	local base = {
		mode = mode,
		modes = Config.GameModes,
		teams = t,
		teamNames = Config.TeamNames,
		shields = s:shields(),
		difficulty = difficulty,
		difficulties = Config.BotDifficultyOrder,
	}
	for id, plr in ctx.playerOfId do
		local msg = table.clone(base)
		msg.shipCost = fleet:shipCost(id)
		msg.ships = fleet:shipsOf(id)
		msg.maxShips = fleet:maxShips(id)
		remotes.Mode:FireClient(plr, msg)
	end
end

function Extras.heartbeat(alpha: number)
	local now = os.clock()
	if modeDirty or now - lastModeSend >= 1 then
		sendMode()
	end
	if now - lastMoveSend < 0.1 then
		return
	end
	lastMoveSend = now
	if #fleet.ships > 0 then
		shipsActive = true
		remotes.Ships:FireAllClients(fleet:snapshot(alpha))
	elseif shipsActive then
		shipsActive = false
		remotes.Ships:FireAllClients({})
	end
	if #hyphae.pulses > 0 then
		pulsesActive = true
		remotes.Hyphae:FireAllClients({ pulses = hyphae:pulsesSnapshot(alpha) })
	elseif pulsesActive then
		pulsesActive = false
		remotes.Hyphae:FireAllClients({ pulses = {} })
	end
end

-- A player joined: they need the current links.
function Extras.playerJoined(plr: Player)
	remotes.Hyphae:FireClient(plr, { links = hyphae:linksSnapshot(), pulses = {} })
	modeDirty = true
end

function Extras.newMatch()
	fleet = Fleet.new(sim(), Config)
	hyphae = Hyphae.new(sim(), Config)
	queue = {}
	remotes.Ships:FireAllClients({})
	remotes.Hyphae:FireAllClients({ links = {}, pulses = {} })
	shipsActive, pulsesActive = false, false
	assignTeams()
	applyBots()
end

-- Phase 7: the main menu's single player slider (or matchmaking) sets the
-- wild colony difficulty before newMatch.
function Extras.setDifficulty(index: number)
	local order = Config.BotDifficultyOrder or {}
	if type(index) == "number" and order[index] then
		difficulty = index
		modeDirty = true
	end
end

function Extras.startPlaying()
	assignTeams()
	applyBots()
end

function Extras.teamResult(landTiles: number): any
	if teamCount() == 0 then
		return nil
	end
	return Match.teamCheck(sim(), Config, landTiles)
end

function Extras.playerLeft(id: number)
	fleet:removePlayer(id)
	hyphae:removePlayer(id)
	lastEmote[id] = nil
	if teams[id] then
		teams[id] = nil
		modeDirty = true
	end
end

return Extras
