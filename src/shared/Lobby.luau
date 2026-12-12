--!strict
-- Sporefall main menu and matchmaking rules (phase 7).
--
-- Pure Luau with no Roblox APIs (like Sim and Match), so tests/lobby_test.luau
-- runs it in the luau CLI. The Roblox side (remotes, MemoryStore queue,
-- reserved servers, teleports) lives in src/server/MenuServer.luau.
--
--   * single player settings: clamp the menu sliders to Config.Lobby limits
--   * parties: invite / accept / leave / kick inside one server
--   * matchmaking: pack queued parties into matches of Config.Lobby.Slots
--     players, oldest first; a match that is not full after FillSeconds
--     starts anyway and bots take the empty slots
--   * stand-in names for those bots

local Lobby = {}

----------------------------------------------------------------------------
-- Settings

export type Settings = {
	mode: string, -- "solo" (vs bots, your party may come along) or "multi" (matchmade)
	difficulty: number, -- index into Config.BotDifficultyOrder
	wild: number, -- wild colonies (one per country)
	rivals: number, -- stand-in bot rivals that play like extra players
	speed: number, -- one of Config.SpeedOptions
	slots: number, -- player slots in the match (humans + stand-ins)
	humans: number, -- humans expected (matchmaking found this many)
}

local function lobbyCfg(cfg: any): any
	return cfg.Lobby or {}
end

local function whole(v: any, lo: number, hi: number, fallback: number): number
	if type(v) ~= "number" or v ~= v or v == math.huge or v == -math.huge then
		return fallback
	end
	return math.clamp(math.floor(v + 0.5), lo, hi)
end

-- The slider ranges the menu shows: { key, min, max, step }.
function Lobby.sliders(cfg: any): { { key: string, min: number, max: number, step: number } }
	local L = lobbyCfg(cfg)
	local order = cfg.BotDifficultyOrder or { "Easy", "Normal", "Hard", "Brutal" }
	return {
		{ key = "difficulty", min = 1, max = #order, step = 1 },
		{ key = "wild", min = 0, max = cfg.BotCount or 40, step = L.WildStep or 5 },
		{ key = "rivals", min = 0, max = L.MaxRivals or 12, step = 1 },
		{ key = "speed", min = 1, max = #(cfg.SpeedOptions or { 1 }), step = 1 }, -- index into SpeedOptions
	}
end

-- Turn whatever a client sent into safe settings. `raw.speed` is an index into
-- Config.SpeedOptions (the slider position); the result holds the multiplier.
function Lobby.cleanSolo(raw: any, cfg: any): Settings
	local L = lobbyCfg(cfg)
	raw = if type(raw) == "table" then raw else {}
	local order = cfg.BotDifficultyOrder or { "Easy", "Normal", "Hard", "Brutal" }
	local speeds = cfg.SpeedOptions or { 1 }
	local def = L.SoloDefaults or {}
	local speedIndex = whole(raw.speed, 1, #speeds, def.speed or 1)
	local rivals = whole(raw.rivals, 0, L.MaxRivals or 12, def.rivals or 3)
	return {
		mode = "solo",
		difficulty = whole(raw.difficulty, 1, #order, def.difficulty or cfg.BotDefaultDifficulty or 2),
		wild = whole(raw.wild, 0, cfg.BotCount or 40, def.wild or cfg.BotCount or 40),
		rivals = rivals,
		speed = speeds[speedIndex] or 1,
		slots = 0, -- solo: rivals are counted on their own
		humans = 1,
	}
end

-- The fixed settings of a matchmade match with `humans` players found.
function Lobby.multiSettings(humans: number, cfg: any): Settings
	local L = lobbyCfg(cfg)
	local slots = L.Slots or 8
	return {
		mode = "multi",
		difficulty = L.MultiDifficulty or cfg.BotDefaultDifficulty or 2,
		wild = L.MultiWild or cfg.BotCount or 40,
		rivals = 0,
		speed = 1,
		slots = slots,
		humans = math.clamp(humans, 0, slots),
	}
end

-- Settings that came back from a MemoryStore entry or teleport data: trust
-- nothing, clamp everything.
function Lobby.cleanAny(raw: any, cfg: any): Settings?
	if type(raw) ~= "table" then
		return nil
	end
	if raw.mode == "multi" then
		return Lobby.multiSettings(whole(raw.humans, 0, 1000, 0), cfg)
	elseif raw.mode == "solo" then
		local speeds = cfg.SpeedOptions or { 1 }
		local s = Lobby.cleanSolo(raw, cfg)
		-- solo entries store the multiplier, not the slider index
		s.speed = if table.find(speeds, raw.speed) then raw.speed else 1
		s.humans = whole(raw.humans, 1, 100, 1)
		return s
	end
	return nil
end

-- How many stand-in bots join when the match starts with `humansPresent`
-- humans: the empty player slots (multi) or the rivals slider (solo).
function Lobby.standInCount(s: Settings, humansPresent: number): number
	if s.mode == "multi" then
		return math.max(0, s.slots - humansPresent)
	end
	return s.rivals
end

----------------------------------------------------------------------------
-- Stand-in names (original, fungal; never real usernames)

local FIRST = {
	"Moss", "Puff", "Gill", "Spore", "Myco", "Rot", "Lichen", "Truffle", "Ink",
	"Morel", "Mould", "Cap", "Stalk", "Root", "Fungo", "Bloom", "Damp", "Murk",
}
local LAST = {
	"wick", "cap", "ling", "fang", "beard", "lord", "muncher", "spitter", "veil",
	"shade", "creep", "burst", "knot", "drift", "gobbler", "sprout",
}

-- `n` distinct stand-in names, none in `taken`. `rand` returns [0, 1).
-- Each ends in " [BOT]" so nobody mistakes them for people.
function Lobby.standInNames(n: number, rand: () -> number, taken: { [string]: boolean }?): { string }
	local used: { [string]: boolean } = table.clone(taken or {})
	local out = {}
	local tries = 0
	while #out < n and tries < n * 50 + 100 do
		tries += 1
		local a = FIRST[math.floor(rand() * #FIRST) + 1]
		local b = LAST[math.floor(rand() * #LAST) + 1]
		local name = a .. b .. " [BOT]"
		if tries > n * 25 then
			name = a .. b .. " " .. tostring(#out + 1) .. " [BOT]"
		end
		if not used[name] then
			used[name] = true
			table.insert(out, name)
		end
	end
	return out
end

----------------------------------------------------------------------------
-- Parties (inside one server). Members are user ids; the first is the leader.

export type Parties = {
	of: { [number]: number }, -- userId -> leader userId
	members: { [number]: { number } }, -- leader -> members (leader first)
	invites: { [number]: { [number]: number } }, -- invited userId -> { leader -> expires at }
	maxSize: number,
	inviteSeconds: number,
}

function Lobby.newParties(cfg: any): Parties
	local L = lobbyCfg(cfg)
	return {
		of = {},
		members = {},
		invites = {},
		maxSize = L.MaxPartySize or 4,
		inviteSeconds = L.InviteSeconds or 60,
	}
end

-- The party a user is in (a lone user is a party of one). Returns the leader
-- and the member list (a fresh table).
function Lobby.partyOf(p: Parties, user: number): (number, { number })
	local leader = p.of[user]
	if leader and p.members[leader] then
		return leader, table.clone(p.members[leader])
	end
	return user, { user }
end

-- `from` invites `to`. Any member may invite while there is room.
-- Returns ok, reason.
function Lobby.invite(p: Parties, from: number, to: number, now: number): (boolean, string?)
	if from == to then
		return false, "You can't invite yourself"
	end
	local leader, members = Lobby.partyOf(p, from)
	if table.find(members, to) then
		return false, "Already in your party"
	end
	if #members >= p.maxSize then
		return false, "Your party is full"
	end
	p.invites[to] = p.invites[to] or {}
	p.invites[to][leader] = now + p.inviteSeconds
	return true, nil
end

-- Remove `user` from their party (the next member leads if the leader leaves;
-- a party of one dissolves).
function Lobby.leave(p: Parties, user: number)
	local leader = p.of[user]
	if not leader then
		return
	end
	p.of[user] = nil
	local list = p.members[leader]
	if not list then
		return
	end
	local k = table.find(list, user)
	if k then
		table.remove(list, k)
	end
	p.members[leader] = nil
	-- open invites from the old leader now come from whoever is left
	if leader == user and list[1] then
		for _, inv in p.invites do
			if inv[leader] then
				inv[list[1]] = inv[leader]
				inv[leader] = nil
			end
		end
	end
	if #list <= 1 then
		for _, u in list do
			p.of[u] = nil
		end
		return
	end
	local newLeader = list[1]
	p.members[newLeader] = list
	for _, u in list do
		p.of[u] = newLeader
	end
end

-- `to` accepts the invite of the party led by `leader` (leaving their own).
function Lobby.accept(p: Parties, to: number, leader: number, now: number): (boolean, string?)
	local inv = p.invites[to]
	local expires = inv and inv[leader]
	if not expires or expires < now then
		if inv then
			inv[leader] = nil
		end
		return false, "That invite ran out"
	end
	inv[leader] = nil
	-- the inviting party may have changed leader or size since
	local lead, members = Lobby.partyOf(p, leader)
	if #members >= p.maxSize then
		return false, "That party is full"
	end
	if table.find(members, to) then
		return true, nil
	end
	Lobby.leave(p, to)
	-- `leave` above may have dissolved nothing of theirs; re-read the target party
	lead, members = Lobby.partyOf(p, lead)
	if not p.members[lead] then
		p.members[lead] = { lead }
		p.of[lead] = lead
	end
	table.insert(p.members[lead], to)
	p.of[to] = lead
	return true, nil
end

-- The leader removes a member.
function Lobby.kick(p: Parties, leader: number, user: number): boolean
	if p.of[leader] ~= leader or p.of[user] ~= leader or user == leader then
		return false
	end
	Lobby.leave(p, user)
	return true
end

-- Drop a user who left the server: their party and every invite to them.
function Lobby.forget(p: Parties, user: number)
	Lobby.leave(p, user)
	p.invites[user] = nil
	for _, inv in p.invites do
		inv[user] = nil
	end
end

-- Open invites to `user` that have not run out: { leader }.
function Lobby.invitesFor(p: Parties, user: number, now: number): { number }
	local out = {}
	local mine: { [number]: number } = p.invites[user] or {}
	for leader, expires in mine do
		if expires >= now then
			table.insert(out, leader)
		end
	end
	table.sort(out)
	return out
end

----------------------------------------------------------------------------
-- Matchmaking

export type Entry = {
	key: string, -- unique per queued party
	size: number, -- humans in the party
	at: number, -- when it joined the queue (seconds)
}

export type Group = { entries: { Entry }, humans: number, full: boolean }

-- Pack queued parties into matches, oldest first. A group starts when it is
-- full (Slots humans) or once its oldest party has waited FillSeconds (bots
-- take the empty slots then). Parties bigger than a match are split off as
-- their own group. The oldest group that may not start yet blocks the rest
-- (first come, first served), except that full groups behind it still start.
-- Returns the groups to start and the entries left waiting.
function Lobby.formMatches(entries: { Entry }, now: number, cfg: any): ({ Group }, { Entry })
	local L = lobbyCfg(cfg)
	local slots = L.Slots or 8
	local fill = L.FillSeconds or 45
	local minHumans = L.MinHumans or 1
	local list = table.clone(entries)
	table.sort(list, function(a: Entry, b: Entry): boolean
		if a.at ~= b.at then
			return a.at < b.at
		end
		return a.key < b.key
	end)
	local used: { [string]: boolean } = {}
	local out: { Group } = {}
	local blocked = false
	for k, first in list do
		if used[first.key] then
			continue
		end
		local group = { first }
		local humans = math.min(first.size, slots)
		for j = k + 1, #list do
			local e = list[j]
			if not used[e.key] and humans + e.size <= slots then
				table.insert(group, e)
				humans += e.size
				if humans >= slots then
					break
				end
			end
		end
		local full = humans >= slots
		local timedOut = now - first.at >= fill and humans >= minHumans
		if full or (timedOut and not blocked) then
			for _, e in group do
				used[e.key] = true
			end
			table.insert(out, { entries = group, humans = humans, full = full :: boolean } :: Group)
		elseif not blocked then
			blocked = true -- this group waits; later parties may still fill it
		end
	end
	local rest = {}
	for _, e in list do
		if not used[e.key] then
			table.insert(rest, e)
		end
	end
	return out, rest
end

-- What the searching player sees: humans found so far for the group their
-- party would join, and seconds until bots fill it.
function Lobby.queueStatus(entries: { Entry }, key: string, now: number, cfg: any): (number, number)
	local L = lobbyCfg(cfg)
	local slots = L.Slots or 8
	local fill = L.FillSeconds or 45
	local list = table.clone(entries)
	table.sort(list, function(a: Entry, b: Entry): boolean
		if a.at ~= b.at then
			return a.at < b.at
		end
		return a.key < b.key
	end)
	-- walk the same packing as formMatches (without timeouts)
	local used: { [string]: boolean } = {}
	for k, first in list do
		if used[first.key] then
			continue
		end
		local group = { first }
		local humans = math.min(first.size, slots)
		used[first.key] = true
		for j = k + 1, #list do
			local e = list[j]
			if not used[e.key] and humans + e.size <= slots then
				table.insert(group, e)
				used[e.key] = true
				humans += e.size
			end
		end
		for _, e in group do
			if e.key == key then
				return humans, math.max(0, fill - (now - first.at))
			end
		end
	end
	return 0, fill
end

return Lobby
