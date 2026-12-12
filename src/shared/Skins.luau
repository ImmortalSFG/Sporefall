--!strict
-- Territory skins and border effects (Phase 6). Cosmetic only: they change
-- how a colony's land is drawn on the map and nothing else.
--
-- A skin paints a pattern or a big pixel-art picture over a colony's whole
-- interior, laid out in WORLD tile coordinates (so neighbouring tiles line up
-- into one big picture and every client sees the same thing). The terrain
-- still shows faintly through it. Border effects recolour the colony's edge
-- tiles; "glow" and "rainbow" are animated (they take a time argument).
--
-- Pure and headless (no Roblox APIs), tested by tests/skins_test.luau:
--   Skins.color(skinId, x, y, baseR, baseG, baseB, colR, colG, colB) -> r, g, b
--   Skins.border(effectId, x, y, t, baseR, baseG, baseB, colR, colG, colB) -> r, g, b
--   Skins.slotAt(skinId, x, y) -> string     the palette letter of a tile ("." = plain)
--   Skins.isAnimated(effectId) -> boolean
--   Skins.effectWidth(effectId) -> number    edge thickness in tiles (thick = 2)
--   Skins.previewSpan(skinId) -> number      world tiles a preview square should cover
--   Skins.get(id) -> item?                   catalog entry (skin or effect)
--   Skins.SkinOrder / Skins.EffectOrder      ids in shop order
-- Robux ids for each item live in Config.Skins.Items (0 = not set up).

local Skins = {}

export type Item = {
	id: string,
	name: string,
	kind: string, -- "skin" | "effect"
	blurb: string,
	free: boolean?, -- owned by everyone
	robux: number, -- display price only (the real price comes from the pass / product)
	pattern: ((x: number, y: number) -> string)?,
	image: { string }?,
	scale: number?, -- tiles per image pixel
}

-- How strongly a skin covers the terrain (1 = solid). Plain interior keeps the
-- map's normal wash so "." pixels look like an ordinary colony.
Skins.SKIN_ALPHA = 0.8
Skins.PLAIN_ALPHA = 0.45

----------------------------------------------------------------------------
-- Palette letters. Lower case letters derived from the colony colour, so
-- a skin always reads as "that colony"; the rest are fixed colours.
--   c colony   d dark colony   l light colony   k ink   w bone white
--   r red      m deep red      y gold           o dark gold
--   g green    b blue          p pink
local FIXED: { [string]: { number } } = {
	k = { 18, 14, 24 },
	w = { 245, 240, 228 },
	r = { 235, 45, 75 },
	m = { 120, 12, 40 },
	y = { 255, 205, 50 },
	o = { 170, 110, 20 },
	g = { 60, 220, 110 },
	b = { 60, 140, 255 },
	p = { 255, 140, 190 },
}

local function slotRGB(s: string, cr: number, cg: number, cb: number): (number, number, number)
	if s == "c" then
		return cr, cg, cb
	elseif s == "d" then
		return cr * 0.45, cg * 0.45, cb * 0.45
	elseif s == "l" then
		return cr + (255 - cr) * 0.55, cg + (255 - cg) * 0.55, cb + (255 - cb) * 0.55
	end
	local f = FIXED[s]
	if f then
		return f[1], f[2], f[3]
	end
	return cr, cg, cb
end
Skins.slotRGB = slotRGB

-- Deterministic integer hash of a tile (no math.random: same picture everywhere).
local function hash(x: number, y: number): number
	local h = (x * 92821 + y * 68917 + 12345) % 2147483647
	h = (h * 48271) % 2147483647
	h = (h * 48271) % 2147483647
	return h
end
Skins.hash = hash

----------------------------------------------------------------------------
-- Tiling patterns: (x, y) -> palette letter.

local function stripes(x: number, y: number): string
	return if ((x + y) // 5) % 2 == 0 then "c" else "d"
end

local function checker(x: number, y: number): string
	return if ((x // 8) + (y // 8)) % 2 == 0 then "l" else "d"
end

local function polka(x: number, y: number): string
	-- spore dots on a staggered 12-tile grid
	local row = y // 12
	local cx = (x + (if row % 2 == 1 then 6 else 0)) % 12 - 6
	local cy = y % 12 - 6
	local r2 = cx * cx + cy * cy
	if r2 <= 6 then
		return "w"
	elseif r2 <= 12 then
		return "l"
	end
	return "c"
end

local HEX_W, HEX_H = 14, 12
local function hexnet(x: number, y: number): string
	-- mycelium net: edges of a hexagonal cell lattice (two offset sub-grids)
	local best, second = math.huge, math.huge
	for sub = 0, 1 do
		local ox, oy = sub * HEX_W / 2, sub * HEX_H / 2
		local i0, j0 = (x - ox) // HEX_W, (y - oy) // HEX_H
		for di = 0, 1 do
			for dj = 0, 1 do
				local dx = x - (ox + (i0 + di) * HEX_W)
				local dy = y - (oy + (j0 + dj) * HEX_H)
				local d = math.sqrt(dx * dx + dy * dy)
				if d < best then
					best, second = d, best
				elseif d < second then
					second = d
				end
			end
		end
	end
	local gap = second - best
	if gap < 1.1 then
		return "l"
	elseif best < 1.5 then
		return "w" -- a node in each cell
	end
	return if gap < 2.4 then "c" else "d"
end

local function waves(x: number, y: number): string
	local yy = y + math.floor(3 * math.sin(x / 6) + 0.5)
	local band = (yy // 4) % 3
	return if band == 0 then "d" elseif band == 1 then "c" else "l"
end

local function camo(x: number, y: number): string
	local a = hash(x // 9, y // 9) % 4
	local b = hash((x + 4) // 5 + 7000, (y + 2) // 5) % 4
	local v = (a * 2 + b) % 4
	return if v == 0 then "k" elseif v == 1 then "d" elseif v == 2 then "c" else "o"
end

local function stars(x: number, y: number): string
	local cellX, cellY = x // 16, y // 16
	local hsh = hash(cellX, cellY)
	local sx = cellX * 16 + 3 + hsh % 10
	local sy = cellY * 16 + 3 + (hsh // 16) % 10
	local dx, dy = math.abs(x - sx), math.abs(y - sy)
	if (dx == 0 and dy <= 2) or (dy == 0 and dx <= 2) or (dx == 1 and dy == 1) then
		return "y"
	end
	if hash(x, y) % 97 == 0 then
		return "w" -- far-off specks
	end
	return "d"
end

local function zigzag(x: number, y: number): string
	local zig = math.abs((x % 12) - 6)
	return if ((y + zig) // 4) % 2 == 0 then "c" else "l"
end


----------------------------------------------------------------------------
-- Seamless tilings (phase 6, batch 2): each is periodic in x and y, so the
-- motif interlocks with its neighbours and repeats forever without seams.

local function bricks(x: number, y: number): string
	-- running bond: 12 x 6 bricks, every other row shifted half a brick
	local row = y // 6
	local bx = (x + (if row % 2 == 1 then 6 else 0)) % 12
	if y % 6 == 0 or bx == 0 then
		return "k"
	end
	return if (y % 6 == 1 or bx == 1) then "l" else "c"
end

local function herringbone(x: number, y: number): string
	-- slats that lean one way in even columns and the other way in odd ones,
	-- meeting in chevrons (period 16 x 6)
	local col = x // 8
	local xx = x % 8
	if xx == 0 then
		return "k"
	end
	local v = (if col % 2 == 0 then xx else 8 - xx) + y
	local m = v % 6
	return if m == 0 then "k" elseif m < 3 then "l" else "c"
end

local function scales(x: number, y: number): string
	-- overlapping cap scales: round scales on a staggered 10 x 5 grid; each
	-- row lies over the row above it, so only the top arc of a scale shows
	local row = y // 5
	for k = 2, 0, -1 do
		local r = row + k
		local cx = (x + (if r % 2 == 1 then 5 else 0)) % 10 - 5
		local cy = y - r * 5
		local d = math.sqrt(cx * cx + cy * cy)
		if d <= 6.5 then
			if d > 5.5 then
				return "k"
			end
			return if d > 4.5 then "l" elseif d > 2.5 then "c" else "d"
		end
	end
	return "d"
end

local function weave(x: number, y: number): string
	-- basket weave: 8 x 8 blocks of three slats, alternating direction
	local horizontal = ((x // 8) + (y // 8)) % 2 == 0
	local a = if horizontal then y % 8 else x % 8
	if a == 0 or a == 7 then
		return "k"
	end
	local b = if horizontal then x % 8 else y % 8
	if b == 0 then
		return "d"
	end
	return if a % 2 == 1 then "l" else "c"
end

local function argyle(x: number, y: number): string
	-- diamonds on a 16 x 16 lattice with thin crossing over-lines
	local dx = math.abs(x % 16 - 8)
	local dy = math.abs(y % 16 - 8)
	if (x + y) % 16 == 0 or (x - y) % 16 == 0 then
		return "w"
	end
	return if dx + dy < 8 then "c" else "d"
end

local function meander(x: number, y: number): string
	-- interlocking key fret (a classic border key, repeated as a field)
	local t = {
		"kkkkkkkkkk",
		"k........k",
		"k.kkkkkk.k",
		"k.k....k.k",
		"k.k.kk.k.k",
		"k.k.k..k.k",
		"k.k.kkkk.k",
		"k.k......k",
		"k.kkkkkkkk",
		"k.........",
	}
	local ch = string.sub(t[y % 10 + 1], x % 10 + 1, x % 10 + 1)
	return if ch == "k" then "l" else "d"
end

local function plaid(x: number, y: number): string
	-- tartan: crossing bands of different widths (period 24)
	local function band(v: number): number
		local m = v % 24
		return if m < 6 then 2 elseif m < 8 then 0 elseif m < 10 then 1 elseif m < 12 then 0 else 0
	end
	local a, b = band(x), band(y)
	local s = a + b
	if (a == 1 or b == 1) and (x + y) % 2 == 0 then
		return "y"
	end
	return if s >= 4 then "k" elseif s >= 2 then "d" elseif s == 1 then "l" else "c"
end

local function quatrefoil(x: number, y: number): string
	-- four-lobed rings that share their edges with the next cell (period 14)
	local cx, cy = x % 14 - 7, y % 14 - 7
	local best = math.huge
	for _, o in { { 0, -3 }, { 0, 3 }, { -3, 0 }, { 3, 0 } } do
		local ddx, ddy = cx - o[1], cy - o[2]
		best = math.min(best, math.sqrt(ddx * ddx + ddy * ddy))
	end
	if best >= 3 and best < 4.2 then
		return "l"
	end
	return if best < 3 then "c" else "d"
end

local function rings(x: number, y: number): string
	-- interlocking chain rings: two offset ring grids (period 12)
	local function ring(ox: number, oy: number): boolean
		local dx = (x - ox) % 12 - 6
		local dy = (y - oy) % 12 - 6
		local d = math.sqrt(dx * dx + dy * dy)
		return d >= 4 and d < 5.6
	end
	local a, b = ring(0, 0), ring(6, 6)
	if a and b then
		return if (x + y) % 2 == 0 then "w" else "l"
	elseif a then
		return "l"
	elseif b then
		return "y"
	end
	return "d"
end

local function triangles(x: number, y: number): string
	-- tessellated up / down triangles in rows (period 12 x 10)
	local row = y // 10
	local yy = y % 10
	local xx = (x + (if row % 2 == 1 then 6 else 0)) % 12
	local half = yy * 6 // 10
	local up = math.abs(xx - 6) <= half
	if math.abs(math.abs(xx - 6) - half) == 0 or yy == 9 then
		return "k"
	end
	return if up then "c" else "l"
end

local function jigsawCell(x: number, y: number): number
	-- which checker colour (0/1) a tile belongs to, with round tabs poking
	-- from each cell into its right and lower neighbours
	local px, py = x // 16, y // 16
	local function inTab(ax: number, ay: number): boolean
		local ddx, ddy = x - ax, y - ay
		return ddx * ddx + ddy * ddy <= 9
	end
	-- tab across the left edge comes from the cell on the left; across the top from above
	if inTab(px * 16, py * 16 + 8) then
		return (px - 1 + py) % 2
	elseif inTab(px * 16 + 16, py * 16 + 8) then
		return (px + py) % 2
	elseif inTab(px * 16 + 8, py * 16) then
		return (px + py - 1) % 2
	elseif inTab(px * 16 + 8, py * 16 + 16) then
		return (px + py) % 2
	end
	return (px + py) % 2
end

local function jigsaw(x: number, y: number): string
	-- puzzle pieces: checkered cells whose round tabs lock into their neighbours
	local c = jigsawCell(x, y)
	if c ~= jigsawCell(x + 1, y) or c ~= jigsawCell(x, y + 1) then
		return "k"
	end
	return if c == 0 then "c" else "l"
end

----------------------------------------------------------------------------
-- Pixel art (16 x 16, one letter per pixel, "." = plain colony wash).

local GRIN = {
	".....dddddd.....",
	"...ddccccccdd...",
	"..dcwwccccccwd..",
	".dcwwwccccccwwd.",
	"dccccccwwccccccd",
	"dcwwccccccccwwcd",
	"dddddddddddddddd",
	"...llllllllll...",
	"..llkkllllkkll..",
	"..llkkllllkkll..",
	"..llllllllllll..",
	"..lkllllllllkl..",
	"..llkkkkkkkkll..",
	"..lllkwwwwklll..",
	"...llllllllll...",
	"....dddddddd....",
}

local SKULL = {
	"....wwwwwwww....",
	"..wwwwwwwwwwww..",
	".wwwwwwwwwwwwww.",
	".wwwwwwwwwwwwww.",
	".wwkkkwwwwkkkww.",
	".wkkkkkwwkkkkkw.",
	".wkkkkkwwkkkkkw.",
	".wwkkkwwwwkkkww.",
	"..wwwwwkkwwwww..",
	"...wwwwkkwwww...",
	"...wwwwwwwwww...",
	"....wkwkwkwkw...",
	"....wkwkwkwkw...",
	".....wwwwwww....",
	"..c..........c..",
	".c.c........c.c.",
}

local HEART = {
	"................",
	"..mmmm....mmmm..",
	".mrrrrm..mrrrrm.",
	"mrrwwrrmmrrrrrrm",
	"mrwwrrrrrrrrrrrm",
	"mrrrrrrrrrrrrrrm",
	"mrrrrrrrrrrrrrrm",
	".mrrrrrrrrrrrrm.",
	"..mrrrrrrrrrrm..",
	"...mrrrrrrrrm...",
	"....mrrrrrrm....",
	".....mrrrrm.....",
	"......mrrm......",
	".......mm.......",
	"................",
	"................",
}

local CROWN = {
	"................",
	".y.....yy.....y.",
	"yoy...yooy...yoy",
	".y.....yy.....y.",
	".yy...yyyy...yy.",
	".yyy.yyyyyy.yyy.",
	".yyyyyyyyyyyyyy.",
	".yyyyyyyyyyyyyy.",
	".yyrryyggyybbyy.",
	".yyrryyggyybbyy.",
	".yyyyyyyyyyyyyy.",
	".oooooooooooooo.",
	".yyyyyyyyyyyyyy.",
	"................",
	"................",
	"................",
}

----------------------------------------------------------------------------
-- Catalog

local SKIN_LIST: { Item } = {
	{ id = "stripes", name = "SPORE STRIPES", kind = "skin", blurb = "Diagonal bands", free = true, robux = 0, pattern = stripes },
	{ id = "checker", name = "CHECKERCAP", kind = "skin", blurb = "Big checkerboard", robux = 49, pattern = checker },
	{ id = "polka", name = "POLKA SPORES", kind = "skin", blurb = "Staggered spore dots", robux = 49, pattern = polka },
	{ id = "hexnet", name = "HEX MYCELIUM", kind = "skin", blurb = "Glowing hyphae net", robux = 79, pattern = hexnet },
	{ id = "waves", name = "TIDEFUNGUS", kind = "skin", blurb = "Rolling waves", robux = 49, pattern = waves },
	{ id = "camo", name = "LICHEN CAMO", kind = "skin", blurb = "Blotchy camouflage", robux = 79, pattern = camo },
	{ id = "stars", name = "NIGHT BLOOM", kind = "skin", blurb = "Gold stars on a night sky", robux = 79, pattern = stars },
	{ id = "zigzag", name = "ZIGZAG GILLS", kind = "skin", blurb = "Sharp chevrons", robux = 49, pattern = zigzag },
	{ id = "bricks", name = "ROOT BRICKS", kind = "skin", blurb = "Running-bond brickwork", robux = 49, pattern = bricks },
	{ id = "herring", name = "HERRINGBONE", kind = "skin", blurb = "Interlocking zig-zag slats", robux = 79, pattern = herringbone },
	{ id = "scales", name = "CAP SCALES", kind = "skin", blurb = "Overlapping scales", robux = 79, pattern = scales },
	{ id = "weave", name = "BASKET WEAVE", kind = "skin", blurb = "Woven hyphae strands", robux = 49, pattern = weave },
	{ id = "argyle", name = "ARGYLE", kind = "skin", blurb = "Diamonds and over-lines", robux = 79, pattern = argyle },
	{ id = "meander", name = "KEY FRET", kind = "skin", blurb = "Endless interlocking key", robux = 99, pattern = meander },
	{ id = "plaid", name = "MOSS TARTAN", kind = "skin", blurb = "Crossing tartan bands", robux = 79, pattern = plaid },
	{ id = "quatre", name = "QUATREFOIL", kind = "skin", blurb = "Four-lobed lattice", robux = 99, pattern = quatrefoil },
	{ id = "rings", name = "CHAIN RINGS", kind = "skin", blurb = "Linked rings", robux = 99, pattern = rings },
	{ id = "tri", name = "TRI-TILE", kind = "skin", blurb = "Tessellated triangles", robux = 49, pattern = triangles },
	{ id = "jigsaw", name = "JIGSAW", kind = "skin", blurb = "Locking puzzle pieces", robux = 99, pattern = jigsaw },
	{ id = "grin", name = "GRINNING CAP", kind = "skin", blurb = "A huge grinning mushroom", robux = 149, image = GRIN, scale = 6 },
	{ id = "skull", name = "SPORE SKULL", kind = "skin", blurb = "Skulls and drifting spores", robux = 149, image = SKULL, scale = 6 },
	{ id = "heart", name = "BIG HEART", kind = "skin", blurb = "Spread the love", robux = 99, image = HEART, scale = 6 },
	{ id = "crown", name = "FUNGAL CROWN", kind = "skin", blurb = "Jewelled gold crowns", robux = 199, image = CROWN, scale = 6 },
}

local EFFECT_LIST: { Item } = {
	{ id = "dashed", name = "DASHED EDGE", kind = "effect", blurb = "Marching dashes", free = true, robux = 0 },
	{ id = "thick", name = "THICK RIND", kind = "effect", blurb = "Double-width border", robux = 49 },
	{ id = "glow", name = "PULSE GLOW", kind = "effect", blurb = "Border breathes with light", robux = 99 },
	{ id = "rainbow", name = "RAINBOW EDGE", kind = "effect", blurb = "Colour-cycling border", robux = 149 },
}

local byId: { [string]: Item } = {}
Skins.SkinOrder = {} :: { string }
Skins.EffectOrder = {} :: { string }
for _, it in SKIN_LIST do
	byId[it.id] = it
	table.insert(Skins.SkinOrder, it.id)
end
for _, it in EFFECT_LIST do
	byId[it.id] = it
	table.insert(Skins.EffectOrder, it.id)
end

function Skins.get(id: string?): Item?
	return if id then byId[id] else nil
end

function Skins.isSkin(id: string?): boolean
	local it = Skins.get(id)
	return it ~= nil and it.kind == "skin"
end

function Skins.isEffect(id: string?): boolean
	local it = Skins.get(id)
	return it ~= nil and it.kind == "effect"
end

-- Image size (tiles) of one repeat: picture plus nothing (the art has its own margin).
function Skins.previewSpan(id: string): number
	local it = byId[id]
	if it and it.image then
		return #it.image[1] * (it.scale or 6)
	end
	return 48
end

function Skins.slotAt(id: string, x: number, y: number): string
	local it = byId[id]
	if not it then
		return "."
	end
	local pat = it.pattern
	if pat then
		return pat(x, y)
	end
	local img = it.image
	if img then
		local s = it.scale or 6
		local iw, ih = #img[1], #img
		local px = (x // s) % iw
		local py = (y // s) % ih
		return string.sub(img[py + 1], px + 1, px + 1)
	end
	return "."
end

local function blend(br: number, bg: number, bb: number, r: number, g: number, b: number, a: number): (number, number, number)
	return br + (r - br) * a, bg + (g - bg) * a, bb + (b - bb) * a
end

function Skins.color(
	id: string,
	x: number,
	y: number,
	br: number,
	bg: number,
	bb: number,
	cr: number,
	cg: number,
	cb: number
): (number, number, number)
	local s = Skins.slotAt(id, x, y)
	if s == "." then
		return blend(br, bg, bb, cr, cg, cb, Skins.PLAIN_ALPHA)
	end
	local r, g, b = slotRGB(s, cr, cg, cb)
	return blend(br, bg, bb, r, g, b, Skins.SKIN_ALPHA)
end

----------------------------------------------------------------------------
-- Border effects

local ANIMATED: { [string]: boolean } = { glow = true, rainbow = true }

function Skins.isAnimated(id: string?): boolean
	return id ~= nil and ANIMATED[id] == true
end

function Skins.effectWidth(id: string?): number
	return if id == "thick" then 2 else 1
end

local function hsv(h: number, s: number, v: number): (number, number, number)
	local i = math.floor(h * 6)
	local f = h * 6 - i
	local p, q, t = v * (1 - s), v * (1 - f * s), v * (1 - (1 - f) * s)
	i %= 6
	local r, g, b
	if i == 0 then
		r, g, b = v, t, p
	elseif i == 1 then
		r, g, b = q, v, p
	elseif i == 2 then
		r, g, b = p, v, t
	elseif i == 3 then
		r, g, b = p, q, v
	elseif i == 4 then
		r, g, b = t, p, v
	else
		r, g, b = v, p, q
	end
	return r * 255, g * 255, b * 255
end
Skins.hsv = hsv

function Skins.border(
	id: string,
	x: number,
	y: number,
	t: number,
	br: number,
	bg: number,
	bb: number,
	cr: number,
	cg: number,
	cb: number
): (number, number, number)
	if id == "glow" then
		local k = 0.5 + 0.5 * math.sin(t * 4 + (x + y) * 0.05)
		local m = 0.15 + 0.6 * k
		return cr + (255 - cr) * m, cg + (255 - cg) * m, cb + (255 - cb) * m
	elseif id == "rainbow" then
		return hsv(((x + y) / 48 + t * 0.35) % 1, 0.8, 1)
	elseif id == "dashed" then
		if ((x + y) // 3) % 2 == 0 then
			return cr + (255 - cr) * 0.6, cg + (255 - cg) * 0.6, cb + (255 - cb) * 0.6
		end
		return blend(br, bg, bb, cr * 0.35, cg * 0.35, cb * 0.35, 0.9)
	elseif id == "thick" then
		return blend(br, bg, bb, cr, cg, cb, 1)
	end
	return blend(br, bg, bb, cr, cg, cb, 0.95)
end

-- Validate the art once at load: a bad row would draw garbage, so fail loudly.
for _, it in SKIN_LIST do
	local img = it.image
	if img then
		for k, row in img do
			assert(#row == #img[1], "Skins: " .. it.id .. " row " .. k .. " has the wrong width")
		end
	end
end

return Skins
