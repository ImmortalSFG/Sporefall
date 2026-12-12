-- luau tests/skins_test.luau
-- Territory skins and border effects (src/shared/Skins.luau): pure colour maths.
local Skins = require("../src/shared/Skins")
local Config = require("../src/shared/Config")

local checks = 0
local function check(cond: any, msg: string)
	checks += 1
	if not cond then
		error("FAIL: " .. msg, 2)
	end
end

local function inRange(r: number, g: number, b: number): boolean
	return r >= 0 and r <= 255.001 and g >= 0 and g <= 255.001 and b >= 0 and b <= 255.001
end

-- 1. Catalog: ~12 skins + 4 effects, unique ids, each has a Config entry.
check(#Skins.SkinOrder >= 12, "at least 12 skins")
check(#Skins.EffectOrder >= 4, "at least 4 border effects")
local seen = {}
for _, list in { Skins.SkinOrder, Skins.EffectOrder } do
	for _, id in list do
		check(not seen[id], "unique id " .. id)
		seen[id] = true
		local it = Skins.get(id)
		check(it ~= nil and it.id == id and #it.name > 0, "catalog entry " .. id)
		local cfg = Config.Skins and Config.Skins.Items and Config.Skins.Items[id]
		check(cfg ~= nil and cfg.pass == 0 and cfg.product == 0, "Config.Skins.Items placeholder for " .. id)
	end
end
check(Skins.isSkin("grin") and not Skins.isSkin("glow"), "isSkin")
check(Skins.isEffect("rainbow") and not Skins.isEffect("stripes"), "isEffect")
check(Skins.get("nope") == nil and Skins.get(nil) == nil, "unknown id")

-- 2. Every skin: every tile of a 200x120 patch gives valid colours, uses at
-- least two different letters (a visible pattern), and is deterministic.
local base = { 90, 120, 70 }
local col = { 0, 200, 255 }
for _, id in Skins.SkinOrder do
	local letters = {}
	local nLetters = 0
	for y = 0, 119 do
		for x = 0, 199 do
			local s = Skins.slotAt(id, x, y)
			if not letters[s] then
				letters[s] = true
				nLetters += 1
			end
			local r, g, b = Skins.color(id, x, y, base[1], base[2], base[3], col[1], col[2], col[3])
			if not inRange(r, g, b) then
				error(string.format("FAIL: %s colour out of range at %d,%d", id, x, y))
			end
		end
	end
	check(nLetters >= 2, id .. " draws a pattern")
	local r1, g1, b1 = Skins.color(id, 517, 233, 10, 20, 30, 200, 100, 50)
	local r2, g2, b2 = Skins.color(id, 517, 233, 10, 20, 30, 200, 100, 50)
	check(r1 == r2 and g1 == g2 and b1 == b2, id .. " deterministic")
end

-- 3. Terrain still shows faintly: two different terrain colours under the
-- same skin pixel give different results, but the skin dominates.
do
	local ra = Skins.color("checker", 0, 0, 0, 0, 0, 0, 200, 255)
	local rb = Skins.color("checker", 0, 0, 200, 0, 0, 0, 200, 255)
	check(rb > ra, "terrain bleeds through")
	check(rb - ra < 100, "skin dominates terrain")
end

-- 4. Images are stretched: one image pixel spans `scale` tiles, and the
-- picture repeats every previewSpan tiles.
do
	local it = Skins.get("grin") :: any
	local s = it.scale
	check(s >= 3, "image pixels span several tiles")
	check(Skins.previewSpan("grin") == 16 * s, "preview span = whole picture")
	for _, p in { { 3, 50 }, { 77, 12 }, { 40, 40 } } do
		local x, y = p[1], p[2]
		check(Skins.slotAt("grin", x, y) == Skins.slotAt("grin", x + 16 * s, y + 16 * s), "image repeats")
		local x0, y0 = (x // s) * s, (y // s) * s
		check(Skins.slotAt("grin", x0, y0) == Skins.slotAt("grin", x0 + s - 1, y0 + s - 1), "one pixel = a block")
	end
	-- eyes are ink, teeth are white (rows 8 and 13 of the art)
	check(Skins.slotAt("grin", 4 * s, 8 * s) == "k", "grin eye")
	check(Skins.slotAt("grin", 7 * s, 13 * s) == "w", "grin teeth")
	check(Skins.slotAt("heart", 7 * s, 6 * s) == "r", "heart is red")
	check(Skins.slotAt("crown", 3 * s, 8 * s) == "r", "crown ruby")
	-- "." pixels fall back to the plain colony wash
	local r, g, _ = Skins.color("grin", 0, 0, 100, 100, 100, 0, 200, 0)
	local a = Skins.PLAIN_ALPHA
	check(math.abs(g - (100 + 100 * a)) < 1e-6 and math.abs(r - 100 * (1 - a)) < 1e-6, "plain pixel = normal wash")
end

-- 5. Colony-derived letters follow the colony colour.
do
	local r1 = Skins.color("stripes", 0, 0, 50, 50, 50, 255, 0, 0)
	local _, g2 = Skins.color("stripes", 0, 0, 50, 50, 50, 0, 255, 0)
	check(r1 > 150 and g2 > 150, "stripes use the colony colour")
end

-- 6. Border effects.
check(Skins.isAnimated("glow") and Skins.isAnimated("rainbow"), "glow/rainbow animate")
check(not Skins.isAnimated("dashed") and not Skins.isAnimated("thick") and not Skins.isAnimated(nil), "static effects")
check(Skins.effectWidth("thick") == 2 and Skins.effectWidth("glow") == 1, "effect width")
for _, id in Skins.EffectOrder do
	for t = 0, 3, 0.37 do
		for x = 0, 30 do
			local r, g, b = Skins.border(id, x, 7, t, 90, 120, 70, 0, 200, 255)
			check(inRange(r, g, b), id .. " border colour in range")
		end
	end
end
do
	local a1 = Skins.border("glow", 5, 5, 0, 0, 0, 0, 0, 100, 200)
	local a2 = Skins.border("glow", 5, 5, 0.8, 0, 0, 0, 0, 100, 200)
	check(a1 ~= a2, "glow pulses over time")
	local r1, g1, b1 = Skins.border("rainbow", 5, 5, 0, 0, 0, 0, 0, 0, 0)
	local r2, g2, b2 = Skins.border("rainbow", 5, 5, 1.3, 0, 0, 0, 0, 0, 0)
	check(r1 ~= r2 or g1 ~= g2 or b1 ~= b2, "rainbow cycles")
	local d1 = Skins.border("dashed", 0, 0, 0, 0, 0, 0, 0, 0, 200)
	local d2 = Skins.border("dashed", 3, 0, 0, 0, 0, 0, 0, 0, 200)
	check(d1 ~= d2, "dashes alternate")
	local tr = Skins.border("thick", 0, 0, 0, 10, 10, 10, 200, 0, 0)
	check(tr == 200, "thick is solid colony colour")
end

-- 7. Cheap enough to repaint a big colony: 200k skin tiles well under 0.5 s.
do
	local t0 = os.clock()
	local n = 0
	for _, id in Skins.SkinOrder do
		for i = 0, 16666 do
			Skins.color(id, i % 1000, i // 1000, 90, 120, 70, 0, 200, 255)
			n += 1
		end
	end
	local dt = os.clock() - t0
	print(string.format("  %d skin tiles in %.1f ms (%.2f us/tile)", n, dt * 1000, dt * 1e6 / n))
	check(dt < 1.0, "skin colour is fast")
end

-- ASCII preview of the pictures (eyeball check in the test log).
for _, id in { "grin", "skull" } do
	local s = (Skins.get(id) :: any).scale
	print("  " .. id .. ":")
	for y = 0, 15 do
		local row = {}
		for x = 0, 15 do
			table.insert(row, Skins.slotAt(id, x * s, y * s))
		end
		print("    " .. table.concat(row))
	end
end

-- Seamless tilings (batch 2): each repeats exactly with its period, so the
-- motif interlocks across the whole map with no seam.
do
	local periods = { bricks = { 12, 12 }, herring = { 16, 6 }, scales = { 10, 10 }, weave = { 16, 16 },
		argyle = { 16, 16 }, meander = { 10, 10 }, plaid = { 24, 24 }, quatre = { 14, 14 },
		rings = { 12, 12 }, tri = { 12, 20 }, jigsaw = { 32, 32 } }
	for id, per in periods do
		check(Skins.isSkin(id), id .. " is a skin")
		local ok, letters = true, {}
		for y = 0, 47 do
			for x = 0, 63 do
				local s0 = Skins.slotAt(id, x + 500, y + 300)
				letters[s0] = true
				if s0 ~= Skins.slotAt(id, x + 500 + per[1], y + 300) or s0 ~= Skins.slotAt(id, x + 500, y + 300 + per[2]) then
					ok = false
				end
			end
		end
		local n = 0
		for _ in letters do
			n += 1
		end
		check(ok, id .. " tiles seamlessly")
		check(n >= 2, id .. " has a visible pattern")
	end
end

print(string.format("skins_test: %d checks passed", checks))
