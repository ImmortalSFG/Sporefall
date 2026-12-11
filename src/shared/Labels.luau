--!strict
--!native
-- Sporefall colony name labels: where each colony's name (and spore count)
-- hovers on the map.
--
-- Pure Luau with no Roblox APIs (runs in the luau CLI, see
-- tests/labels_test.luau) and deterministic. Each label sits at the most
-- interior tile of the colony's LARGEST connected region (4-neighbour, wraps
-- east-west like the map): a BFS distance-to-border transform over that
-- region, take the maximum (an approximate pole of inaccessibility). Among
-- tied tiles the one nearest the centroid of the tied set wins (first in
-- BFS order on a further tie), so a long ridge puts the label in its middle.
--
-- Cost is bounded per call: `update(budgetTiles)` recomputes only a few
-- colonies (most changed first) until about budgetTiles tiles of work are
-- done, but refreshes every label's spore count every call.
--
--   local labels = Labels.new(sim)
--   labels:update()          -- default budget Labels.DefaultBudget
--   labels:list()            -- { { id, x, y, r, spores } } sorted by id
--
-- x, y are float tile coordinates (tile centre = index + 0.5), x in
-- [0, width). r is the interior distance in tiles (half the width of the
-- region at the label, at least 0.5): size the text by it.

local Labels = {}
Labels.__index = Labels

-- Tiles of work per update call by default (~ tiles BFS'd; each colony
-- recompute costs its tile count plus its largest region's tile count).
Labels.DefaultBudget = 60000
-- A colony whose size did not change is still recomputed after this many
-- update calls (its shape may have shifted).
Labels.RefreshCalls = 10

export type Label = { id: number, x: number, y: number, r: number, spores: number }

type Entry = {
	label: Label?,
	lastTiles: number, -- tile count when the label was last computed
	age: number, -- update calls since the label was last computed
}

export type LabelsState = typeof(setmetatable(
	{} :: {
		sim: any,
		entries: { [number]: Entry },
		seen: buffer,
		border: { number },
		stamp: number,
		queue: { number },
		lastWork: number,
		lastComputed: number,
	},
	Labels
))

function Labels.new(sim: any): LabelsState
	local n = sim.width * sim.height
	return setmetatable({
		sim = sim,
		entries = {},
		seen = buffer.create(n * 4), -- visit stamps (no clearing between runs)
		border = {}, -- border tiles of every region of the current colony
		stamp = 0,
		queue = {},
		lastWork = 0, -- tiles of work done by the last update
		lastComputed = 0, -- colonies recomputed by the last update
	}, Labels)
end

-- Recompute colony `id`'s label. Returns x, y, r and the tiles of work done.
local function compute(self: LabelsState, id: number, tileList: { number }): (number, number, number, number)
	local sim = self.sim
	local W: number = sim.width
	local N: number = W * sim.height
	local lastRow = N - W
	local owner: buffer = sim.owner
	local seen, q, bl = self.seen, self.queue, self.border

	-- 1. Connected regions: one BFS per unvisited tile; each region is a
	-- contiguous run of q, and its border tiles (a 4-neighbour that is not
	-- ours, or the map's top / bottom edge) a contiguous run of bl. Keep the
	-- largest region (first found on a tie).
	self.stamp += 2
	local cs = self.stamp - 1 -- region pass stamp
	local ds = self.stamp -- distance pass stamp
	local qn, bn = 0, 0
	local bestLen, bestB0, bestB1 = 0, 1, 0
	for _, t in tileList do
		if buffer.readu32(seen, t * 4) ~= cs then
			buffer.writeu32(seen, t * 4, cs)
			qn += 1
			q[qn] = t
			local start = qn
			local b0 = bn + 1
			local head = qn
			while head <= qn do
				local i = q[head]
				head += 1
				local x = i % W
				local own = 0
				local j = if x == 0 then i + W - 1 else i - 1
				if buffer.readu8(owner, j) == id then
					own += 1
					if buffer.readu32(seen, j * 4) ~= cs then
						buffer.writeu32(seen, j * 4, cs)
						qn += 1
						q[qn] = j
					end
				end
				j = if x == W - 1 then i - W + 1 else i + 1
				if buffer.readu8(owner, j) == id then
					own += 1
					if buffer.readu32(seen, j * 4) ~= cs then
						buffer.writeu32(seen, j * 4, cs)
						qn += 1
						q[qn] = j
					end
				end
				if i >= W then
					j = i - W
					if buffer.readu8(owner, j) == id then
						own += 1
						if buffer.readu32(seen, j * 4) ~= cs then
							buffer.writeu32(seen, j * 4, cs)
							qn += 1
							q[qn] = j
						end
					end
				end
				if i < lastRow then
					j = i + W
					if buffer.readu8(owner, j) == id then
						own += 1
						if buffer.readu32(seen, j * 4) ~= cs then
							buffer.writeu32(seen, j * 4, cs)
							qn += 1
							q[qn] = j
						end
					end
				end
				if own < 4 then
					bn += 1
					bl[bn] = i
				end
			end
			local len = qn - start + 1
			if len > bestLen then
				bestLen, bestB0, bestB1 = len, b0, bn
			end
		end
	end

	-- 2. Distance to the border inside the largest region, level by level:
	-- level 1 = its border tiles, each next level = unvisited neighbours of
	-- the last. Tiles past level 1 have all four neighbours in the region
	-- (else they would be border tiles), so they need no owner or edge check.
	local fn = 0
	for k = bestB0, bestB1 do
		local i = bl[k]
		buffer.writeu32(seen, i * 4, ds)
		fn += 1
		q[fn] = i
	end
	local levelStart, levelEnd = 1, fn
	-- Level 1: border tiles; neighbours may be foreign or off the map.
	for k = 1, levelEnd do
		local i = q[k]
		local x = i % W
		local j = if x == 0 then i + W - 1 else i - 1
		if buffer.readu8(owner, j) == id and buffer.readu32(seen, j * 4) ~= ds then
			buffer.writeu32(seen, j * 4, ds)
			fn += 1
			q[fn] = j
		end
		j = if x == W - 1 then i - W + 1 else i + 1
		if buffer.readu8(owner, j) == id and buffer.readu32(seen, j * 4) ~= ds then
			buffer.writeu32(seen, j * 4, ds)
			fn += 1
			q[fn] = j
		end
		if i >= W then
			j = i - W
			if buffer.readu8(owner, j) == id and buffer.readu32(seen, j * 4) ~= ds then
				buffer.writeu32(seen, j * 4, ds)
				fn += 1
				q[fn] = j
			end
		end
		if i < lastRow then
			j = i + W
			if buffer.readu8(owner, j) == id and buffer.readu32(seen, j * 4) ~= ds then
				buffer.writeu32(seen, j * 4, ds)
				fn += 1
				q[fn] = j
			end
		end
	end
	local level = 1
	while fn > levelEnd do
		level += 1
		levelStart = levelEnd + 1
		local stop = fn
		levelEnd = stop
		for k = levelStart, stop do
			local i = q[k]
			local x = i % W
			local j = if x == 0 then i + W - 1 else i - 1
			if buffer.readu32(seen, j * 4) ~= ds then
				buffer.writeu32(seen, j * 4, ds)
				fn += 1
				q[fn] = j
			end
			j = if x == W - 1 then i - W + 1 else i + 1
			if buffer.readu32(seen, j * 4) ~= ds then
				buffer.writeu32(seen, j * 4, ds)
				fn += 1
				q[fn] = j
			end
			j = i - W
			if buffer.readu32(seen, j * 4) ~= ds then
				buffer.writeu32(seen, j * 4, ds)
				fn += 1
				q[fn] = j
			end
			j = i + W
			if buffer.readu32(seen, j * 4) ~= ds then
				buffer.writeu32(seen, j * 4, ds)
				fn += 1
				q[fn] = j
			end
		end
	end

	-- 3. The deepest level is q[levelStart..levelEnd]. Its centroid (x
	-- unwrapped around its first tile, for regions on the seam), then the
	-- deepest tile nearest that centroid (first in BFS order on a tie).
	local x0 = q[levelStart] % W
	local half = W // 2
	local sx, sy = 0, 0
	for k = levelStart, levelEnd do
		local i = q[k]
		sx += (i % W - x0 + half) % W - half
		sy += i // W
	end
	local cnt = levelEnd - levelStart + 1
	local cx, cy = sx / cnt, sy / cnt
	local best, bestD2 = q[levelStart], math.huge
	for k = levelStart, levelEnd do
		local i = q[k]
		local dx = (i % W - x0 + half) % W - half - cx
		local dy = i // W - cy
		local d2 = dx * dx + dy * dy
		if d2 < bestD2 then
			best, bestD2 = i, d2
		end
	end

	return best % W + 0.5, best // W + 0.5, level - 0.5, #tileList + bestLen
end

-- Recompute up to about `budgetTiles` tiles of work (default
-- Labels.DefaultBudget; math.huge recomputes every colony that needs it).
-- Priority: colonies without a label, then labels no longer on their own
-- land, then the biggest change in tile count (plus calls since the last
-- recompute). Always at least one colony per call if any needs it.
function Labels.update(self: LabelsState, budgetTiles: number?)
	local budget = budgetTiles or Labels.DefaultBudget
	local sim = self.sim
	local W = sim.width
	local entries = self.entries
	local live: { [number]: boolean } = {}
	local cands: { { id: number, pr: number, tiles: number } } = {}
	for id, p in sim.players do
		if p.alive and p.tiles > 0 then
			live[id] = true
			local e: Entry = entries[id] or { label = nil, lastTiles = 0, age = 0 }
			entries[id] = e
			e.age += 1
			local label = e.label
			local pr: number? = nil
			if not label then
				pr = 1e12 - p.tiles -- small new colonies first
			else
				label.spores = math.floor(p.spores)
				local li = math.floor(label.y) * W + math.floor(label.x)
				if sim:ownerAt(li) ~= id then
					pr = 1e9 + p.tiles
				else
					local dT = math.abs(p.tiles - e.lastTiles)
					if dT > 0 or e.age >= Labels.RefreshCalls then
						pr = dT + e.age
					end
				end
			end
			if pr then
				table.insert(cands, { id = id, pr = pr, tiles = p.tiles })
			end
		end
	end
	for id in entries do
		if not live[id] then
			entries[id] = nil
		end
	end

	table.sort(cands, function(a: { id: number, pr: number, tiles: number }, b: { id: number, pr: number, tiles: number }): boolean
		if a.pr ~= b.pr then
			return a.pr > b.pr
		end
		return a.id < b.id
	end)

	local work, computed = 0, 0
	for _, c in cands do
		if work >= budget then
			break
		end
		-- Estimated cost: the tile count plus (at most) as much again.
		if computed == 0 or work + c.tiles * 2 <= budget then
			local p = sim.players[c.id]
			local x, y, r, w = compute(self, c.id, p.tileList)
			local e = entries[c.id]
			local label = e.label
			if label then
				label.x, label.y, label.r = x, y, r
				label.spores = math.floor(p.spores)
			else
				e.label = { id = c.id, x = x, y = y, r = r, spores = math.floor(p.spores) }
			end
			e.lastTiles = p.tiles
			e.age = 0
			work += w
			computed += 1
		end
	end
	self.lastWork = work
	self.lastComputed = computed
end

-- Every current label, sorted by id: { id, x, y, r, spores }. Colonies that
-- are dead, have no tiles, or have not had a label computed yet are left out.
function Labels.list(self: LabelsState): { Label }
	local out: { Label } = {}
	local sim = self.sim
	for id, e in self.entries do
		local p = sim.players[id]
		local label = e.label
		if label and p and p.alive and p.tiles > 0 then
			table.insert(out, label)
		end
	end
	table.sort(out, function(a: Label, b: Label): boolean
		return a.id < b.id
	end)
	return out
end

return Labels
