--!strict
-- Sporefall match replays (phase 6): the owner grid recorded as a timelapse.
--
-- Pure Luau with no Roblox APIs (like Sim), deterministic, tested headless by
-- tests/replay_test.luau. The server records one match with a Recorder
-- (GameServer: start on "playing", observe after every tick, finish at the
-- win) and keeps only the last finished replay; ReplayView.client.luau
-- fetches it in chunks and plays it back with a Cursor.
--
-- Snapshot encodings (grid = one u8 owner code per tile, row-major):
--   key   : RLE over the whole grid: (value u8, run varint) pairs.
--   delta : against the previous snapshot: repeated
--             skip varint      tiles unchanged since the previous snapshot
--             count varint     tiles that follow and are written out
--             (value u8, run varint) pairs covering exactly `count` tiles
--           until the data ends (trailing unchanged tiles are not written).
--           Short unchanged gaps (<= MERGE_GAP) are folded into the written
--           run, which costs less than a new skip/count header.
-- varint: unsigned LEB128 (7 bits a byte, high bit = more).
-- Every KeyEvery-th snapshot (by index) is a key, so a seek decodes at most
-- KeyEvery - 1 deltas after a key.
--
-- Memory: the recorder counts its bytes (snapshot data plus a flat cost per
-- event / top entry); past MaxBytes (or MaxSnapshots) it thins: every other
-- snapshot is dropped (the last always stays), the rest re-encoded, and the
-- interval doubles so the match keeps fitting however long it runs.

local Replay = {}

Replay.VERSION = 1

local MERGE_GAP = 4
local EVENT_COST = 24 -- rough bytes an event / top entry costs, for the budget

----------------------------------------------------------------------------
-- Growable byte writer

type Writer = { buf: buffer, len: number }

local function newWriter(cap: number): Writer
	return { buf = buffer.create(math.max(16, cap)), len = 0 }
end

local function ensure(w: Writer, extra: number)
	local need = w.len + extra
	local cap = buffer.len(w.buf)
	if need > cap then
		while cap < need do
			cap *= 2
		end
		local nb = buffer.create(cap)
		buffer.copy(nb, 0, w.buf, 0, w.len)
		w.buf = nb
	end
end

local function writeU8(w: Writer, v: number)
	ensure(w, 1)
	buffer.writeu8(w.buf, w.len, v)
	w.len += 1
end

local function writeVar(w: Writer, v: number)
	ensure(w, 5)
	local b, len = w.buf, w.len
	while v >= 128 do
		buffer.writeu8(b, len, v % 128 + 128)
		v = v // 128
		len += 1
	end
	buffer.writeu8(b, len, v)
	w.len = len + 1
end

local function finish(w: Writer): buffer
	local out = buffer.create(w.len)
	buffer.copy(out, 0, w.buf, 0, w.len)
	return out
end

local function readVar(b: buffer, o: number): (number, number)
	local v, mul = 0, 1
	while true do
		local byte = buffer.readu8(b, o)
		o += 1
		if byte < 128 then
			return v + byte * mul, o
		end
		v += (byte - 128) * mul
		mul *= 128
	end
end

-- RLE pairs for grid[from .. from+count-1]
local function writeRuns(w: Writer, grid: buffer, from: number, count: number)
	local i, stop = from, from + count
	while i < stop do
		local v = buffer.readu8(grid, i)
		local j = i + 1
		while j < stop and j % 4 ~= 0 and buffer.readu8(grid, j) == v do
			j += 1
		end
		if j % 4 == 0 then
			local rep = v * 0x01010101 -- four tiles of v
			local last4 = stop - 4
			while j <= last4 and buffer.readu32(grid, j) == rep do
				j += 4
			end
			while j < stop and buffer.readu8(grid, j) == v do
				j += 1
			end
		end
		writeU8(w, v)
		writeVar(w, j - i)
		i = j
	end
end

----------------------------------------------------------------------------
-- Encode / decode

function Replay.encodeKey(grid: buffer): buffer
	local w = newWriter(8192)
	writeRuns(w, grid, 0, buffer.len(grid))
	return finish(w)
end

-- Decode a key snapshot into `out` (a buffer of n bytes; created if nil).
function Replay.decodeKey(data: buffer, n: number, out: buffer?): buffer
	local grid = out or buffer.create(n)
	local o, pos, len = 0, 0, buffer.len(data)
	while o < len do
		local v = buffer.readu8(data, o)
		local run
		run, o = readVar(data, o + 1)
		run = math.min(run, n - pos)
		if run > 0 then
			buffer.fill(grid, pos, v, run)
		end
		pos += run
	end
	return grid
end

-- First index >= i where a and b differ (n if none). Compares 4 bytes at a time.
local function nextDiff(a: buffer, b: buffer, i: number, n: number): number
	while i < n and i % 4 ~= 0 do
		if buffer.readu8(a, i) ~= buffer.readu8(b, i) then
			return i
		end
		i += 1
	end
	local last4 = n - 4
	while i <= last4 and buffer.readu32(a, i) == buffer.readu32(b, i) do
		i += 4
	end
	while i < n do
		if buffer.readu8(a, i) ~= buffer.readu8(b, i) then
			return i
		end
		i += 1
	end
	return n
end
Replay.nextDiff = nextDiff

function Replay.encodeDelta(prev: buffer, cur: buffer): buffer
	local n = buffer.len(cur)
	local w = newWriter(1024)
	local pos = 0 -- tiles before pos are written or skipped
	local i = nextDiff(prev, cur, 0, n)
	while i < n do
		-- extend the changed run, folding in short unchanged gaps
		local j = i + 1
		while j < n do
			if buffer.readu8(prev, j) ~= buffer.readu8(cur, j) then
				j += 1
			else
				local limit = math.min(n, j + MERGE_GAP + 1)
				local nd = nextDiff(prev, cur, j, limit)
				if nd < limit then
					j = nd + 1
				else
					break
				end
			end
		end
		writeVar(w, i - pos)
		writeVar(w, j - i)
		writeRuns(w, cur, i, j - i)
		pos = j
		i = nextDiff(prev, cur, j, n)
	end
	return finish(w)
end

-- Apply a delta in place to `grid` (the previous snapshot's grid).
function Replay.applyDelta(grid: buffer, data: buffer): buffer
	local n = buffer.len(grid)
	local o, pos, len = 0, 0, buffer.len(data)
	while o < len do
		local skip
		skip, o = readVar(data, o)
		pos += skip
		if o >= len then
			break
		end
		local count
		count, o = readVar(data, o)
		local stop = math.min(n, pos + count)
		while pos < stop do
			local v = buffer.readu8(data, o)
			local run
			run, o = readVar(data, o + 1)
			run = math.min(run, stop - pos)
			buffer.fill(grid, pos, v, run)
			pos += run
		end
	end
	return grid
end

----------------------------------------------------------------------------
-- Recorder (server)

export type Event = {
	t: number, -- game seconds since the match started
	k: string, -- "launch" | "elim" | "pact" | "betray" | "win"
	a: number?, -- acting colony (launcher, eliminated, betrayer, winner)
	b: number?, -- other colony (pact partner, betrayed)
	tile: number?, -- weapon target tile
	w: string?, -- weapon kind
}

export type Top = { id: number, p: number } -- p: land share in permille

export type Colony = { id: number, name: string, color: { number } }

export type Data = {
	version: number,
	id: number, -- replay id (the match number); chunk requests carry it
	width: number,
	height: number,
	landTiles: number,
	keyEvery: number,
	interval: number, -- game seconds between snapshots (after thinning)
	duration: number, -- game seconds
	times: { number },
	keys: { boolean },
	snaps: { buffer },
	tops: { { Top } },
	events: { Event },
	colonies: { [number]: Colony },
	bytes: number,
	winner: number?,
	winners: { number }?,
}

local DEFAULTS = {
	Interval = 4, -- game seconds between snapshots
	KeyEvery = 16, -- every 16th snapshot is a full key
	MaxBytes = 4 * 1024 * 1024,
	MaxSnapshots = 480,
	MaxEvents = 1500, -- weapon launches stop being logged past this
	TopCount = 5,
}

local Recorder = {}
Recorder.__index = Recorder
Replay.Recorder = Recorder

local function opt(o: any, k: string): any
	if type(o) == "table" and o[k] ~= nil then
		return o[k]
	end
	return (DEFAULTS :: any)[k]
end

local function colorFor(config: any, id: number): { number }
	local cols = config and config.PlayerColors
	if type(cols) ~= "table" or #cols == 0 then
		return { 200, 200, 200 }
	end
	local c = cols[((id - 1) % #cols) + 1]
	return { c[1], c[2], c[3] }
end

local function isLiving(p: any): boolean
	return p.spawned == true and p.alive == true and (p.tiles or 0) > 0
end

-- Start recording `sim` now. opts: Config.Replay (Interval, KeyEvery,
-- MaxBytes, MaxSnapshots, MaxEvents, TopCount) plus id, landTiles.
function Recorder.new(sim: any, config: any, opts: any)
	local n = sim.width * sim.height
	local self = setmetatable({}, Recorder) :: any
	self.config = config
	self.tickSeconds = (config and config.TickSeconds) or 0.1
	self.startTick = sim.tickCount
	self.n = n
	self.interval = opt(opts, "Interval")
	self.keyEvery = math.max(2, opt(opts, "KeyEvery"))
	self.maxBytes = opt(opts, "MaxBytes")
	self.maxSnapshots = math.max(8, opt(opts, "MaxSnapshots"))
	self.maxEvents = opt(opts, "MaxEvents")
	self.topCount = opt(opts, "TopCount")
	local land = (type(opts) == "table" and opts.landTiles) or 0
	if land <= 0 then
		for i = 0, n - 1 do
			if buffer.readu8(sim.owner, i) ~= 255 then
				land += 1
			end
		end
	end
	self.data = {
		version = Replay.VERSION,
		id = (type(opts) == "table" and opts.id) or 0,
		width = sim.width,
		height = sim.height,
		landTiles = math.max(1, land),
		keyEvery = self.keyEvery,
		interval = self.interval,
		duration = 0,
		times = {},
		keys = {},
		snaps = {},
		tops = {},
		events = {},
		colonies = {},
		bytes = 0,
	} :: Data
	self.prev = buffer.create(n) -- grid of the last snapshot
	self.nextSnapAt = 0
	self.lastBomb = sim.nextBombId or 1
	self.living = {} :: { [number]: boolean }
	self.pairs = {} :: { [number]: boolean }
	self.launches = 0
	for id, p in sim.players do
		if isLiving(p) then
			self.living[id] = true
		end
	end
	self.pairs = Recorder._pactPairs(sim)
	self:snapshot(sim)
	return self
end

function Recorder.now(self: any, sim: any): number
	return (sim.tickCount - self.startTick) * self.tickSeconds
end

function Recorder._pactPairs(sim: any): { [number]: boolean }
	local out = {}
	for a, set in sim.pacts or {} do
		for b, on in set do
			if on and a < b then
				out[a * 1024 + b] = true
			end
		end
	end
	return out
end

function Recorder.event(self: any, ev: Event)
	local list = self.data.events
	if ev.k == "launch" then
		if self.launches >= self.maxEvents then
			return
		end
		self.launches += 1
	elseif #list >= self.maxEvents * 2 then
		return
	end
	table.insert(list, ev)
	self.data.bytes += EVENT_COST
end

-- Call after every sim tick: logs events, takes a snapshot when one is due.
function Recorder.observe(self: any, sim: any)
	local t = self:now(sim)
	-- weapon launches: bombs with ids we have not seen yet
	local nextId = sim.nextBombId or self.lastBomb
	if nextId > self.lastBomb then
		for _, b in sim.bombs or {} do
			if b.id >= self.lastBomb then
				self:event({ t = t, k = "launch", a = b.owner, tile = b.dst, w = b.kind })
			end
		end
		self.lastBomb = nextId
	end
	-- eliminations
	local living = self.living
	for id in living do
		local p = sim.players[id]
		if not p or not isLiving(p) then
			living[id] = nil
			self:_note(sim, id)
			self:event({ t = t, k = "elim", a = id })
		end
	end
	for id, p in sim.players do
		if not living[id] and isLiving(p) then
			living[id] = true
		end
	end
	-- pacts formed / broken
	if sim.pactsDirty ~= false then
		local now = Recorder._pactPairs(sim)
		for key in now do
			if not self.pairs[key] then
				local a, b = key // 1024, key % 1024
				self:_note(sim, a)
				self:_note(sim, b)
				self:event({ t = t, k = "pact", a = a, b = b })
			end
		end
		for key in self.pairs do
			if not now[key] then
				local a, b = key // 1024, key % 1024
				local pa = sim.parasiteUntil and sim.parasiteUntil[a]
				local pb = sim.parasiteUntil and sim.parasiteUntil[b]
				if pa and pa > sim.tickCount then
					self:event({ t = t, k = "betray", a = a, b = b })
				elseif pb and pb > sim.tickCount then
					self:event({ t = t, k = "betray", a = b, b = a })
				end
			end
		end
		self.pairs = now
	end
	if t >= self.nextSnapAt then
		self:snapshot(sim)
	end
end

-- Remember a colony's name and colour (latest wins).
function Recorder._note(self: any, sim: any, id: number)
	local p = sim.players[id]
	if p and id >= 1 and id <= 250 then
		local c = self.data.colonies[id]
		if not c then
			self.data.colonies[id] = { id = id, name = tostring(p.name), color = colorFor(self.config, id) }
			self.data.bytes += EVENT_COST
		elseif c.name ~= p.name then
			c.name = tostring(p.name)
		end
	end
end

function Recorder.snapshot(self: any, sim: any)
	local d: Data = self.data
	local t = self:now(sim)
	local idx = #d.snaps -- 0-based index of the new snapshot
	local isKey = idx % self.keyEvery == 0
	local data = if isKey then Replay.encodeKey(sim.owner) else Replay.encodeDelta(self.prev, sim.owner)
	buffer.copy(self.prev, 0, sim.owner, 0, self.n)
	table.insert(d.snaps, data)
	table.insert(d.keys, isKey)
	table.insert(d.times, t)
	local top: { Top } = {}
	for _, c in sim:topColonies(self.topCount) do
		self:_note(sim, c.id)
		table.insert(top, { id = c.id, p = math.floor(c.tiles * 1000 / d.landTiles + 0.5) })
	end
	table.insert(d.tops, top)
	d.bytes += buffer.len(data) + #top * 8 + 16
	d.duration = t
	self.nextSnapAt = t + self.interval
	while (d.bytes > self.maxBytes or #d.snaps > self.maxSnapshots) and #d.snaps > 8 do
		local before = d.bytes
		self:thin()
		if d.bytes >= before then
			break
		end
	end
end

-- The tile ranges a delta writes, appended to `out` as start, count, ...
local function deltaRanges(data: buffer, out: { number })
	local o, pos, len = 0, 0, buffer.len(data)
	while o < len do
		local skip
		skip, o = readVar(data, o)
		pos += skip
		if o >= len then
			break
		end
		local count
		count, o = readVar(data, o)
		table.insert(out, pos)
		table.insert(out, count)
		local left = count
		while left > 0 do
			local run
			run, o = readVar(data, o + 1)
			left -= run
		end
		pos += count
	end
end

-- A delta that writes grid's values over the given ranges (start, count
-- pairs, any order, may overlap): the union of the ranges two or more
-- deltas wrote covers every tile that changed across them.
local function encodeRanges(grid: buffer, ranges: { number }): buffer
	local list = {}
	for k = 1, #ranges, 2 do
		table.insert(list, { ranges[k], ranges[k] + ranges[k + 1] })
	end
	table.sort(list, function(a, b)
		return a[1] < b[1]
	end)
	local w = newWriter(1024)
	local pos = 0
	local k = 1
	while k <= #list do
		local s, e = list[k][1], list[k][2]
		k += 1
		while k <= #list and list[k][1] <= e + MERGE_GAP do
			e = math.max(e, list[k][2])
			k += 1
		end
		writeVar(w, s - pos)
		writeVar(w, e - s)
		writeRuns(w, grid, s, e - s)
		pos = e
	end
	return finish(w)
end

-- Drop every other snapshot (keeping the first and the last), re-encode the
-- rest and double the interval. Deltas between kept snapshots are rebuilt
-- from the ranges the dropped deltas wrote, so only keys cost a full pass.
function Recorder.thin(self: any)
	local d: Data = self.data
	local count = #d.snaps
	local n = self.n
	local grid = buffer.create(n)
	local keptGrid = buffer.create(n)
	local snaps, keys, times, tops = {}, {}, {}, {}
	local bytes = d.bytes
	for i = 1, count do
		bytes -= buffer.len(d.snaps[i]) + #d.tops[i] * 8 + 16
	end
	local ranges: { number } = {}
	local full = false -- an original key since the last kept snapshot: diff the whole grid
	for i = 1, count do
		if d.keys[i] then
			Replay.decodeKey(d.snaps[i], n, grid)
			full = true
		else
			Replay.applyDelta(grid, d.snaps[i])
			if not full then
				deltaRanges(d.snaps[i], ranges)
			end
		end
		if i % 2 == 1 or i == count then
			local idx = #snaps
			local isKey = idx % self.keyEvery == 0
			local data
			if isKey then
				data = Replay.encodeKey(grid)
			elseif full then
				data = Replay.encodeDelta(keptGrid, grid)
			else
				data = encodeRanges(grid, ranges)
			end
			-- keptGrid is only read after an original key; refresh it lazily
			-- (the next kept snapshot needs it only if a key comes between)
			local nextKey = (i + 1 <= count and d.keys[i + 1]) or (i + 2 <= count and d.keys[i + 2])
			if nextKey then
				buffer.copy(keptGrid, 0, grid, 0, n)
			end
			ranges = {}
			full = false
			table.insert(snaps, data)
			table.insert(keys, isKey)
			table.insert(times, d.times[i])
			table.insert(tops, d.tops[i])
			bytes += buffer.len(data) + #d.tops[i] * 8 + 16
		end
	end
	d.snaps, d.keys, d.times, d.tops, d.bytes = snaps, keys, times, tops, bytes
	self.interval *= 2
	d.interval = self.interval
	self.nextSnapAt = d.times[#d.times] + self.interval
end

-- Stop: a last snapshot of the final map, plus the win event. Returns the
-- finished replay (the recorder must not be used afterwards).
function Recorder.finish(self: any, sim: any, result: any?): Data
	local d: Data = self.data
	if result and result.winner then
		self:_note(sim, result.winner)
		for _, id in result.winners or {} do
			self:_note(sim, id)
		end
		d.winner = result.winner
		d.winners = result.winners
		self:event({ t = self:now(sim), k = "win", a = result.winner })
	end
	local t = self:now(sim)
	if #d.times == 0 or t > d.times[#d.times] then
		self:snapshot(sim)
	end
	return d
end

----------------------------------------------------------------------------
-- Transfer

local EVENT_KINDS = { "launch", "elim", "pact", "betray", "win" }
local EVENT_CODE: { [string]: number } = {}
for k, v in EVENT_KINDS do
	EVENT_CODE[v] = k
end

-- Tops as one buffer: per snapshot u8 count, then count x (u8 id, u16 permille).
function Replay.packTops(tops: { { Top } }): buffer
	local w = newWriter(#tops * 16 + 16)
	for _, list in tops do
		writeU8(w, #list)
		for _, e in list do
			ensure(w, 3)
			buffer.writeu8(w.buf, w.len, math.clamp(e.id, 0, 255))
			buffer.writeu16(w.buf, w.len + 1, math.clamp(e.p, 0, 65535))
			w.len += 3
		end
	end
	return finish(w)
end

function Replay.unpackTops(b: buffer): { { Top } }
	local out = {}
	local o = 0
	while o < buffer.len(b) do
		local c = buffer.readu8(b, o)
		o += 1
		local list = {}
		for k = 1, c do
			list[k] = { id = buffer.readu8(b, o), p = buffer.readu16(b, o + 1) }
			o += 3
		end
		table.insert(out, list)
	end
	return out
end

-- Events as one buffer of 13-byte records: f32 t, u8 kind, u8 a, u8 b,
-- i32 tile (-1 = none), u8 weapon (index into `weapons`, 0 = none), u8 pad.
function Replay.packEvents(events: { Event }): (buffer, { string })
	local weapons: { string } = {}
	local wIndex: { [string]: number } = {}
	local b = buffer.create(#events * 13)
	for k, ev in events do
		local o = (k - 1) * 13
		local wi = 0
		if ev.w then
			wi = wIndex[ev.w] or 0
			if wi == 0 and #weapons < 255 then
				table.insert(weapons, ev.w)
				wi = #weapons
				wIndex[ev.w] = wi
			end
		end
		buffer.writef32(b, o, ev.t)
		buffer.writeu8(b, o + 4, EVENT_CODE[ev.k] or 0)
		buffer.writeu8(b, o + 5, math.clamp(ev.a or 0, 0, 255))
		buffer.writeu8(b, o + 6, math.clamp(ev.b or 0, 0, 255))
		buffer.writei32(b, o + 7, ev.tile or -1)
		buffer.writeu8(b, o + 11, wi)
		buffer.writeu8(b, o + 12, 0)
	end
	return b, weapons
end

function Replay.unpackEvents(b: buffer, weapons: { string }): { Event }
	local out = {}
	for k = 0, buffer.len(b) // 13 - 1 do
		local o = k * 13
		local a, bb, tile, wi = buffer.readu8(b, o + 5), buffer.readu8(b, o + 6), buffer.readi32(b, o + 7), buffer.readu8(b, o + 11)
		table.insert(out, {
			t = buffer.readf32(b, o),
			k = EVENT_KINDS[buffer.readu8(b, o + 4)] or "?",
			a = if a > 0 then a else nil,
			b = if bb > 0 then bb else nil,
			tile = if tile >= 0 then tile else nil,
			w = if wi > 0 then weapons[wi] else nil,
		})
	end
	return out
end

-- Everything but the snapshot data (one remote reply). Tops and events go
-- packed in buffers (see packTops / packEvents); Replay.unpackMeta undoes it.
function Replay.meta(d: Data, maxChunkBytes: number?): { [string]: any }
	local sizes = {}
	for i, s in d.snaps do
		sizes[i] = buffer.len(s)
	end
	-- colony table with string keys (survive remotes)
	local cols = {}
	for id, c in d.colonies do
		cols[tostring(id)] = { id = c.id, name = c.name, color = c.color }
	end
	local evBuf, weapons = Replay.packEvents(d.events)
	return {
		version = d.version,
		id = d.id,
		width = d.width,
		height = d.height,
		landTiles = d.landTiles,
		keyEvery = d.keyEvery,
		interval = d.interval,
		duration = d.duration,
		times = d.times,
		keys = d.keys,
		sizes = sizes,
		tops = Replay.packTops(d.tops),
		events = evBuf,
		weapons = weapons,
		colonies = cols,
		winner = d.winner,
		winners = d.winners,
		chunks = Replay.chunks(d, maxChunkBytes),
	}
end

-- Client side: meta.tops / meta.events back to tables, colonies keyed by number.
function Replay.unpackMeta(meta: any): any
	local m = table.clone(meta)
	m.tops = if type(meta.tops) == "buffer" then Replay.unpackTops(meta.tops) else {}
	m.events = if type(meta.events) == "buffer" then Replay.unpackEvents(meta.events, meta.weapons or {}) else {}
	local cols = {}
	for k, c in meta.colonies or {} do
		local id = tonumber(k)
		if id then
			cols[id] = c
		end
	end
	m.colonies = cols
	return m
end

-- Consecutive snapshot ranges { first, last } of at most maxBytes each
-- (a lone snapshot bigger than that is a chunk of its own).
function Replay.chunks(d: Data, maxBytes: number?): { { number } }
	local cap = maxBytes or 200 * 1024
	local out = {}
	local first, size = 1, 2
	for i, s in d.snaps do
		local len = buffer.len(s) + 4
		if i > first and size + len > cap then
			table.insert(out, { first, i - 1 })
			first, size = i, 2
		end
		size += len
	end
	if #d.snaps >= first then
		table.insert(out, { first, #d.snaps })
	end
	return out
end

-- Chunk buffer: u16 count, count x u32 length, then the snapshot bytes.
function Replay.packChunk(d: Data, first: number, last: number): buffer
	local total = 2
	for i = first, last do
		total += 4 + buffer.len(d.snaps[i])
	end
	local b = buffer.create(total)
	buffer.writeu16(b, 0, last - first + 1)
	local o = 2
	for i = first, last do
		buffer.writeu32(b, o, buffer.len(d.snaps[i]))
		o += 4
	end
	for i = first, last do
		local s = d.snaps[i]
		buffer.copy(b, o, s, 0, buffer.len(s))
		o += buffer.len(s)
	end
	return b
end

function Replay.unpackChunk(b: buffer): { buffer }
	local count = buffer.readu16(b, 0)
	local out = {}
	local o = 2 + count * 4
	for k = 0, count - 1 do
		local len = buffer.readu32(b, 2 + k * 4)
		local s = buffer.create(len)
		buffer.copy(s, 0, b, o, len)
		o += len
		out[k + 1] = s
	end
	return out
end

----------------------------------------------------------------------------
-- Cursor (client): the grid at any snapshot index

local Cursor = {}
Cursor.__index = Cursor
Replay.Cursor = Cursor

-- snaps: { [index]: buffer } (may fill in over time), keys: key flags.
function Cursor.new(width: number, height: number, snaps: { buffer }, keys: { boolean })
	local self = setmetatable({}, Cursor) :: any
	self.n = width * height
	self.grid = buffer.create(self.n)
	self.snaps = snaps
	self.keys = keys
	self.index = 0 -- snapshot the grid holds (0 = none)
	return self
end

-- The highest index <= i whose data (and everything back to its key) is
-- loaded, or 0.
function Cursor.loadedUpTo(self: any, i: number): number
	local k = 0
	for j = 1, i do
		if self.snaps[j] == nil then
			break
		end
		k = j
	end
	return k
end

-- Move to snapshot i; returns the grid (shared, mutated by later seeks) or
-- nil if that snapshot is not loaded yet.
function Cursor.seek(self: any, i: number): buffer?
	if i == self.index then
		return self.grid
	end
	if self.snaps[i] == nil then
		return nil
	end
	local start
	if i > self.index and self.index > 0 then
		start = self.index + 1
		for j = self.index + 1, i do
			if self.keys[j] then
				start = j
			end
		end
	else
		start = i
		while start > 1 and not self.keys[start] do
			start -= 1
		end
	end
	for j = start, i do
		if self.snaps[j] == nil then
			return nil
		end
	end
	for j = start, i do
		if self.keys[j] then
			Replay.decodeKey(self.snaps[j], self.n, self.grid)
		else
			Replay.applyDelta(self.grid, self.snaps[j])
		end
	end
	self.index = i
	return self.grid
end

-- Index of the last snapshot taken at or before game time t (>= 1).
function Replay.indexAt(times: { number }, t: number): number
	local lo, hi = 1, #times
	if hi == 0 then
		return 0
	end
	while lo < hi do
		local mid = (lo + hi + 1) // 2
		if times[mid] <= t then
			lo = mid
		else
			hi = mid - 1
		end
	end
	return lo
end

return Replay
