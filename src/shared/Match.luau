--!strict
-- Sporefall match rules (phase 5): who has won, the final standings, and a
-- spawn tile for players who did not pick one during germination.
--
-- Pure Luau with no Roblox APIs (like Sim), so tests/match_test.luau runs it
-- in the luau CLI. The match flow itself (waiting -> germination -> playing
-- -> ended -> next match) lives in GameServer.

local WATER = 255
local NEUTRAL = 0

local Match = {}

export type Result = {
	winner: number, -- colony id (the biggest one when several win together)
	winners: { number }, -- every winning colony (a whole alliance can win)
	reason: string, -- "land" | "alliance" | "last" | "wiped" | "time" | "team"
	team: number?, -- the winning team (team mode)
}

export type Standing = { id: number, name: string, tiles: number, alive: boolean, bot: boolean, place: number }

-- Land tiles on the map (everything but water).
function Match.landTiles(sim: any): number
	local n = 0
	local o = sim.owner
	for i = 0, buffer.len(o) - 1 do
		if buffer.readu8(o, i) ~= WATER then
			n += 1
		end
	end
	return n
end

local function living(sim: any): { any }
	local out = {}
	for _, p in sim.players do
		if p.spawned and p.alive and p.tiles > 0 then
			table.insert(out, p)
		end
	end
	table.sort(out, function(a: any, b: any): boolean
		if a.tiles ~= b.tiles then
			return a.tiles > b.tiles
		end
		return a.id < b.id
	end)
	return out
end

-- Has the match been won? Checked once a second while playing.
-- landTiles: Match.landTiles(sim) (cached by the caller). elapsedSeconds:
-- real match time so far (for MatchMaxMinutes). anyHumanEver: a human colony
-- was planted this match (so "every human died" can end it).
function Match.check(sim: any, config: any, landTiles: number, elapsedSeconds: number, anyHumanEver: boolean): Result?
	local alive = living(sim)
	if #alive == 0 then
		return nil
	end
	local top = alive[1]

	-- 1. One colony covers WinLandShare of the world's land.
	local share = config.WinLandShare or 0.8
	if top.tiles >= share * landTiles then
		return { winner = top.id, winners = { top.id }, reason = "land" }
	end

	-- 2. Last colony alive, or every colony left is in one alliance.
	if #alive == 1 then
		return { winner = top.id, winners = { top.id }, reason = "last" }
	end
	local allAllied = true
	for a = 1, #alive do
		for b = a + 1, #alive do
			if not sim:isAllied(alive[a].id, alive[b].id) then
				allAllied = false
				break
			end
		end
		if not allAllied then
			break
		end
	end
	if allAllied then
		local ids = {}
		for _, p in alive do
			table.insert(ids, p.id)
		end
		return { winner = top.id, winners = ids, reason = "alliance" }
	end

	-- 3. Every human colony was wiped out: the biggest colony wins so a new match can start.
	if anyHumanEver then
		local humanAlive = false
		for _, p in alive do
			if not p.isBot then
				humanAlive = true
				break
			end
		end
		if not humanAlive then
			return { winner = top.id, winners = { top.id }, reason = "wiped" }
		end
	end

	-- 4. Time limit: the biggest colony wins.
	local maxMinutes = config.MatchMaxMinutes or 0
	if maxMinutes > 0 and elapsedSeconds >= maxMinutes * 60 then
		return { winner = top.id, winners = { top.id }, reason = "time" }
	end
	return nil
end

-- Team mode: has one team (sim.teams) covered WinLandShare of the land
-- together? Then the whole team wins (reason "team"). Checked before
-- Match.check, which still covers single colonies.
function Match.teamCheck(sim: any, config: any, landTiles: number): Result?
	local tiles: { [number]: number } = {}
	local members: { [number]: { any } } = {}
	for id, team in sim.teams do
		local p = sim.players[id]
		if p and p.spawned then
			tiles[team] = (tiles[team] or 0) + p.tiles
			members[team] = members[team] or {}
			table.insert(members[team], p)
		end
	end
	local share = config.WinLandShare or 0.8
	local best, bestTiles = nil, -1
	for team, n in tiles do
		if n > bestTiles or (n == bestTiles and best and team < best) then
			best, bestTiles = team, n
		end
	end
	if not best or bestTiles < share * landTiles then
		return nil
	end
	local list = members[best]
	table.sort(list, function(a: any, b: any): boolean
		if a.tiles ~= b.tiles then
			return a.tiles > b.tiles
		end
		return a.id < b.id
	end)
	local ids = {}
	for _, p in list do
		table.insert(ids, p.id)
	end
	return { winner = ids[1], winners = ids, reason = "team", team = best }
end

-- Final table: every colony that was planted, biggest first (dead ones last,
-- in id order). `place` is 1-based.
function Match.standings(sim: any): { Standing }
	local all = {}
	for _, p in sim.players do
		if p.spawned then
			table.insert(all, p)
		end
	end
	table.sort(all, function(a: any, b: any): boolean
		local aa: boolean, ba: boolean = a.alive == true and a.tiles > 0, b.alive == true and b.tiles > 0
		if aa ~= ba then
			return aa
		end
		if a.tiles ~= b.tiles then
			return a.tiles > b.tiles
		end
		return a.id < b.id
	end)
	local out: { Standing } = {}
	for k, p in all do
		out[k] = {
			id = p.id,
			name = p.name,
			tiles = p.tiles,
			alive = p.alive == true and p.tiles > 0,
			bot = p.isBot == true,
			place = k,
		}
	end
	return out
end

-- The first `n` standings plus every human colony below them (for the win screen).
function Match.summary(standings: { Standing }, n: number): { Standing }
	local out = {}
	for k, s in standings do
		if k <= n or not s.bot then
			table.insert(out, s)
		end
	end
	return out
end

-- A neutral land tile for a player who did not plant a colony in time:
-- random tries, keeping a clear radius free of any colony. Returns -1 if none.
-- Deterministic (sim:random()).
function Match.autoSpawnTile(sim: any, minDistance: number?): number
	local w, h = sim.width, sim.height
	local r = minDistance or 12
	local function clear(i: number, radius: number): boolean
		local cx, cy = i % w, i // w
		local step = math.max(1, radius // 4)
		for dy = -radius, radius, step do
			for dx = -radius, radius, step do
				local y = cy + dy
				if y >= 0 and y < h then
					local o = buffer.readu8(sim.owner, ((cx + dx) % w) + y * w)
					if o ~= WATER and o ~= NEUTRAL and o ~= 254 then
						return false
					end
				end
			end
		end
		return true
	end
	for _, radius in { r, r // 2, 0 } do
		for _ = 1, 400 do
			local i = math.floor(sim:random() * w * h)
			if buffer.readu8(sim.owner, i) == NEUTRAL and (radius == 0 or clear(i, radius)) then
				return i
			end
		end
	end
	return -1
end

return Match
