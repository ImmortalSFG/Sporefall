--!strict
-- Phase 6 (sound): pure helpers for Sound.client.luau, kept free of Roblox
-- APIs so tests/sound_test.luau can run them headless.

local SoundLogic = {}

----------------------------------------------------------------------------
-- Throttle: a sound key may play at most once per `gap` seconds.

export type Throttle = { last: { [string]: number } }

function SoundLogic.newThrottle(): Throttle
	return { last = {} }
end

-- True (and remembers `now`) when `key` has not played within `gap` seconds.
function SoundLogic.allow(t: Throttle, key: string, now: number, gap: number): boolean
	local last = t.last[key]
	if last and now - last < gap then
		return false
	end
	t.last[key] = now
	return true
end

----------------------------------------------------------------------------
-- Volume and pitch

function SoundLogic.clamp01(v: any, default: number): number
	if type(v) ~= "number" or v ~= v then
		return default
	end
	return math.clamp(v, 0, 1)
end

-- One volume step on the settings panel: +-0.1, clamped, rounded to tenths.
function SoundLogic.stepVolume(v: number, delta: number): number
	return math.clamp(math.floor((v + delta) * 10 + 0.5) / 10, 0, 1)
end

-- Final Sound.Volume for an entry: entry volume x group volume, 0 when muted.
function SoundLogic.volumeFor(entryVolume: number?, groupVolume: number, muted: boolean): number
	if muted then
		return 0
	end
	return math.max(0, (entryVolume or 0.5) * groupVolume)
end

-- Base pitch with +-vary random spread; r is a uniform number in [0, 1).
function SoundLogic.pitchFor(base: number?, vary: number?, r: number): number
	local b = base or 1
	local v = vary or 0
	return math.max(0.05, b * (1 + (r * 2 - 1) * v))
end

----------------------------------------------------------------------------
-- Change detection on remote payloads

-- Items in `list` whose `id` field (or `key`, e.g. "tile") was not in `seen`;
-- returns them plus the new seen set (only ids in the current list, so it
-- never grows forever).
function SoundLogic.newIds(seen: { [any]: boolean }, list: any, key: string?): ({ any }, { [any]: boolean })
	local k = key or "id"
	local fresh = {}
	local nextSeen: { [any]: boolean } = {}
	if type(list) ~= "table" then
		return fresh, nextSeen
	end
	for _, item in list do
		if type(item) == "table" and item[k] ~= nil then
			nextSeen[item[k]] = true
			if not seen[item[k]] then
				table.insert(fresh, item)
			end
		end
	end
	return fresh, nextSeen
end

-- Did the player send (or add to) an attack between two Stats attack lists?
-- Lists are { {target, spores, ...} }; more attacks or more spores in them.
function SoundLogic.attackSent(prev: any, now: any): boolean
	if type(now) ~= "table" then
		return false
	end
	local function sum(list: any): (number, number)
		local n, s = 0, 0
		if type(list) == "table" then
			for _, a in list do
				if type(a) == "table" then
					n += 1
					s += tonumber(a.spores) or 0
				end
			end
		end
		return n, s
	end
	local pn, ps = sum(prev)
	local nn, ns = sum(now)
	return nn > pn or ns > ps + 1
end

-- Countdown ticks: `left` seconds remain; returns the whole second to show
-- and whether it is a new second within the last `from` (a tick to play).
-- A server resync that nudges the clock back up by one second keeps the
-- shown second, so no second ticks twice.
function SoundLogic.countdown(prevShown: number?, left: number, from: number): (number, boolean)
	local shown = math.max(0, math.ceil(left))
	if prevShown and shown > prevShown and shown <= prevShown + 1 then
		return prevShown, false
	end
	local tick = shown ~= prevShown and shown >= 1 and shown <= from
	return shown, tick
end

-- "win" / "lose" for a Match result, or nil when there is no result.
function SoundLogic.resultFor(result: any, myId: number?): string?
	if type(result) ~= "table" or not myId then
		return nil
	end
	if result.winner == myId then
		return "win"
	end
	if type(result.winners) == "table" and table.find(result.winners, myId) then
		return "win"
	end
	return "lose"
end

-- Pact changes between two Pacts messages: new incoming requests, new
-- allies, and allies lost (a broken pact is a betrayal in Sporefall).
function SoundLogic.pactDiff(prev: any, now: any): { requests: number, accepted: number, lost: number }
	local function set(list: any): { [any]: boolean }
		local s = {}
		if type(list) == "table" then
			for _, id in list do
				s[id] = true
			end
		end
		return s
	end
	local p = if type(prev) == "table" then prev else {}
	local n = if type(now) == "table" then now else {}
	local pIn, nIn = set(p.incoming), set(n.incoming)
	local pAl, nAl = set(p.allies), set(n.allies)
	local out = { requests = 0, accepted = 0, lost = 0 }
	for id in nIn do
		if not pIn[id] then
			out.requests += 1
		end
	end
	for id in nAl do
		if not pAl[id] then
			out.accepted += 1
		end
	end
	for id in pAl do
		if not nAl[id] then
			out.lost += 1
		end
	end
	return out
end

-- A sound entry from Config.Sounds as a list of layers { id, volume, pitch,
-- vary, delay }: entries either have `id` (one layer) or `seq` (several,
-- each inheriting volume / vary from the entry when missing).
function SoundLogic.layers(entry: any): { { id: string, volume: number, pitch: number, vary: number, delay: number } }
	local out = {}
	if type(entry) ~= "table" then
		return out
	end
	local function add(l: any)
		if type(l) == "table" and type(l.id) == "string" and l.id ~= "" then
			table.insert(out, {
				id = l.id,
				volume = tonumber(l.volume) or tonumber(entry.volume) or 0.5,
				pitch = tonumber(l.pitch) or 1,
				vary = tonumber(l.vary) or tonumber(entry.vary) or 0,
				delay = tonumber(l.delay) or 0,
			})
		end
	end
	if type(entry.seq) == "table" then
		for _, l in entry.seq do
			add(l)
		end
	else
		add(entry)
	end
	return out
end

return SoundLogic
