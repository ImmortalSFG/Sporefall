--!strict
-- Phase 6: match replays, server side. GameServer calls:
--   init(net)                    once, creates the GetReplay RemoteFunction
--   start(sim, matchNumber)      when a match starts playing
--   observe(sim)                 after every sim tick while playing
--   finish(sim, result)          when the match is won: becomes "the last replay"
--   discard()                    a match abandoned before a winner (no replay)
-- Only the last finished match is kept. Encoding lives in src/shared/Replay.luau.
--
-- GetReplay (RemoteFunction, client -> server):
--   ("info")               -> { id, duration, snapshots } of the last match, or nil
--   ("meta")               -> Replay.meta(...) of the last match, or nil
--   ("chunk", id, k)       -> chunk k (Replay.packChunk buffer) of replay id,
--                             or nil if that replay is gone / k is out of range

local ReplicatedStorage = game:GetService("ReplicatedStorage")
local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local Replay = require(Shared:WaitForChild("Replay"))

local CFG: any = Config
local RCFG: any = if type(CFG.Replay) == "table" then CFG.Replay else {}

local ReplayServer = {}

local recorder: any = nil
local last: Replay.Data? = nil
local lastMeta: any = nil
local chunkCache: { [number]: buffer } = {}

local function enabled(): boolean
	return RCFG.Enabled ~= false
end

-- Per-player request bucket: chunks are big, keep the pace sane.
local RATE, BURST = 8, 24
local buckets: { [Player]: { tokens: number, at: number } } = {}
local function allow(plr: Player): boolean
	local now = os.clock()
	local b = buckets[plr]
	if not b then
		b = { tokens = BURST, at = now }
		buckets[plr] = b
	end
	b.tokens = math.min(BURST, b.tokens + (now - b.at) * RATE)
	b.at = now
	if b.tokens < 1 then
		return false
	end
	b.tokens -= 1
	return true
end

function ReplayServer.init(net: Instance)
	local fn = Instance.new("RemoteFunction")
	fn.Name = "GetReplay"
	fn.Parent = net
	fn.OnServerInvoke = function(plr: Player, op: any, id: any, k: any): any
		if not allow(plr) or not last then
			return nil
		end
		if op == "info" then
			return { id = last.id, duration = last.duration, snapshots = #last.snaps }
		elseif op == "meta" then
			return lastMeta
		elseif op == "chunk" and id == last.id and type(k) == "number" then
			local ch = lastMeta.chunks[k]
			if not ch then
				return nil
			end
			local b = chunkCache[k]
			if not b then
				b = Replay.packChunk(last, ch[1], ch[2])
				chunkCache[k] = b
			end
			return b
		end
		return nil
	end
	game:GetService("Players").PlayerRemoving:Connect(function(plr: Player)
		buckets[plr] = nil
	end)
end

function ReplayServer.start(sim: any, matchNumber: number, landTiles: number)
	if not enabled() then
		return
	end
	recorder = Replay.Recorder.new(sim, Config, {
		Interval = RCFG.Interval,
		KeyEvery = RCFG.KeyEvery,
		MaxBytes = RCFG.MaxBytes,
		MaxSnapshots = RCFG.MaxSnapshots,
		MaxEvents = RCFG.MaxEvents,
		TopCount = RCFG.TopCount,
		id = matchNumber,
		landTiles = landTiles,
	})
end

function ReplayServer.observe(sim: any)
	if recorder then
		local ok, err = pcall(recorder.observe, recorder, sim)
		if not ok then
			warn("[Sporefall] replay recording stopped: " .. tostring(err))
			recorder = nil -- never let the replay break the match
		end
	end
end

function ReplayServer.finish(sim: any, result: any)
	if not recorder then
		return
	end
	local ok, data = pcall(function()
		return recorder:finish(sim, result)
	end)
	recorder = nil
	if ok and data then
		last = data
		lastMeta = Replay.meta(data, RCFG.ChunkBytes or 180 * 1024)
		-- the map module this match was played on (the host may pick another next round)
		local mapName = game:GetService("ReplicatedStorage"):GetAttribute("SporefallMap")
		lastMeta.map = if type(mapName) == "string" then mapName else "WorldMap"
		chunkCache = {}
		print(string.format("[Sporefall] replay of match %d: %d snapshots, %d KB", data.id, #data.snaps, data.bytes // 1024))
	else
		warn("[Sporefall] replay failed: " .. tostring(data))
	end
end

function ReplayServer.discard()
	recorder = nil
end

return ReplayServer
