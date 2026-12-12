-- Phase 6 replay checks: encode / decode round trip on the real 1000 x 460
-- map, size budget, delta correctness, thinning, chunking, events.
-- Run from the repo root:  luau tests/replay_test.luau
local Config = require("../src/shared/Config")
local WorldMap = require("../src/shared/WorldMap")
local Sim = require("../src/shared/Sim")
local Bots = require("../src/shared/Bots")
local Replay = require("../src/shared/Replay")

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

local function same(a: buffer, b: buffer): boolean
	return buffer.len(a) == buffer.len(b) and Replay.nextDiff(a, b, 0, buffer.len(a)) == buffer.len(a)
end

local function copy(b: buffer): buffer
	local c = buffer.create(buffer.len(b))
	buffer.copy(c, 0, b, 0, buffer.len(b))
	return c
end

----------------------------------------------------------------------------
-- Pure encode / decode on synthetic grids

do
	local n = 1000 * 460
	local a = buffer.create(n)
	local key = Replay.encodeKey(a)
	check("key of an empty grid is tiny", buffer.len(key) <= 8, tostring(buffer.len(key)))
	check("key round trip (empty)", same(Replay.decodeKey(key, n), a))
	check("delta of identical grids is empty", buffer.len(Replay.encodeDelta(a, a)) == 0)

	-- scattered and edge changes (first tile, last tile, odd offsets, short gaps)
	local b = copy(a)
	local seed = 12345
	local function rnd(m: number): number
		seed = (seed * 1103515245 + 12345) % 2147483648
		return seed % m
	end
	for _ = 1, 5000 do
		buffer.writeu8(b, rnd(n), 1 + rnd(250))
	end
	buffer.writeu8(b, 0, 7)
	buffer.writeu8(b, n - 1, 9)
	buffer.writeu8(b, n - 3, 9)
	buffer.fill(b, 1000, 42, 3000) -- a long run
	local d = Replay.encodeDelta(a, b)
	local c = Replay.applyDelta(copy(a), d)
	check("delta applies exactly (random + edges)", same(c, b))
	check("key round trip (random)", same(Replay.decodeKey(Replay.encodeKey(b), n), b))
	-- a value changing back to the previous one inside a merged gap
	local e = copy(b)
	buffer.writeu8(e, 5, 3)
	buffer.writeu8(e, 7, 3)
	check("delta with tight gaps", same(Replay.applyDelta(copy(b), Replay.encodeDelta(b, e)), e))
	-- odd-sized grid (no multiple of 4)
	local o1, o2 = buffer.create(1003), buffer.create(1003)
	buffer.writeu8(o2, 1002, 5)
	buffer.writeu8(o2, 1001, 4)
	check("delta on an odd-length grid", same(Replay.applyDelta(copy(o1), Replay.encodeDelta(o1, o2)), o2))
	-- big run lengths need multi-byte varints
	local big = buffer.create(300000)
	buffer.fill(big, 100000, 200, 150000)
	check("multi-byte varints", same(Replay.decodeKey(Replay.encodeKey(big), 300000), big))
end

----------------------------------------------------------------------------
-- Record a real match: 40 wild colonies on the 1000 x 460 map

local cfg = table.clone(Config)
local sim = Sim.new(WorldMap, cfg, 4242)
local n = sim.width * sim.height
check("map is 1000 x 460", sim.width == 1000 and sim.height == 460)
local bots = Bots.new(sim, cfg)
bots:spawnAll(40)

local rcfg = table.clone(Config.Replay)
local rec = Replay.Recorder.new(sim, cfg, { Interval = rcfg.Interval, KeyEvery = rcfg.KeyEvery, MaxBytes = rcfg.MaxBytes, MaxSnapshots = rcfg.MaxSnapshots, id = 3 })
local truth: { buffer } = { copy(sim.owner) } -- the grid at every snapshot, for comparison
local seconds = 300
local ticks = math.floor(seconds / cfg.TickSeconds)
local recTime = 0
for _ = 1, ticks do
	bots:tick()
	sim:tick()
	local before = #rec.data.snaps
	local c0 = os.clock()
	rec:observe(sim)
	recTime += os.clock() - c0
	if #rec.data.snaps > before then
		table.insert(truth, copy(sim.owner))
	end
	sim:takeChanges()
	sim:takeBlasts()
end
local d = rec.data
check("one snapshot every 4 game seconds", #d.snaps == math.floor(seconds / 4) + 1, tostring(#d.snaps))
check("times step by the interval", d.times[2] == 4 and math.abs(d.times[#d.times] - seconds) < 1e-6, tostring(d.times[#d.times]))
check("first snapshot is a key", d.keys[1] == true and d.keys[2] == false and d.keys[17] == true)
print(string.format("  recorder: %.3f ms per tick on average", recTime / ticks * 1000))
check("recording is cheap (< 2 ms per tick)", recTime / ticks < 0.002, string.format("%.3f ms", recTime / ticks * 1000))

-- every snapshot decodes back to the exact grid, sequentially and by seek
do
	local cur = Replay.Cursor.new(d.width, d.height, d.snaps, d.keys)
	local okSeq, bad = true, 0
	for i = 1, #d.snaps do
		local g = cur:seek(i)
		if not g or not same(g, truth[i]) then
			okSeq = false
			bad = i
			break
		end
	end
	check("round trip at 1000x460: every snapshot exact", okSeq, "first bad " .. bad)
	local okSeek = true
	for _, i in { 40, 3, 75, 17, 16, 1, #d.snaps, 33 } do
		local g = cur:seek(i)
		if not g or not same(g, truth[i]) then
			okSeek = false
			bad = i
		end
	end
	check("random seeks (back and forth, across keys) exact", okSeek, "bad " .. bad)
end

-- size budget
do
	local keyBytes, deltaBytes, deltas = 0, 0, 0
	for i, s in d.snaps do
		if d.keys[i] then
			keyBytes = math.max(keyBytes, buffer.len(s))
		else
			deltaBytes += buffer.len(s)
			deltas += 1
		end
	end
	print(string.format("  %d snapshots, %d bytes total, biggest key %d B, avg delta %d B", #d.snaps, d.bytes, keyBytes, deltaBytes // math.max(1, deltas)))
	check("a key is far smaller than the raw grid (< 1/4)", keyBytes < n / 4, tostring(keyBytes))
	check("deltas are smaller than keys on average", deltaBytes / math.max(1, deltas) < keyBytes)
	check("5 minutes fit in 1.5 MB", d.bytes < 1.5 * 1024 * 1024, tostring(d.bytes))
	check("byte count matches the data", (function()
		local s = 0
		for _, b in d.snaps do
			s += buffer.len(b)
		end
		return s <= d.bytes
	end)())
end

-- top colonies
do
	local t = d.tops[#d.tops]
	check("top 5 per snapshot", #t == 5, tostring(#t))
	check("top sorted by share", t[1].p >= t[2].p and t[2].p >= t[5].p)
	local c = d.colonies[t[1].id]
	check("top colony has a name and a colour", c ~= nil and #c.name > 0 and #c.color == 3)
end

-- events: a pact, a betrayal, an elimination, a launch, a win
do
	local ids = {}
	for id, p in sim.players do
		if p.alive and p.tiles > 0 then
			table.insert(ids, id)
		end
	end
	table.sort(ids)
	local a, b, c = ids[1], ids[2], ids[3]
	sim.pacts[a] = sim.pacts[a] or {}
	sim.pacts[b] = sim.pacts[b] or {}
	sim.pacts[a][b] = true
	sim.pacts[b][a] = true
	sim.pactsDirty = true
	sim:tick()
	rec:observe(sim)
	sim:breakPact(a, b)
	sim:tick()
	rec:observe(sim)
	-- wipe c out
	local list = sim.players[c].tileList
	while #list > 0 do
		sim:setOwner(list[#list], Sim.NEUTRAL)
	end
	sim:tick()
	rec:observe(sim)
	-- a fake bomb in flight
	table.insert(sim.bombs, { id = sim.nextBombId, owner = a, kind = "wither", dst = 1234, sx = 0, sy = 0, tx = 0, ty = 0, t = 0, step = 0.1, tried = {} })
	sim.nextBombId += 1
	sim:tick()
	rec:observe(sim)
	local fin = rec:finish(sim, { winner = a, winners = { a }, reason = "land" })
	local kinds: { [string]: any } = {}
	for _, ev in fin.events do
		kinds[ev.k] = kinds[ev.k] or ev
	end
	check("pact event", kinds.pact ~= nil and kinds.pact.a == math.min(a, b))
	check("betrayal event names the breaker", kinds.betray ~= nil and kinds.betray.a == a and kinds.betray.b == b)
	check("elimination event", (function()
		for _, ev in fin.events do
			if ev.k == "elim" and ev.a == c then
				return true
			end
		end
		return false
	end)())
	check("launch event with target tile", (function()
		for _, ev in fin.events do
			if ev.k == "launch" and ev.tile == 1234 and ev.w == "wither" then
				return true
			end
		end
		return false
	end)())
	check("win event last", fin.events[#fin.events].k == "win" and fin.winner == a)
	check("final snapshot taken", fin.times[#fin.times] > seconds)
	local cur = Replay.Cursor.new(fin.width, fin.height, fin.snaps, fin.keys)
	check("final snapshot decodes to the final map", same(cur:seek(#fin.snaps) :: buffer, sim.owner))
	check("events are in time order", (function()
		for i = 2, #fin.events do
			if fin.events[i].t < fin.events[i - 1].t then
				return false
			end
		end
		return true
	end)())

	-- chunking
	local chunks = Replay.chunks(fin, 200 * 1024)
	local covered, okSize = 0, true
	local loaded: { buffer } = {}
	for _, ch in chunks do
		local packed = Replay.packChunk(fin, ch[1], ch[2])
		if buffer.len(packed) > 200 * 1024 and ch[1] ~= ch[2] then
			okSize = false
		end
		for k, s in Replay.unpackChunk(packed) do
			loaded[ch[1] + k - 1] = s
		end
		covered += ch[2] - ch[1] + 1
	end
	check("chunks cover every snapshot once", covered == #fin.snaps)
	check("chunks stay under 200 KB", okSize)
	local cur2 = Replay.Cursor.new(fin.width, fin.height, loaded, fin.keys)
	check("snapshots from chunks decode exactly", same(cur2:seek(#fin.snaps) :: buffer, sim.owner) and same(cur2:seek(10) :: buffer, truth[10]))
	local meta = Replay.meta(fin)
	check("meta has no snapshot data and string colony keys", meta.snaps == nil and next(meta.colonies) ~= nil and type(next(meta.colonies)) == "string")
	local um = Replay.unpackMeta(meta)
	check("tops survive packing", #um.tops == #fin.tops and um.tops[#um.tops][1].id == fin.tops[#fin.tops][1].id and um.tops[#um.tops][3].p == fin.tops[#fin.tops][3].p)
	check("events survive packing", (function()
		if #um.events ~= #fin.events then
			return false
		end
		for i, ev in fin.events do
			local u = um.events[i]
			if u.k ~= ev.k or u.a ~= ev.a or u.b ~= ev.b or u.tile ~= ev.tile or u.w ~= ev.w or math.abs(u.t - ev.t) > 0.01 then
				return false
			end
		end
		return true
	end)())
	check("colonies keyed by number again", um.colonies[fin.winner :: number] ~= nil)
	print(string.format("  meta: tops %d B, events %d B (%d events)", buffer.len(meta.tops), buffer.len(meta.events), #fin.events))
	check("indexAt", Replay.indexAt(fin.times, 9) == 3 and Replay.indexAt(fin.times, 0) == 1 and Replay.indexAt(fin.times, 1e9) == #fin.times)

	-- a partly loaded replay refuses to seek past what is there
	local partial: { buffer } = { fin.snaps[1], fin.snaps[2] }
	local cur3 = Replay.Cursor.new(fin.width, fin.height, partial, fin.keys)
	check("cursor returns nil for unloaded snapshots", cur3:seek(5) == nil and cur3:seek(2) ~= nil)
end

----------------------------------------------------------------------------
-- Thinning under a tight budget, and determinism

do
	local function run(maxBytes: number): any
		local s = Sim.new(WorldMap, cfg, 99)
		local bt = Bots.new(s, cfg)
		bt:spawnAll(30)
		local r = Replay.Recorder.new(s, cfg, { Interval = 2, KeyEvery = 8, MaxBytes = maxBytes, MaxSnapshots = 400 })
		local grids: { [number]: buffer } = { [0] = copy(s.owner) }
		for _ = 1, math.floor(120 / cfg.TickSeconds) do
			bt:tick()
			s:tick()
			r:observe(s)
			grids[math.floor(r:now(s) * 1000 + 0.5)] = copy(s.owner)
			s:takeChanges()
			s:takeBlasts()
		end
		return r, grids
	end
	local r, grids = run(160 * 1024)
	local dd = r.data
	check("thinning keeps the budget", dd.bytes <= 160 * 1024, tostring(dd.bytes))
	check("thinning doubled the interval", dd.interval >= 4, tostring(dd.interval))
	local cur = Replay.Cursor.new(dd.width, dd.height, dd.snaps, dd.keys)
	local ok = true
	for i = 1, #dd.snaps do
		local g = cur:seek(i)
		local want = grids[math.floor(dd.times[i] * 1000 + 0.5)]
		if not g or not want or not same(g, want) then
			ok = false
			break
		end
	end
	check("thinned snapshots still decode exactly", ok, tostring(#dd.snaps))
	local r2 = run(160 * 1024)
	local det = #r2.data.snaps == #dd.snaps
	for i = 1, #dd.snaps do
		if not det or not same(r2.data.snaps[i], dd.snaps[i]) then
			det = false
			break
		end
	end
	check("recording is deterministic", det)
end

print(string.format("\n%d passed, %d failed", passed, failed))
if failed > 0 then
	error("replay tests failed")
end
