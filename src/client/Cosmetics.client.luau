--!strict
-- Phase 6: territory skins and border effects, client side (cosmetic only).
--   * Hooks MapView's tile painter through MapBridge (skinOf / effectOf /
--     paintCosmetic) so every colony's equipped skin and border effect is drawn
--     on the map for everyone. Catalog and colour maths: src/shared/Skins.luau.
--   * Animated borders (glow, rainbow) and the thick rind are refreshed by a
--     row sweep: a band of rows per frame, only while some colony uses one, and
--     only the border tiles of those colonies are repainted.
--   * The COSMETICS locker / shop: a button in MapView's RightColumn opens a
--     panel with live previews, EQUIP and BUY buttons.
-- Remote: SporefallNet.Cosmetics (see src/server/CosmeticsServer.luau).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")
local AssetService = game:GetService("AssetService")
local MarketplaceService = game:GetService("MarketplaceService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local CFG = require(Shared:WaitForChild("Config")) :: any
local Skins = require(Shared:WaitForChild("Skins"))
local bridge = require(Shared:WaitForChild("MapBridge")) :: any
local net = ReplicatedStorage:WaitForChild("SporefallNet")
local remote = net:WaitForChild("Cosmetics", 60) :: RemoteEvent?
local playerGui = Players.LocalPlayer:WaitForChild("PlayerGui")

if not remote or (CFG.Skins and CFG.Skins.Enabled == false) then
	return
end
local Remote = remote :: RemoteEvent

----------------------------------------------------------------------------
-- 1. Map hook

local skinOf: { [number]: string } = {}
local effectOf: { [number]: string } = {}
local animT = 0 -- seconds, drives glow / rainbow

local function waitBridge()
	while not bridge.ready do
		task.wait(0.1)
	end
end

task.spawn(function()
	waitBridge()
	local W: number, H: number = bridge.width, bridge.height
	local ob: buffer = bridge.ownerBuf
	if typeof(ob) ~= "buffer" or type(bridge.markDirty) ~= "function" then
		warn("[Cosmetics] MapBridge has no ownerBuf / markDirty; skins disabled")
		return
	end
	local readu8 = buffer.readu8
	local OFF2 = { { -2, 0 }, { 2, 0 }, { 0, -2 }, { 0, 2 }, { -1, -1 }, { 1, -1 }, { -1, 1 }, { 1, 1 } }

	-- a tile within 2 steps of another owner (the thick rind's inner ring)
	local function nearEdge2(o: number, x: number, y: number): boolean
		for _, d in OFF2 do
			local ny = y + d[2]
			if ny >= 0 and ny < H and readu8(ob, ny * W + (x + d[1]) % W) ~= o then
				return true
			end
		end
		return false
	end

	local function edge4(o: number, i: number, x: number): boolean
		local l = readu8(ob, if x == 0 then i + W - 1 else i - 1)
		local r = readu8(ob, if x == W - 1 then i - W + 1 else i + 1)
		local u = if i >= W then readu8(ob, i - W) else o
		local d = if i + W < W * H then readu8(ob, i + W) else o
		return l ~= o or r ~= o or u ~= o or d ~= o
	end

	bridge.skinOf = skinOf
	bridge.effectOf = effectOf
	bridge.paintCosmetic = function(
		o: number,
		i: number,
		edge: boolean,
		a: number,
		br: number,
		bg: number,
		bb: number,
		cr: number,
		cg: number,
		cb: number
	): (number, number, number)
		local x, y = i % W, i // W
		local eff = effectOf[o]
		if eff and (edge or (eff == "thick" and nearEdge2(o, x, y))) then
			return Skins.border(eff, x, y, animT, br, bg, bb, cr, cg, cb)
		end
		local sk = skinOf[o]
		if sk and not edge then
			return Skins.color(sk, x, y, br, bg, bb, cr, cg, cb)
		end
		return br + (cr - br) * a, bg + (cg - bg) * a, bb + (cb - bb) * a
	end

	-- Repaint every tile of the given colonies (after a skin change).
	local function repaintOwners(set: { [number]: boolean })
		if next(set) == nil then
			return
		end
		local mark = bridge.markDirty
		for i = 0, W * H - 1 do
			if set[readu8(ob, i)] then
				mark(i)
			end
		end
	end
	bridge.repaintColonies = repaintOwners

	-- Row sweep for animated / thick borders.
	local sweepRow = 0
	RunService.Heartbeat:Connect(function(dt: number)
		animT += dt
		local anyAnim, anyThick = false, false
		for _, e in effectOf do
			if Skins.isAnimated(e) then
				anyAnim = true
			elseif e == "thick" then
				anyThick = true
			end
		end
		if not anyAnim and not anyThick then
			return
		end
		-- whole map ~4x a second when animating; every ~3 s for thick only
		local rows = if anyAnim then math.ceil(H / 15) else math.ceil(H / 180)
		local mark = bridge.markDirty
		local stop = math.min(sweepRow + rows, H) - 1
		for y = sweepRow, stop do
			local row = y * W
			for x = 0, W - 1 do
				local i = row + x
				local o = readu8(ob, i)
				local e = effectOf[o]
				if e then
					if edge4(o, i, x) then
						mark(i)
					elseif e == "thick" and nearEdge2(o, x, y) then
						mark(i)
					end
				end
			end
		end
		sweepRow = if stop + 1 >= H then 0 else stop + 1
	end)
end)

local function applyMap(m: any)
	if type(m) ~= "table" then
		return
	end
	local changed: { [number]: boolean } = {}
	local newSkin: { [number]: string } = {}
	local newFx: { [number]: string } = {}
	for k, v in m do
		local id = tonumber(k)
		if id and type(v) == "table" then
			if type(v.s) == "string" and Skins.isSkin(v.s) then
				newSkin[id] = v.s
			end
			if type(v.e) == "string" and Skins.isEffect(v.e) then
				newFx[id] = v.e
			end
		end
	end
	for id, s in skinOf do
		if newSkin[id] ~= s then
			changed[id] = true
		end
	end
	for id, s in newSkin do
		if skinOf[id] ~= s then
			changed[id] = true
		end
	end
	for id, e in effectOf do
		if newFx[id] ~= e then
			changed[id] = true
		end
	end
	for id, e in newFx do
		if effectOf[id] ~= e then
			changed[id] = true
		end
	end
	table.clear(skinOf)
	table.clear(effectOf)
	for id, s in newSkin do
		skinOf[id] = s
	end
	for id, e in newFx do
		effectOf[id] = e
	end
	if bridge.repaintColonies then
		bridge.repaintColonies(changed)
	end
end

----------------------------------------------------------------------------
-- 2. Locker state

local owned: { [string]: boolean } = {}
local mySkin: string? = nil
local myEffect: string? = nil
local refreshCards: () -> () = function() end

Remote.OnClientEvent:Connect(function(op: any, data: any)
	if op == "map" then
		applyMap(data)
	elseif op == "you" and type(data) == "table" then
		owned = if type(data.owned) == "table" then data.owned else {}
		mySkin = if type(data.skin) == "string" then data.skin else nil
		myEffect = if type(data.effect) == "string" then data.effect else nil
		refreshCards()
	end
end)
Remote:FireServer("hello")

----------------------------------------------------------------------------
-- 3. UI (neon-blue retro, like the rest of the HUD)

local function rgb(t: any, fallback: Color3): Color3
	return if type(t) == "table" then Color3.fromRGB(t[1], t[2], t[3]) else fallback
end
local PANEL = rgb(CFG.UiPanelColor, Color3.fromRGB(6, 10, 32))
local ACCENT = rgb(CFG.UiAccentColor, Color3.fromRGB(0, 240, 255))
local TEXT = rgb(CFG.UiTextColor, Color3.fromRGB(220, 250, 255))
local MUTED = rgb(CFG.UiMutedColor, Color3.fromRGB(120, 160, 215))
local GOOD = rgb(CFG.UiGoodColor, Color3.fromRGB(80, 255, 130))
local GOLD = rgb(CFG.UiGoldColor, Color3.fromRGB(255, 210, 70))
local STROKE = rgb(CFG.UiTextStrokeColor, Color3.fromRGB(0, 60, 160))
local FONT = (function()
	local ok, f = pcall(Font.fromEnum, Enum.Font.Arcade)
	return if ok then f else Font.fromEnum(Enum.Font.Code)
end)()
local QUICK = TweenInfo.new(0.16, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
local POP = TweenInfo.new(0.28, Enum.EasingStyle.Back, Enum.EasingDirection.Out)

local function corner(p: Instance, r: number)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, r)
	c.Parent = p
end
local function stroke(p: Instance, color: Color3, th: number): UIStroke
	local s = Instance.new("UIStroke")
	s.Color = color
	s.Thickness = th
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = p
	return s
end
local function label(parent: Instance, size: number, color: Color3, txt: string): TextLabel
	local l = Instance.new("TextLabel")
	l.BackgroundTransparency = 1
	l.FontFace = FONT
	l.TextSize = size
	l.TextColor3 = color
	l.TextStrokeColor3 = STROKE
	l.TextStrokeTransparency = 0.3
	l.Text = txt
	l.Parent = parent
	return l
end
local function button(parent: Instance, txt: string, color: Color3): TextButton
	local b = Instance.new("TextButton")
	b.AutoButtonColor = false
	b.BackgroundColor3 = PANEL
	b.BackgroundTransparency = 0.15
	b.FontFace = FONT
	b.TextSize = 14
	b.TextColor3 = color
	b.TextStrokeColor3 = STROKE
	b.TextStrokeTransparency = 0.3
	b.Text = txt
	corner(b, 6)
	local s = stroke(b, color, 1.5)
	b.MouseEnter:Connect(function()
		TweenService:Create(b, QUICK, { BackgroundTransparency = 0 }):Play()
		TweenService:Create(s, QUICK, { Thickness = 2.5 }):Play()
	end)
	b.MouseLeave:Connect(function()
		TweenService:Create(b, QUICK, { BackgroundTransparency = 0.15 }):Play()
		TweenService:Create(s, QUICK, { Thickness = 1.5 }):Play()
	end)
	b.Parent = parent
	return b
end

local screen = Instance.new("ScreenGui")
screen.Name = "SporefallCosmeticsGui"
screen.IgnoreGuiInset = true
screen.ResetOnSpawn = false
screen.DisplayOrder = 40
screen.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
screen.Enabled = false
screen.Parent = playerGui

local dim = Instance.new("TextButton") -- click outside to close
dim.Text = ""
dim.AutoButtonColor = false
dim.BackgroundColor3 = Color3.new(0, 0, 0)
dim.BackgroundTransparency = 1
dim.Size = UDim2.fromScale(1, 1)
dim.Parent = screen

local panel = Instance.new("Frame")
panel.Name = "Locker"
panel.AnchorPoint = Vector2.new(0.5, 0.5)
panel.Position = UDim2.fromScale(0.5, 0.5)
panel.Size = UDim2.fromOffset(660, 480)
panel.BackgroundColor3 = Color3.new(1, 1, 1)
panel.BackgroundTransparency = CFG.UiPanelTransparency or 0.1
panel.Active = true
panel.Parent = screen
corner(panel, 10)
do
	local g = Instance.new("UIGradient")
	g.Color = ColorSequence.new(PANEL, Color3.fromRGB(10, 22, 70))
	g.Rotation = 90
	g.Parent = panel
	local s = stroke(panel, Color3.new(1, 1, 1), 2)
	local sg = Instance.new("UIGradient")
	sg.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, ACCENT),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(70, 110, 255)),
	})
	sg.Rotation = 35
	sg.Parent = s
end
local panelScale = Instance.new("UIScale")
panelScale.Parent = panel

local title = label(panel, 26, ACCENT, "COSMETICS")
title.Position = UDim2.fromOffset(20, 12)
title.Size = UDim2.new(1, -40, 0, 30)
title.TextXAlignment = Enum.TextXAlignment.Left
local sub = label(panel, 11, MUTED, "Paint your whole territory. Everyone sees it. No gameplay effect.")
sub.Position = UDim2.fromOffset(20, 42)
sub.Size = UDim2.new(1, -40, 0, 14)
sub.TextXAlignment = Enum.TextXAlignment.Left

local close = button(panel, "X", ACCENT)
close.AnchorPoint = Vector2.new(1, 0)
close.Position = UDim2.new(1, -14, 0, 14)
close.Size = UDim2.fromOffset(32, 32)

local tabSkins = button(panel, "TERRITORY SKINS", ACCENT)
tabSkins.Position = UDim2.fromOffset(20, 66)
tabSkins.Size = UDim2.fromOffset(190, 30)
local tabFx = button(panel, "BORDER EFFECTS", ACCENT)
tabFx.Position = UDim2.fromOffset(218, 66)
tabFx.Size = UDim2.fromOffset(190, 30)

local scroll = Instance.new("ScrollingFrame")
scroll.BackgroundTransparency = 1
scroll.BorderSizePixel = 0
scroll.Position = UDim2.fromOffset(16, 106)
scroll.Size = UDim2.new(1, -32, 1, -120)
scroll.CanvasSize = UDim2.new()
scroll.AutomaticCanvasSize = Enum.AutomaticSize.Y
scroll.ScrollBarThickness = 6
scroll.ScrollBarImageColor3 = ACCENT
scroll.Parent = panel
do
	local grid = Instance.new("UIGridLayout")
	grid.CellSize = UDim2.fromOffset(146, 196)
	grid.CellPadding = UDim2.fromOffset(10, 10)
	grid.SortOrder = Enum.SortOrder.LayoutOrder
	grid.Parent = scroll
	local pad = Instance.new("UIPadding")
	pad.PaddingTop = UDim.new(0, 4)
	pad.PaddingLeft = UDim.new(0, 4)
	pad.Parent = scroll
end

-- Previews: a 48 x 48 EditableImage per card (falls back to a 16 x 16 frame grid).
local PV = 48
local function myColor(): (number, number, number)
	local id = if bridge.myId then bridge.myId() else nil
	if id and bridge.colorOf then
		local c: Color3 = bridge.colorOf(id)
		return c.R * 255, c.G * 255, c.B * 255
	end
	local c = CFG.LocalPlayerColor or { 0, 240, 255 }
	return c[1], c[2], c[3]
end
local function terrain(x: number, y: number): (number, number, number)
	local n = Skins.hash(x // 4, y // 4) % 24
	return 62 + n, 100 + n, 58 + n // 2
end

-- Colour of preview pixel (px, py) for an item (nil = "none" card of that kind).
local function previewPixel(
	kind: string,
	id: string?,
	px: number,
	py: number,
	cr: number,
	cg: number,
	cb: number
): (number, number, number)
	local br, bg, bb = terrain(px, py)
	if kind == "skin" then
		if not id then
			local a = Skins.PLAIN_ALPHA
			return br + (cr - br) * a, bg + (cg - bg) * a, bb + (cb - bb) * a
		end
		local span = Skins.previewSpan(id)
		return Skins.color(id, px * span // PV, py * span // PV, br, bg, bb, cr, cg, cb)
	end
	-- border effects: a round territory in the middle of the square
	local function inside(x: number, y: number): boolean
		local dx, dy = x - 23.5, y - 23.5
		return dx * dx + dy * dy <= 19 * 19
	end
	if not inside(px, py) then
		return br, bg, bb
	end
	local edge = not (inside(px - 1, py) and inside(px + 1, py) and inside(px, py - 1) and inside(px, py + 1))
	if id == "thick" and not edge then
		edge = not (inside(px - 2, py) and inside(px + 2, py) and inside(px, py - 2) and inside(px, py + 2))
	end
	if edge then
		if id then
			return Skins.border(id, px, py, animT, br, bg, bb, cr, cg, cb)
		end
		return br + (cr - br) * 0.95, bg + (cg - bg) * 0.95, bb + (cb - bb) * 0.95
	end
	local a = Skins.PLAIN_ALPHA
	return br + (cr - br) * a, bg + (cg - bg) * a, bb + (cb - bb) * a
end

type Preview = { draw: () -> () }
local function makePreview(parent: GuiObject, kind: string, id: string?): Preview
	local ok, img = pcall(function()
		return AssetService:CreateEditableImage({ Size = Vector2.new(PV, PV) })
	end)
	if ok and img then
		local il = Instance.new("ImageLabel")
		il.BackgroundTransparency = 1
		il.Size = UDim2.fromScale(1, 1)
		il.ResampleMode = Enum.ResamplerMode.Pixelated
		il.ImageContent = Content.fromObject(img)
		il.Parent = parent
		corner(il, 6)
		local buf = buffer.create(PV * PV * 4)
		local function draw()
			local cr, cg, cb = myColor()
			for py = 0, PV - 1 do
				for px = 0, PV - 1 do
					local r, g, b = previewPixel(kind, id, px, py, cr, cg, cb)
					local o = (py * PV + px) * 4
					buffer.writeu8(buf, o, math.clamp(math.floor(r + 0.5), 0, 255))
					buffer.writeu8(buf, o + 1, math.clamp(math.floor(g + 0.5), 0, 255))
					buffer.writeu8(buf, o + 2, math.clamp(math.floor(b + 0.5), 0, 255))
					buffer.writeu8(buf, o + 3, 255)
				end
			end
			pcall(function()
				img:WritePixelsBuffer(Vector2.zero, Vector2.new(PV, PV), buf)
			end)
		end
		return { draw = draw }
	end
	-- fallback: 16 x 16 frames
	local N = 16
	local cells: { Frame } = {}
	for k = 0, N * N - 1 do
		local f = Instance.new("Frame")
		f.BorderSizePixel = 0
		f.Size = UDim2.fromScale(1 / N, 1 / N)
		f.Position = UDim2.fromScale((k % N) / N, (k // N) / N)
		f.Parent = parent
		cells[k + 1] = f
	end
	local step = PV // N
	return {
		draw = function()
			local cr, cg, cb = myColor()
			for k = 0, N * N - 1 do
				local r, g, b = previewPixel(kind, id, (k % N) * step, (k // N) * step, cr, cg, cb)
				cells[k + 1].BackgroundColor3 = Color3.fromRGB(
					math.clamp(r, 0, 255),
					math.clamp(g, 0, 255),
					math.clamp(b, 0, 255)
				)
			end
		end,
	}
end

-- Real Robux prices, when the pass / product exists (fetched once, lazily).
local priceCache: { [string]: number } = {}
local function robuxPrice(id: string, fallback: number): number
	if priceCache[id] then
		return priceCache[id]
	end
	local e = CFG.Skins and CFG.Skins.Items and CFG.Skins.Items[id]
	if type(e) == "table" and ((e.pass or 0) > 0 or (e.product or 0) > 0) then
		priceCache[id] = fallback
		task.spawn(function()
			local ok, info = pcall(function()
				if (e.pass or 0) > 0 then
					return MarketplaceService:GetProductInfo(e.pass, Enum.InfoType.GamePass)
				end
				return MarketplaceService:GetProductInfo(e.product, Enum.InfoType.Product)
			end)
			if ok and type(info) == "table" and type(info.PriceInRobux) == "number" then
				priceCache[id] = info.PriceInRobux
				refreshCards()
			end
		end)
	end
	return priceCache[id] or fallback
end

type Card = { kind: string, id: string?, root: Frame, stroke: UIStroke, action: TextButton, status: TextLabel, preview: Preview }
local cards: { Card } = {}
local tab = "skin"

local function makeCard(kind: string, id: string?, order: number): Card
	local it = Skins.get(id)
	local root = Instance.new("Frame")
	root.BackgroundColor3 = PANEL
	root.BackgroundTransparency = 0.2
	root.LayoutOrder = order
	root.Parent = scroll
	corner(root, 8)
	local st = stroke(root, MUTED, 1.5)
	local pvHolder = Instance.new("Frame")
	pvHolder.BackgroundColor3 = Color3.new(0, 0, 0)
	pvHolder.Position = UDim2.fromOffset(9, 9)
	pvHolder.Size = UDim2.fromOffset(128, 96)
	pvHolder.ClipsDescendants = true
	pvHolder.Parent = root
	corner(pvHolder, 6)
	local square = Instance.new("Frame") -- keep the preview square inside the 128 x 96 slot
	square.BackgroundTransparency = 1
	square.AnchorPoint = Vector2.new(0.5, 0.5)
	square.Position = UDim2.fromScale(0.5, 0.5)
	square.Size = UDim2.fromOffset(96, 96)
	square.Parent = pvHolder
	local name = label(root, 13, TEXT, if it then it.name else "PLAIN")
	name.Position = UDim2.fromOffset(6, 110)
	name.Size = UDim2.new(1, -12, 0, 16)
	name.TextScaled = true
	local blurb = label(root, 10, MUTED, if it then it.blurb else "No " .. (if kind == "skin" then "skin" else "effect"))
	blurb.Position = UDim2.fromOffset(6, 128)
	blurb.Size = UDim2.new(1, -12, 0, 14)
	blurb.TextWrapped = true
	local status = label(root, 10, GOOD, "")
	status.Position = UDim2.fromOffset(6, 143)
	status.Size = UDim2.new(1, -12, 0, 12)
	local action = button(root, "EQUIP", ACCENT)
	action.Position = UDim2.fromOffset(9, 158)
	action.Size = UDim2.new(1, -18, 0, 28)
	local card: Card =
		{ kind = kind, id = id, root = root, stroke = st, action = action, status = status, preview = makePreview(square, kind, id) }
	action.Activated:Connect(function()
		local own = id == nil or owned[id] == true or (it ~= nil and it.free == true)
		local current = if kind == "skin" then mySkin else myEffect
		if own then
			if current == id then
				return
			end
			Remote:FireServer("equip", kind, id or "")
			-- optimistic: the server confirms with "you"
			if kind == "skin" then
				mySkin = id
			else
				myEffect = id
			end
			refreshCards()
			local s = Instance.new("UIScale")
			s.Scale = 0.92
			s.Parent = root
			local tw = TweenService:Create(s, POP, { Scale = 1 })
			tw.Completed:Connect(function()
				s:Destroy()
			end)
			tw:Play()
		elseif id then
			Remote:FireServer("buy", id)
		end
	end)
	return card
end

-- Cards are built the first time the panel opens.
local built = false
local function ensureCards()
	if built then
		return
	end
	built = true
	table.insert(cards, makeCard("skin", nil, 0))
	for k, id in Skins.SkinOrder do
		table.insert(cards, makeCard("skin", id, k))
	end
	table.insert(cards, makeCard("effect", nil, 0))
	for k, id in Skins.EffectOrder do
		table.insert(cards, makeCard("effect", id, k))
	end
	for _, c in cards do
		c.preview.draw()
	end
end

refreshCards = function()
	if not built then
		return
	end
	for _, c in cards do
		c.root.Visible = c.kind == tab
		local it = Skins.get(c.id)
		local own = c.id == nil or owned[c.id :: string] == true or (it ~= nil and it.free == true)
		local current = if c.kind == "skin" then mySkin else myEffect
		local on = current == c.id
		if on then
			c.action.Text = "EQUIPPED"
			c.action.TextColor3 = GOOD
			c.status.Text = ""
			c.stroke.Color = GOOD
			c.stroke.Thickness = 2.5
		elseif own then
			c.action.Text = "EQUIP"
			c.action.TextColor3 = ACCENT
			c.status.Text = if c.id then "OWNED" else ""
			c.status.TextColor3 = MUTED
			c.stroke.Color = ACCENT
			c.stroke.Thickness = 1.5
		else
			local price = robuxPrice(c.id :: string, if it then it.robux else 0)
			c.action.Text = string.format("BUY  R$ %d", price)
			c.action.TextColor3 = GOLD
			c.status.Text = "LOCKED"
			c.status.TextColor3 = GOLD
			c.stroke.Color = MUTED
			c.stroke.Thickness = 1.5
		end
	end
	tabSkins.TextColor3 = if tab == "skin" then PANEL else ACCENT
	tabSkins.BackgroundColor3 = if tab == "skin" then ACCENT else PANEL
	tabFx.TextColor3 = if tab == "effect" then PANEL else ACCENT
	tabFx.BackgroundColor3 = if tab == "effect" then ACCENT else PANEL
end

tabSkins.Activated:Connect(function()
	tab = "skin"
	scroll.CanvasPosition = Vector2.zero
	refreshCards()
end)
tabFx.Activated:Connect(function()
	tab = "effect"
	scroll.CanvasPosition = Vector2.zero
	refreshCards()
end)

local function fitScale(): number
	local cam = workspace.CurrentCamera
	local vp = if cam then cam.ViewportSize else Vector2.new(1600, 900)
	return math.clamp(math.min(vp.X / 760, vp.Y / 560), 0.55, 1.4)
end

local isOpen = false
local function setOpen(open: boolean)
	if open == isOpen then
		return
	end
	isOpen = open
	if open then
		ensureCards()
		Remote:FireServer("hello") -- fresh ownership (passes bought on the website)
		refreshCards()
		for _, c in cards do
			c.preview.draw() -- colony colour may have changed since
		end
		screen.Enabled = true
		local s = fitScale()
		panelScale.Scale = s * 0.85
		panel.Position = UDim2.new(0.5, 0, 0.5, 24)
		TweenService:Create(panelScale, POP, { Scale = s }):Play()
		TweenService:Create(panel, POP, { Position = UDim2.fromScale(0.5, 0.5) }):Play()
		TweenService:Create(dim, QUICK, { BackgroundTransparency = 0.45 }):Play()
	else
		local s = panelScale.Scale
		TweenService:Create(dim, QUICK, { BackgroundTransparency = 1 }):Play()
		local tw = TweenService:Create(panelScale, QUICK, { Scale = s * 0.85 })
		tw.Completed:Connect(function()
			if not isOpen then
				screen.Enabled = false
			end
		end)
		tw:Play()
	end
end
close.Activated:Connect(function()
	setOpen(false)
end)
dim.Activated:Connect(function()
	setOpen(false)
end)

-- Animated border previews, ~8 fps while the BORDER EFFECTS tab is open.
do
	local acc = 0
	RunService.Heartbeat:Connect(function(dt: number)
		if not isOpen or tab ~= "effect" then
			return
		end
		acc += dt
		if acc < 0.12 then
			return
		end
		acc = 0
		for _, c in cards do
			if c.kind == "effect" and Skins.isAnimated(c.id) then
				c.preview.draw()
			end
		end
	end)
end

-- The COSMETICS button: its own row in MapView's right column.
task.spawn(function()
	local hud = playerGui:WaitForChild("SporefallGui", 30)
	local col = hud and hud:WaitForChild("RightColumn", 30)
	if not col then
		return
	end
	local row = Instance.new("Frame")
	row.Name = "CosmeticsRow"
	row.BackgroundTransparency = 1
	row.Size = UDim2.new(1, 0, 0, 34)
	row.LayoutOrder = 6
	row.Parent = col
	local b = button(row, "COSMETICS", ACCENT)
	b.AnchorPoint = Vector2.new(1, 0)
	b.Position = UDim2.fromScale(1, 0)
	b.Size = UDim2.fromOffset(160, 34)
	b.TextSize = 15
	local glow = b:FindFirstChildOfClass("UIStroke")
	if glow then
		-- slow neon breathing so the locker is easy to find
		TweenService:Create(
			glow,
			TweenInfo.new(1.4, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true),
			{ Transparency = 0.6 }
		):Play()
	end
	b.Activated:Connect(function()
		setOpen(not isOpen)
	end)
end)
