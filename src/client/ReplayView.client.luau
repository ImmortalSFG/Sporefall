--!strict
-- Sporefall phase 6: match replay viewer. Plays the last finished match as a
-- timelapse in its own full-screen EditableImage: terrain colours (the same
-- WorldMap palette MapView uses) tinted by colony, play / pause, 1x-8x,
-- a scrub bar with event markers, timer, live top 5 and an event feed.
--
-- Opened from the "WATCH REPLAY" button this script adds under the win
-- screen (MatchUI's WinScreen.Box), or the "WATCH LAST MATCH" row it adds to
-- MapView's RightColumn during the next germination. Data comes from the
-- GetReplay RemoteFunction (ReplayServer.luau): meta first, then snapshots
-- in chunks of <= ~180 KB; playback starts as soon as the first chunk is in.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local AssetService = game:GetService("AssetService")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local Replay = require(Shared:WaitForChild("Replay"))
local bridge = require(Shared:WaitForChild("MapBridge")) :: any
local CFG: any = Config
local RCFG: any = if type(CFG.Replay) == "table" then CFG.Replay else {}
if RCFG.Enabled == false then
	return
end

local net = ReplicatedStorage:WaitForChild("SporefallNet")
local GetReplay = net:WaitForChild("GetReplay", 30) :: RemoteFunction?
local MatchEvent = net:WaitForChild("Match") :: RemoteEvent
if not GetReplay then
	return
end

local localPlayer = Players.LocalPlayer
local playerGui = localPlayer:WaitForChild("PlayerGui")

local WATER, NEUTRAL, WITHERED = 255, 0, 254
local GSPS = if type(RCFG.GameSecondsPerSecond) == "number" then RCFG.GameSecondsPerSecond else 8
local SPEEDS = { 1, 2, 4, 8 }

----------------------------------------------------------------------------
-- Theme

local function rgb(c: any, fallback: Color3): Color3
	if type(c) == "table" and #c >= 3 then
		return Color3.fromRGB(c[1], c[2], c[3])
	end
	return fallback
end

local PANEL = rgb(CFG.UiPanelColor, Color3.fromRGB(6, 10, 32))
local ACCENT = rgb(CFG.UiAccentColor, Color3.fromRGB(0, 240, 255))
local TEXT = rgb(CFG.UiTextColor, Color3.fromRGB(220, 250, 255))
local STROKE = rgb(CFG.UiTextStrokeColor, Color3.fromRGB(0, 60, 160))
local DANGER = rgb(CFG.UiDangerColor, Color3.fromRGB(255, 70, 130))
local GOOD = rgb(CFG.UiGoodColor, Color3.fromRGB(80, 255, 130))
local GOLD = rgb(CFG.UiGoldColor, Color3.fromRGB(255, 210, 70))
local MUTED = rgb(CFG.UiMutedColor, Color3.fromRGB(120, 160, 215))
local MAGENTA = Color3.fromRGB(230, 80, 255)

local FONT: Font = (function()
	local ok, f = pcall(Font.fromEnum, Enum.Font.Arcade)
	if ok and f then
		return f
	end
	return Font.fromEnum(Enum.Font.Code)
end)()

local QUICK = TweenInfo.new(0.18, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)

local function tween(o: Instance, info: TweenInfo, props: { [string]: any })
	TweenService:Create(o, info, props):Play()
end

local function corner(f: GuiObject, r: number)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, r)
	c.Parent = f
end

local function neonStroke(f: GuiObject, t: number): UIStroke
	local s = Instance.new("UIStroke")
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Color = Color3.new(1, 1, 1)
	s.Thickness = t
	s.Parent = f
	local g = Instance.new("UIGradient")
	g.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, ACCENT),
		ColorSequenceKeypoint.new(0.55, Color3.fromRGB(120, 140, 255)),
		ColorSequenceKeypoint.new(1, MAGENTA),
	})
	g.Rotation = 35
	g.Parent = s
	return s
end

local function panel(name: string, parent: Instance): Frame
	local f = Instance.new("Frame")
	f.Name = name
	f.BackgroundColor3 = Color3.new(1, 1, 1)
	f.BackgroundTransparency = if type(CFG.UiPanelTransparency) == "number" then CFG.UiPanelTransparency else 0.25
	f.BorderSizePixel = 0
	corner(f, 8)
	local bg = Instance.new("UIGradient")
	bg.Color = ColorSequence.new(PANEL, Color3.fromRGB(28, 10, 52))
	bg.Rotation = 90
	bg.Parent = f
	neonStroke(f, 1.5)
	f.Parent = parent
	return f
end

local function label(parent: Instance, size: number, color: Color3, text: string?): TextLabel
	local l = Instance.new("TextLabel")
	l.BackgroundTransparency = 1
	l.FontFace = FONT
	l.TextSize = size
	l.TextColor3 = color
	l.TextStrokeColor3 = STROKE
	l.TextStrokeTransparency = 0.4
	l.Text = text or ""
	l.RichText = true
	l.Parent = parent
	return l
end

local function button(parent: Instance, text: string, color: Color3): TextButton
	local b = Instance.new("TextButton")
	b.AutoButtonColor = false
	b.BackgroundColor3 = PANEL
	b.BackgroundTransparency = 0.15
	b.BorderSizePixel = 0
	b.FontFace = FONT
	b.TextSize = 15
	b.TextColor3 = color
	b.TextStrokeColor3 = STROKE
	b.TextStrokeTransparency = 0.5
	b.Text = text
	corner(b, 6)
	local s = Instance.new("UIStroke")
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Color = color
	s.Thickness = 1.5
	s.Transparency = 0.35
	s.Parent = b
	local sc = Instance.new("UIScale")
	sc.Parent = b
	b.MouseEnter:Connect(function()
		tween(s, QUICK, { Transparency = 0, Thickness = 2.5 })
		tween(b, QUICK, { BackgroundTransparency = 0 })
	end)
	b.MouseLeave:Connect(function()
		tween(s, QUICK, { Transparency = 0.35, Thickness = 1.5 })
		tween(b, QUICK, { BackgroundTransparency = 0.15 })
		tween(sc, QUICK, { Scale = 1 })
	end)
	b.MouseButton1Down:Connect(function()
		tween(sc, TweenInfo.new(0.06), { Scale = 0.93 })
	end)
	b.MouseButton1Up:Connect(function()
		tween(sc, TweenInfo.new(0.12, Enum.EasingStyle.Back), { Scale = 1 })
	end)
	b.Parent = parent
	return b
end

local function fmtTime(sec: number): string
	sec = math.max(0, math.floor(sec))
	return string.format("%d:%02d", sec // 60, sec % 60)
end

----------------------------------------------------------------------------
-- Viewer skeleton

local gui = Instance.new("ScreenGui")
gui.Name = "SporefallReplayGui"
gui.IgnoreGuiInset = true
gui.ScreenInsets = Enum.ScreenInsets.None
gui.ResetOnSpawn = false
gui.DisplayOrder = 20 -- above the map HUD and the win screen
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Enabled = false
gui.Parent = playerGui

-- A full-screen button as the backdrop: swallows clicks meant for the map.
local root = Instance.new("TextButton")
root.Name = "Viewer"
root.Text = ""
root.AutoButtonColor = false
root.Size = UDim2.fromScale(1, 1)
root.BackgroundColor3 = Color3.fromRGB(2, 3, 12)
root.BorderSizePixel = 0
root.Parent = gui
do
	local g = Instance.new("UIGradient")
	g.Color = ColorSequence.new(Color3.fromRGB(4, 6, 22), Color3.fromRGB(16, 4, 30))
	g.Rotation = 90
	g.Parent = root
end

local TOP_H, BOTTOM_H = 52, 104

local topBar = panel("TopBar", root)
topBar.Position = UDim2.fromOffset(10, 8)
topBar.Size = UDim2.new(1, -20, 0, TOP_H - 8)
local title = label(topBar, 22, ACCENT, "REPLAY")
title.Position = UDim2.fromOffset(16, 0)
title.Size = UDim2.new(0.5, 0, 1, 0)
title.TextXAlignment = Enum.TextXAlignment.Left
local subtitle = label(topBar, 14, GOLD, "")
subtitle.AnchorPoint = Vector2.new(1, 0)
subtitle.Position = UDim2.new(1, -64, 0, 0)
subtitle.Size = UDim2.new(0.5, -64, 1, 0)
subtitle.TextXAlignment = Enum.TextXAlignment.Right
local closeBtn = button(topBar, "X", DANGER)
closeBtn.AnchorPoint = Vector2.new(1, 0.5)
closeBtn.Position = UDim2.new(1, -8, 0.5, 0)
closeBtn.Size = UDim2.fromOffset(40, 30)
closeBtn.TextSize = 18

-- Stage: the map keeps its aspect, centred between the bars.
local stage = Instance.new("Frame")
stage.Name = "Stage"
stage.BackgroundTransparency = 1
stage.Position = UDim2.fromOffset(10, TOP_H + 6)
stage.Size = UDim2.new(1, -20, 1, -(TOP_H + BOTTOM_H + 14))
stage.Parent = root

local mapImage = Instance.new("ImageLabel")
mapImage.Name = "Map"
mapImage.AnchorPoint = Vector2.new(0.5, 0.5)
mapImage.Position = UDim2.fromScale(0.5, 0.5)
mapImage.Size = UDim2.fromScale(1, 1)
mapImage.BackgroundColor3 = rgb(CFG.WaterColor, Color3.new(0, 0, 0))
mapImage.BorderSizePixel = 0
mapImage.ResampleMode = Enum.ResamplerMode.Pixelated
mapImage.ScaleType = Enum.ScaleType.Stretch
mapImage.ClipsDescendants = true
mapImage.Parent = stage
local aspect = Instance.new("UIAspectRatioConstraint")
aspect.AspectRatio = 1000 / 460
aspect.Parent = mapImage
neonStroke(mapImage, 2)

local statusLabel = label(stage, 22, ACCENT, "")
statusLabel.AnchorPoint = Vector2.new(0.5, 0.5)
statusLabel.Position = UDim2.fromScale(0.5, 0.5)
statusLabel.Size = UDim2.fromOffset(600, 40)
statusLabel.ZIndex = 10

-- Top 5 overlay (top-left of the map)
local topPanel = panel("Top5", stage)
topPanel.Position = UDim2.fromOffset(14, 14)
topPanel.Size = UDim2.fromOffset(250, 34 + 5 * 26)
topPanel.ZIndex = 5
local topTitle = label(topPanel, 14, ACCENT, "TOP COLONIES")
topTitle.Position = UDim2.fromOffset(12, 6)
topTitle.Size = UDim2.new(1, -24, 0, 20)
topTitle.TextXAlignment = Enum.TextXAlignment.Left
topTitle.ZIndex = 6
type TopRow = { frame: Frame, swatch: Frame, name: TextLabel, pct: TextLabel, bar: Frame }
local topRows: { TopRow } = {}
for r = 1, 5 do
	local f = Instance.new("Frame")
	f.BackgroundTransparency = 1
	f.Position = UDim2.fromOffset(10, 30 + (r - 1) * 26)
	f.Size = UDim2.new(1, -20, 0, 24)
	f.ZIndex = 6
	f.Parent = topPanel
	local bar = Instance.new("Frame")
	bar.BorderSizePixel = 0
	bar.BackgroundTransparency = 0.75
	bar.Size = UDim2.fromScale(0, 1)
	bar.ZIndex = 6
	corner(bar, 4)
	bar.Parent = f
	local sw = Instance.new("Frame")
	sw.BorderSizePixel = 0
	sw.Position = UDim2.fromOffset(4, 6)
	sw.Size = UDim2.fromOffset(12, 12)
	sw.ZIndex = 7
	corner(sw, 3)
	sw.Parent = f
	local nm = label(f, 13, TEXT, "")
	nm.Position = UDim2.fromOffset(22, 0)
	nm.Size = UDim2.new(1, -80, 1, 0)
	nm.TextXAlignment = Enum.TextXAlignment.Left
	nm.TextTruncate = Enum.TextTruncate.AtEnd
	nm.ZIndex = 7
	local pc = label(f, 13, GOLD, "")
	pc.AnchorPoint = Vector2.new(1, 0)
	pc.Position = UDim2.new(1, -4, 0, 0)
	pc.Size = UDim2.fromOffset(56, 24)
	pc.TextXAlignment = Enum.TextXAlignment.Right
	pc.ZIndex = 7
	topRows[r] = { frame = f, swatch = sw, name = nm, pct = pc, bar = bar }
end

-- Event feed (top-right of the map)
local feed = Instance.new("Frame")
feed.Name = "Feed"
feed.BackgroundTransparency = 1
feed.AnchorPoint = Vector2.new(1, 0)
feed.Position = UDim2.new(1, -14, 0, 14)
feed.Size = UDim2.fromOffset(330, 200)
feed.ZIndex = 5
feed.Parent = stage
do
	local l = Instance.new("UIListLayout")
	l.SortOrder = Enum.SortOrder.LayoutOrder
	l.VerticalAlignment = Enum.VerticalAlignment.Top
	l.HorizontalAlignment = Enum.HorizontalAlignment.Right
	l.Padding = UDim.new(0, 4)
	l.Parent = feed
end

-- Bottom bar: controls and the scrub bar
local bottom = panel("Controls", root)
bottom.AnchorPoint = Vector2.new(0, 1)
bottom.Position = UDim2.new(0, 10, 1, -8)
bottom.Size = UDim2.new(1, -20, 0, BOTTOM_H - 8)

local playBtn = button(bottom, "PAUSE", ACCENT)
playBtn.Position = UDim2.fromOffset(14, 52)
playBtn.Size = UDim2.fromOffset(96, 34)
playBtn.TextSize = 16

local speedBtns: { TextButton } = {}
for k, s in SPEEDS do
	local b = button(bottom, s .. "x", MUTED)
	b.Position = UDim2.fromOffset(122 + (k - 1) * 54, 52)
	b.Size = UDim2.fromOffset(48, 34)
	speedBtns[k] = b
end

local timeLabel = label(bottom, 18, TEXT, "0:00 / 0:00")
timeLabel.AnchorPoint = Vector2.new(1, 0)
timeLabel.Position = UDim2.new(1, -16, 0, 52)
timeLabel.Size = UDim2.fromOffset(200, 34)
timeLabel.TextXAlignment = Enum.TextXAlignment.Right

local legend = label(bottom, 11, MUTED, "")
legend.Position = UDim2.fromOffset(350, 52)
legend.Size = UDim2.new(1, -580, 0, 34)
legend.TextXAlignment = Enum.TextXAlignment.Center
legend.TextWrapped = true

local track = Instance.new("TextButton")
track.Name = "Scrub"
track.Text = ""
track.AutoButtonColor = false
track.BackgroundColor3 = Color3.fromRGB(14, 20, 50)
track.BorderSizePixel = 0
track.Position = UDim2.fromOffset(16, 18)
track.Size = UDim2.new(1, -32, 0, 18)
corner(track, 9)
track.Parent = bottom
local loadedFill = Instance.new("Frame")
loadedFill.BackgroundColor3 = Color3.fromRGB(40, 60, 120)
loadedFill.BorderSizePixel = 0
loadedFill.Size = UDim2.fromScale(0, 1)
corner(loadedFill, 9)
loadedFill.Parent = track
local progressFill = Instance.new("Frame")
progressFill.BackgroundColor3 = Color3.new(1, 1, 1)
progressFill.BorderSizePixel = 0
progressFill.Size = UDim2.fromScale(0, 1)
progressFill.ZIndex = 2
corner(progressFill, 9)
progressFill.Parent = track
do
	local g = Instance.new("UIGradient")
	g.Color = ColorSequence.new(ACCENT, MAGENTA)
	g.Parent = progressFill
end
local markers = Instance.new("Frame")
markers.BackgroundTransparency = 1
markers.Size = UDim2.fromScale(1, 1)
markers.ZIndex = 3
markers.Parent = track
local knob = Instance.new("Frame")
knob.AnchorPoint = Vector2.new(0.5, 0.5)
knob.Position = UDim2.fromScale(0, 0.5)
knob.Size = UDim2.fromOffset(16, 26)
knob.BackgroundColor3 = TEXT
knob.BorderSizePixel = 0
knob.ZIndex = 4
corner(knob, 5)
knob.Parent = track
do
	local s = Instance.new("UIStroke")
	s.Color = ACCENT
	s.Thickness = 2
	s.Parent = knob
end

----------------------------------------------------------------------------
-- Colours (same rules as MapView: terrain palette x brightness, colony tint)

local EVENT_COLORS: { [string]: Color3 } = {
	launch = DANGER,
	elim = MUTED,
	pact = GOOD,
	betray = Color3.fromRGB(255, 140, 40),
	win = GOLD,
}

local function myId(): number?
	if bridge.ready and bridge.myId then
		return bridge.myId()
	end
	return nil
end

local function pack(r: number, g: number, b: number): number
	r = math.clamp(math.floor(r + 0.5), 0, 255)
	g = math.clamp(math.floor(g + 0.5), 0, 255)
	b = math.clamp(math.floor(b + 0.5), 0, 255)
	return r + g * 256 + b * 65536 + 255 * 16777216
end

local function paletteIndex(b: number): number
	if b >= 94 then
		return b - 36
	end
	return b - 34
end

-- Replay state
local meta: any = nil -- Replay.unpackMeta(...)
local snaps: { buffer } = {}
local loadedUpTo = 0 -- snapshots 1..loadedUpTo are in
local loadingId: number? = nil
local cursor: any = nil
local W, H, N = 1000, 460, 1000 * 460

local editable: any = nil
local basePx: buffer? = nil
local pixels: buffer? = nil
local shown: buffer? = nil -- grid currently painted
local shownIndex = 0
local colR, colG, colB = buffer.create(256), buffer.create(256), buffer.create(256)
local INTERIOR = if type(CFG.ColonyInteriorBlend) == "number" then CFG.ColonyInteriorBlend else 0.45
local BORDER = if type(CFG.ColonyBorderBlend) == "number" then CFG.ColonyBorderBlend else 0.95
local brightness = if type(CFG.MapBrightness) == "number" then CFG.MapBrightness else 0.9
local WITHER_RGB: { number } = if type(CFG.WitheredColor) == "table" then CFG.WitheredColor else { 64, 48, 72 }
local WITHER_BLEND = if type(CFG.WitheredBlend) == "number" then CFG.WitheredBlend else 0.7

local function colonyColor(id: number): { number }
	local me = myId()
	if me and id == me and type(CFG.LocalPlayerColor) == "table" then
		return CFG.LocalPlayerColor
	end
	local c = meta and meta.colonies[id]
	if c and type(c.color) == "table" then
		return c.color
	end
	local cols = CFG.PlayerColors
	return cols[((id - 1) % #cols) + 1]
end

local function colonyColor3(id: number): Color3
	local c = colonyColor(id)
	return Color3.fromRGB(c[1], c[2], c[3])
end

local function colonyName(id: number?): string
	if not id then
		return "?"
	end
	local c = meta and meta.colonies[id]
	return if c then tostring(c.name) else ("Colony " .. id)
end

local function buildColours()
	for id = 1, 253 do
		local c = colonyColor(id)
		buffer.writeu8(colR, id, c[1])
		buffer.writeu8(colG, id, c[2])
		buffer.writeu8(colB, id, c[3])
	end
	buffer.writeu8(colR, WITHERED, WITHER_RGB[1])
	buffer.writeu8(colG, WITHERED, WITHER_RGB[2])
	buffer.writeu8(colB, WITHERED, WITHER_RGB[3])
end

-- Terrain colours, built once per map size from WorldMap (water from grid).
local function buildBase(grid: buffer)
	local base = buffer.create(N * 4)
	local WorldMap: any = nil
	local mapName = if meta and type(meta.map) == "string" then meta.map else "WorldMap"
	local mod = Shared:FindFirstChild(mapName)
	if mod and mod:IsA("ModuleScript") then
		local ok, res = pcall(require, mod)
		if ok then
			WorldMap = res
		end
	end
	local waterPx = pack(table.unpack(CFG.WaterColor or { 4, 6, 18 }))
	local landPx = pack(table.unpack(CFG.NeutralColor or { 14, 28, 72 }))
	local palette = WorldMap and WorldMap.Palette
	local rows = WorldMap and WorldMap.ColorRows
	local ok = type(palette) == "table" and type(rows) == "table" and #rows == H and WorldMap.Width == W
	local packed: { number } = {}
	if ok then
		for k, c in palette do
			packed[k] = pack(c[1] * brightness, c[2] * brightness, c[3] * brightness)
		end
	end
	for y = 0, H - 1 do
		local row: string? = if ok then rows[y + 1] else nil
		for x = 0, W - 1 do
			local i = y * W + x
			local px
			if row and #row == W then
				local idx = paletteIndex(string.byte(row, x + 1))
				px = packed[idx]
			end
			if not px then
				px = if buffer.readu8(grid, i) == WATER then waterPx else landPx
			end
			buffer.writeu32(base, i * 4, px)
		end
	end
	basePx = base
end

local function paint(grid: buffer, i: number)
	local base = basePx :: buffer
	local px = pixels :: buffer
	local o = buffer.readu8(grid, i)
	local p = i * 4
	if o == WATER or o == NEUTRAL then
		buffer.writeu32(px, p, buffer.readu32(base, p))
		return
	end
	local br, bg, bb = buffer.readu8(base, p), buffer.readu8(base, p + 1), buffer.readu8(base, p + 2)
	local a
	if o == WITHERED then
		a = WITHER_BLEND
	else
		local x = i % W
		local left = buffer.readu8(grid, if x == 0 then i + W - 1 else i - 1)
		local right = buffer.readu8(grid, if x == W - 1 then i - W + 1 else i + 1)
		local up = if i >= W then buffer.readu8(grid, i - W) else o
		local down = if i + W < N then buffer.readu8(grid, i + W) else o
		a = if left ~= o or right ~= o or up ~= o or down ~= o then BORDER else INTERIOR
	end
	buffer.writeu32(
		px,
		p,
		pack(
			br + (buffer.readu8(colR, o) - br) * a,
			bg + (buffer.readu8(colG, o) - bg) * a,
			bb + (buffer.readu8(colB, o) - bb) * a
		)
	)
end

local function upload(minY: number, maxY: number)
	if not editable or not pixels then
		return
	end
	local rows = maxY - minY + 1
	if rows >= H then
		editable:WritePixelsBuffer(Vector2.zero, Vector2.new(W, H), pixels)
	elseif rows > 0 then
		local band = buffer.create(rows * W * 4)
		buffer.copy(band, 0, pixels :: buffer, minY * W * 4, rows * W * 4)
		editable:WritePixelsBuffer(Vector2.new(0, minY), Vector2.new(W, rows), band)
	end
end

-- Show snapshot `index`: repaint only tiles that changed (and their
-- neighbours, whose border shading may change).
local function showIndex(index: number): boolean
	if not cursor or index == shownIndex then
		return true
	end
	local grid = cursor:seek(index)
	if not grid then
		return false
	end
	if not basePx then
		buildBase(grid)
	end
	if not shown then
		shown = buffer.create(N)
		pixels = buffer.create(N * 4)
		for i = 0, N - 1 do
			paint(grid, i)
		end
		buffer.copy(shown :: buffer, 0, grid, 0, N)
		shownIndex = index
		upload(0, H - 1)
		return true
	end
	local old = shown :: buffer
	local minY, maxY = H, -1
	local i = Replay.nextDiff(old, grid, 0, N)
	while i < N do
		paint(grid, i)
		if i > 0 then
			paint(grid, i - 1)
		end
		if i + 1 < N then
			paint(grid, i + 1)
		end
		if i >= W then
			paint(grid, i - W)
		end
		if i + W < N then
			paint(grid, i + W)
		end
		local y = i // W
		if y - 1 < minY then
			minY = math.max(0, y - 1)
		end
		if y + 1 > maxY then
			maxY = math.min(H - 1, y + 1)
		end
		i = Replay.nextDiff(old, grid, i + 1, N)
	end
	buffer.copy(old, 0, grid, 0, N)
	shownIndex = index
	upload(minY, maxY)
	return true
end

----------------------------------------------------------------------------
-- Playback state

local playing = true
local speedIdx = 1
local t = 0 -- game seconds into the match
local lastEventT = -1 -- events up to this time were already announced
local dragging = false
local feedOrder = 0

local function setSpeed(k: number)
	speedIdx = k
	for j, b in speedBtns do
		local on = j == k
		b.TextColor3 = if on then PANEL else MUTED
		tween(b, QUICK, { BackgroundColor3 = if on then ACCENT else PANEL })
	end
end
setSpeed(1)

local function setPlaying(on: boolean)
	playing = on
	playBtn.Text = if on then "PAUSE" else "PLAY"
end

local function eventText(ev: any): string
	local a, b = colonyName(ev.a), colonyName(ev.b)
	if ev.k == "launch" then
		local def = CFG.Weapons and ev.w and CFG.Weapons[ev.w]
		local wname = if def and def.name then def.name else tostring(ev.w or "weapon")
		return string.format("%s launched %s", a, string.upper(wname))
	elseif ev.k == "elim" then
		return a .. " was wiped out"
	elseif ev.k == "pact" then
		return string.format("%s + %s: Symbiosis", a, b)
	elseif ev.k == "betray" then
		return string.format("%s BETRAYED %s", a, b)
	elseif ev.k == "win" then
		return a .. " WINS"
	end
	return ev.k
end

local function pushFeed(ev: any)
	local color = EVENT_COLORS[ev.k] or TEXT
	local row = panel("Event", feed)
	row.Size = UDim2.fromOffset(330, 26)
	row.BackgroundTransparency = 1
	feedOrder += 1
	row.LayoutOrder = -feedOrder -- newest on top
	row.ZIndex = 6
	local l = label(row, 13, color, eventText(ev))
	l.Size = UDim2.new(1, -16, 1, 0)
	l.Position = UDim2.fromOffset(8, 0)
	l.TextXAlignment = Enum.TextXAlignment.Right
	l.TextTruncate = Enum.TextTruncate.AtEnd
	l.TextTransparency = 1
	l.ZIndex = 7
	tween(row, QUICK, { BackgroundTransparency = 0.3 })
	tween(l, QUICK, { TextTransparency = 0 })
	local kids = feed:GetChildren()
	local rows = {}
	for _, k in kids do
		if k:IsA("Frame") then
			table.insert(rows, k)
		end
	end
	table.sort(rows, function(x: any, y: any)
		return x.LayoutOrder < y.LayoutOrder
	end)
	for k = 7, #rows do
		rows[k]:Destroy()
	end
	task.delay(4, function()
		if row.Parent then
			tween(row, TweenInfo.new(0.6), { BackgroundTransparency = 1 })
			tween(l, TweenInfo.new(0.6), { TextTransparency = 1, TextStrokeTransparency = 1 })
			task.delay(0.65, function()
				row:Destroy()
			end)
		end
	end)
end

-- A pulsing ring on the map where a weapon lands / the winner sits.
local function ping(tile: number, color: Color3, big: boolean?)
	local x, y = tile % W + 0.5, tile // W + 0.5
	local ring = Instance.new("Frame")
	ring.AnchorPoint = Vector2.new(0.5, 0.5)
	ring.Position = UDim2.fromScale(x / W, y / H)
	ring.Size = UDim2.fromOffset(6, 6)
	ring.BackgroundTransparency = 1
	ring.ZIndex = 4
	corner(ring, 999)
	local s = Instance.new("UIStroke")
	s.Color = color
	s.Thickness = 3
	s.Parent = ring
	ring.Parent = mapImage
	local size = if big then 120 else 46
	local info = TweenInfo.new(1.1, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	tween(ring, info, { Size = UDim2.fromOffset(size, size) })
	tween(s, info, { Transparency = 1 })
	task.delay(1.2, function()
		ring:Destroy()
	end)
end

local function updateTop(index: number)
	local list = meta and meta.tops[index] or {}
	for r, row in topRows do
		local e = list[r]
		if e then
			row.frame.Visible = true
			local c = colonyColor3(e.id)
			row.swatch.BackgroundColor3 = c
			row.bar.BackgroundColor3 = c
			local me = myId()
			row.name.Text = colonyName(e.id) .. (if me == e.id then " (YOU)" else "")
			row.pct.Text = string.format("%.1f%%", e.p / 10)
			tween(row.bar, QUICK, { Size = UDim2.fromScale(math.clamp(e.p / 1000 / (CFG.WinLandShare or 0.8), 0, 1), 1) })
		else
			row.frame.Visible = false
		end
	end
end

local function rebuildMarkers()
	markers:ClearAllChildren()
	if not meta or meta.duration <= 0 then
		return
	end
	local counts: { [string]: number } = {}
	for _, ev in meta.events do
		counts[ev.k] = (counts[ev.k] or 0) + 1
		local tall = ev.k ~= "launch"
		local m = Instance.new("Frame")
		m.AnchorPoint = Vector2.new(0.5, if tall then 0.5 else 1)
		m.Position = UDim2.fromScale(math.clamp(ev.t / meta.duration, 0, 1), if tall then 0.5 else 1)
		m.Size = if tall then UDim2.new(0, 3, 1, 8) else UDim2.new(0, 2, 0.5, 0)
		m.BackgroundColor3 = EVENT_COLORS[ev.k] or TEXT
		m.BorderSizePixel = 0
		m.BackgroundTransparency = if tall then 0 else 0.35
		m.ZIndex = 3
		m.Parent = markers
	end
	local function hex(c: Color3): string
		return string.format("#%02X%02X%02X", math.floor(c.R * 255 + 0.5), math.floor(c.G * 255 + 0.5), math.floor(c.B * 255 + 0.5))
	end
	local parts = {}
	for _, k in { "launch", "pact", "betray", "elim", "win" } do
		local name = ({ launch = "weapons", pact = "pacts", betray = "betrayals", elim = "wiped out", win = "win" } :: any)[k]
		table.insert(parts, string.format('<font color="%s">|</font> %s %d', hex(EVENT_COLORS[k]), name, counts[k] or 0))
	end
	legend.Text = table.concat(parts, "   ")
end

local function updateTimeline()
	if not meta then
		return
	end
	local dur = math.max(meta.duration, 0.001)
	local f = math.clamp(t / dur, 0, 1)
	progressFill.Size = UDim2.fromScale(f, 1)
	knob.Position = UDim2.fromScale(f, 0.5)
	local loadedT = if loadedUpTo >= #meta.times then dur else (meta.times[loadedUpTo] or 0)
	loadedFill.Size = UDim2.fromScale(math.clamp(loadedT / dur, 0, 1), 1)
	timeLabel.Text = fmtTime(t) .. " / " .. fmtTime(meta.duration)
end

local function seekTo(newT: number)
	if not meta then
		return
	end
	t = math.clamp(newT, 0, meta.duration)
	lastEventT = t -- no burst of old events after a jump
	updateTimeline()
end

----------------------------------------------------------------------------
-- Loading

local function setStatus(text: string)
	statusLabel.Text = text
	statusLabel.Visible = text ~= ""
end

local function resetView()
	shown = nil
	shownIndex = 0
	if meta and (meta.width ~= W or meta.height ~= H) then
		W, H, N = meta.width, meta.height, meta.width * meta.height
		basePx = nil
	end
	if editable then
		editable:Destroy()
		editable = nil
	end
	local ok, img = pcall(function()
		return AssetService:CreateEditableImage({ Size = Vector2.new(W, H) })
	end)
	if ok and img then
		editable = img
		mapImage.ImageContent = Content.fromObject(img)
	end
	aspect.AspectRatio = W / H
end

local function load(): boolean
	local ok, raw = pcall(function()
		return (GetReplay :: RemoteFunction):InvokeServer("meta")
	end)
	if not ok or type(raw) ~= "table" then
		setStatus("NO REPLAY YET")
		return false
	end
	if meta and meta.id == raw.id and loadingId == raw.id then
		return true -- already have (or are fetching) this one
	end
	meta = Replay.unpackMeta(raw)
	snaps = {}
	loadedUpTo = 0
	loadingId = meta.id
	cursor = Replay.Cursor.new(meta.width, meta.height, snaps, meta.keys)
	buildColours()
	resetView()
	rebuildMarkers()
	local id = meta.id
	task.spawn(function()
		for k, ch in meta.chunks do
			local got: any = nil
			for _ = 1, 4 do
				local okC, b = pcall(function()
					return (GetReplay :: RemoteFunction):InvokeServer("chunk", id, k)
				end)
				if okC and type(b) == "buffer" then
					got = b
					break
				elseif okC and b == nil then
					break -- replaced by a newer replay
				end
				task.wait(0.6)
			end
			if loadingId ~= id then
				return
			end
			if not got then
				setStatus("REPLAY EXPIRED")
				loadingId = nil
				return
			end
			for j, s in Replay.unpackChunk(got) do
				snaps[ch[1] + j - 1] = s
			end
			loadedUpTo = ch[2]
			task.wait() -- spread big replays over frames
		end
	end)
	return true
end

----------------------------------------------------------------------------
-- Open / close

local renderConn: RBXScriptConnection? = nil
local currentPhase = "waiting"

local function close()
	if not gui.Enabled then
		return
	end
	if renderConn then
		renderConn:Disconnect()
		renderConn = nil
	end
	tween(root, TweenInfo.new(0.2), { BackgroundTransparency = 1 })
	task.delay(0.2, function()
		gui.Enabled = false
		root.BackgroundTransparency = 0
	end)
end

local function step(dt: number)
	if not meta then
		return
	end
	if playing and not dragging then
		local newT = math.min(meta.duration, t + dt * GSPS * SPEEDS[speedIdx])
		-- never run past what is loaded
		local cap = if loadedUpTo >= #meta.times then meta.duration else (meta.times[loadedUpTo] or 0)
		if newT > cap then
			newT = math.max(t, cap)
		end
		t = newT
		if t >= meta.duration then
			setPlaying(false)
		end
	end
	local index = Replay.indexAt(meta.times, t)
	if index >= 1 then
		if showIndex(index) then
			if loadedUpTo > 0 then
				setStatus("")
			end
		else
			setStatus("LOADING...")
		end
		updateTop(index)
	end
	-- events that just played
	if playing and t > lastEventT then
		local announced = 0
		for _, ev in meta.events do
			if ev.t > lastEventT and ev.t <= t then
				announced += 1
				if announced <= 4 then
					pushFeed(ev)
				end
				if ev.k == "launch" and ev.tile then
					ping(ev.tile, DANGER)
				end
			end
		end
		lastEventT = t
	end
	updateTimeline()
	if loadedUpTo == 0 then
		setStatus("LOADING REPLAY...")
	end
end

local function open()
	gui.Enabled = true
	root.BackgroundTransparency = 1
	tween(root, TweenInfo.new(0.25), { BackgroundTransparency = 0 })
	topBar.Position = UDim2.fromOffset(10, -TOP_H)
	tween(topBar, TweenInfo.new(0.35, Enum.EasingStyle.Back), { Position = UDim2.fromOffset(10, 8) })
	bottom.Position = UDim2.new(0, 10, 1, BOTTOM_H)
	tween(bottom, TweenInfo.new(0.35, Enum.EasingStyle.Back), { Position = UDim2.new(0, 10, 1, -8) })
	setStatus("LOADING REPLAY...")
	for _, k in feed:GetChildren() do
		if k:IsA("Frame") then
			k:Destroy()
		end
	end
	local before = if meta and loadingId == meta.id then meta.id else nil
	if not load() then
		title.Text = "REPLAY"
		subtitle.Text = ""
		return
	end
	if meta.id ~= before then -- a replay we had not started yet: from the top
		t = 0
		lastEventT = -1
		setPlaying(true)
	end
	title.Text = string.format("REPLAY  //  MATCH %d", meta.id)
	subtitle.Text = if meta.winner then ("WINNER: " .. string.upper(colonyName(meta.winner))) else ""
	if not renderConn then
		renderConn = RunService.RenderStepped:Connect(step)
	end
end

closeBtn.MouseButton1Click:Connect(close)
playBtn.MouseButton1Click:Connect(function()
	if meta and not playing and t >= meta.duration then
		seekTo(0)
	end
	setPlaying(not playing)
end)
for k, b in speedBtns do
	b.MouseButton1Click:Connect(function()
		setSpeed(k)
	end)
end

local function scrubAt(x: number)
	if not meta then
		return
	end
	local rel = math.clamp((x - track.AbsolutePosition.X) / math.max(1, track.AbsoluteSize.X), 0, 1)
	seekTo(rel * meta.duration)
end
track.InputBegan:Connect(function(input: InputObject)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		dragging = true
		tween(knob, QUICK, { Size = UDim2.fromOffset(20, 32) })
		scrubAt(input.Position.X)
	end
end)
UserInputService.InputChanged:Connect(function(input: InputObject)
	if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
		scrubAt(input.Position.X)
	end
end)
UserInputService.InputEnded:Connect(function(input: InputObject)
	if dragging and (input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch) then
		dragging = false
		tween(knob, QUICK, { Size = UDim2.fromOffset(16, 26) })
	end
end)
UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
	if not gui.Enabled or processed then
		return
	end
	if input.KeyCode == Enum.KeyCode.Escape then
		close()
	elseif input.KeyCode == Enum.KeyCode.Space then
		setPlaying(not playing)
	end
end)

----------------------------------------------------------------------------
-- Entry points: under the win screen, and a right-column row in germination

local available: { id: number, duration: number }? = nil
local winButton: TextButton? = nil
local germRow: Frame? = nil

local function refreshButtons()
	local has = available ~= nil
	if winButton then
		winButton.Visible = has
	end
	if germRow then
		germRow.Visible = has and (currentPhase == "germination" or currentPhase == "waiting")
	end
end

local function queryInfo()
	task.spawn(function()
		local ok, info = pcall(function()
			return (GetReplay :: RemoteFunction):InvokeServer("info")
		end)
		available = if ok and type(info) == "table" then info else nil
		refreshButtons()
	end)
end

task.spawn(function()
	local mg = playerGui:WaitForChild("SporefallMatchGui", 60)
	local win = mg and mg:WaitForChild("WinScreen", 30)
	local box = win and win:WaitForChild("Box", 30)
	if not box or not win then
		return
	end
	local b = button(box, "WATCH REPLAY", GOLD)
	b.Name = "WatchReplay"
	b.AnchorPoint = Vector2.new(0.5, 0)
	b.Position = UDim2.new(0.5, 0, 1, 14) -- just under the win box
	b.Size = UDim2.fromOffset(240, 40)
	b.TextSize = 18
	b.ZIndex = 53
	b.Visible = false
	b.MouseButton1Click:Connect(open)
	winButton = b
	;(win :: GuiObject):GetPropertyChangedSignal("Visible"):Connect(function()
		if (win :: GuiObject).Visible then
			queryInfo()
			-- a little glow pulse to draw the eye
			local s = b:FindFirstChildOfClass("UIStroke")
			if s then
				s.Transparency = 1
				tween(s, TweenInfo.new(0.6, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, 3, true), { Transparency = 0 })
			end
		end
	end)
	refreshButtons()
end)

task.spawn(function()
	local hud = playerGui:WaitForChild("SporefallGui", 60)
	local col = hud and hud:WaitForChild("RightColumn", 30)
	if not col then
		return
	end
	local row = Instance.new("Frame")
	row.Name = "ReplayRow"
	row.BackgroundTransparency = 1
	row.Size = UDim2.new(1, 0, 0, 40)
	row.LayoutOrder = 4
	row.Visible = false
	row.Parent = col
	local b = button(row, "WATCH LAST MATCH", GOLD)
	b.AnchorPoint = Vector2.new(1, 0)
	b.Position = UDim2.fromScale(1, 0)
	b.Size = UDim2.fromOffset(220, 36)
	b.MouseButton1Click:Connect(open)
	germRow = row
	refreshButtons()
end)

MatchEvent.OnClientEvent:Connect(function(msg: any)
	if type(msg) ~= "table" or type(msg.phase) ~= "string" then
		return
	end
	local was = currentPhase
	currentPhase = msg.phase
	if was ~= currentPhase then
		if currentPhase == "ended" or currentPhase == "germination" or currentPhase == "waiting" then
			queryInfo()
		end
		if currentPhase == "playing" and gui.Enabled then
			subtitle.Text = "MATCH STARTED  -  CLOSE TO PLAY"
			subtitle.TextColor3 = DANGER
			tween(subtitle, TweenInfo.new(0.4, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, 4, true), { TextTransparency = 0.6 })
		else
			subtitle.TextColor3 = GOLD
		end
		refreshButtons()
	end
end)

queryInfo()
