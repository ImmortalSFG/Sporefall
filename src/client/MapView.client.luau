--!strict
-- Sporefall client: draws the world grid into an EditableImage, handles
-- clicks / zoom / pan and shows the HUD. The server is authoritative; this
-- script only mirrors the owner grid and sends requests.

local Players = game:GetService("Players")
local TweenService = game:GetService("TweenService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local AssetService = game:GetService("AssetService")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))

local net = ReplicatedStorage:WaitForChild("SporefallNet")
local GetSnapshot = net:WaitForChild("GetSnapshot") :: RemoteFunction
local TileDelta = net:WaitForChild("TileDelta") :: RemoteEvent
local StatsEvent = net:WaitForChild("Stats") :: RemoteEvent
local Action = net:WaitForChild("Action") :: RemoteEvent

local localPlayer = Players.LocalPlayer
local playerGui = localPlayer:WaitForChild("PlayerGui")

local WATER = 255
local NEUTRAL = 0

----------------------------------------------------------------------------
-- GUI skeleton

local gui = Instance.new("ScreenGui")
gui.Name = "SporefallGui"
gui.IgnoreGuiInset = true -- the map covers the whole screen, from the very top
gui.ScreenInsets = Enum.ScreenInsets.None
gui.ResetOnSpawn = false
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Parent = playerGui

local mapFrame = Instance.new("Frame")
mapFrame.Name = "MapFrame"
mapFrame.Size = UDim2.fromScale(1, 1)
mapFrame.BackgroundColor3 = Color3.fromRGB(Config.WaterColor[1], Config.WaterColor[2], Config.WaterColor[3])
mapFrame.BorderSizePixel = 0
mapFrame.ClipsDescendants = true
mapFrame.Parent = gui

----------------------------------------------------------------------------
-- Neon theme helpers

local function rgb(c: { number }): Color3
	return Color3.fromRGB(c[1], c[2], c[3])
end

local ACCENT = rgb(Config.UiAccentColor)
local TEXT = rgb(Config.UiTextColor)
local TEXT_STROKE = rgb(Config.UiTextStrokeColor)
local PANEL = rgb(Config.UiPanelColor)
local DANGER = rgb(Config.UiDangerColor)
local GOLD = rgb(Config.UiGoldColor)

-- Retro pixel font, with a monospace fallback if Arcade is unavailable.
local FONT: Font = (function()
	local ok, f = pcall(Font.fromEnum, Enum.Font.Arcade)
	if ok and f then
		return f
	end
	return Font.fromEnum(Enum.Font.Code)
end)()

local function addCorner(parent: Instance, radius: number)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, radius)
	c.Parent = parent
end

local function addStroke(parent: Instance, color: Color3, thickness: number): UIStroke
	local s = Instance.new("UIStroke")
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Color = color
	s.Thickness = thickness
	s.Parent = parent
	return s
end

-- Dark translucent navy panel with a thin neon cyan outline.
local function stylePanel(f: GuiObject)
	f.BackgroundColor3 = PANEL
	f.BackgroundTransparency = Config.UiPanelTransparency
	f.BorderSizePixel = 0
	addCorner(f, 6)
	addStroke(f, ACCENT, 1.5)
end

local function makeLabel(name: string, parent: Instance): TextLabel
	local l = Instance.new("TextLabel")
	l.Name = name
	l.BackgroundTransparency = 1
	l.TextColor3 = TEXT
	l.TextStrokeColor3 = TEXT_STROKE -- soft deep-blue glow
	l.TextStrokeTransparency = 0.15
	l.FontFace = FONT
	l.TextSize = 18
	l.Parent = parent
	return l
end

local function fatal(message: string)
	warn("[Sporefall] " .. message)
	local l = makeLabel("Error", gui)
	l.Size = UDim2.new(0.8, 0, 0, 120)
	l.Position = UDim2.fromScale(0.1, 0.4)
	l.TextWrapped = true
	l.TextSize = 22
	l.TextColor3 = DANGER
	l.Text = message
	l.ZIndex = 10
end

----------------------------------------------------------------------------
-- Map state

-- Queue deltas that arrive before the snapshot.
local ready = false
local pendingDeltas: { { buf: buffer, tick: number } } = {}
local applyDelta: (buffer) -> () -- defined below

TileDelta.OnClientEvent:Connect(function(buf: any, tick: any)
	if typeof(buf) ~= "buffer" then
		return
	end
	if not ready then
		table.insert(pendingDeltas, { buf = buf, tick = if type(tick) == "number" then tick else math.huge })
		return
	end
	applyDelta(buf)
end)

local okSnap, w: number, h: number, snapshot: buffer, myId: number?, snapTick: number, snapGrowths: any = pcall(function()
	return GetSnapshot:InvokeServer()
end)
if not okSnap or type(w) ~= "number" or typeof(snapshot) ~= "buffer" then
	fatal("Could not fetch the world from the server.")
	return
end
local tileCount = w * h

local okImg, editableImage = pcall(function()
	return AssetService:CreateEditableImage({ Size = Vector2.new(w, h) })
end)
if not okImg or editableImage == nil then
	fatal(
		"Sporefall needs EditableImage. In Studio open Game Settings > Security and turn on "
			.. "'Allow Mesh / Image APIs', then press Play again.\n("
			.. tostring(editableImage)
			.. ")"
	)
	return
end

----------------------------------------------------------------------------
-- Colours. The map itself is a natural physical world map: each tile's base
-- colour comes from WorldMap.Palette / ColorRows (generated from real terrain).
-- Colonies are tinted over that base. Only the HUD uses the neon theme.

local function pack(r: number, g: number, b: number): number
	r = math.clamp(math.floor(r + 0.5), 0, 255)
	g = math.clamp(math.floor(g + 0.5), 0, 255)
	b = math.clamp(math.floor(b + 0.5), 0, 255)
	-- little-endian u32 so the bytes land as R, G, B, A
	return r + g * 256 + b * 65536 + 255 * 16777216
end

local function packC(c: { number }): number
	return pack(c[1], c[2], c[3])
end

-- Colour for a colony id. Your own colony is always the bright local colour;
-- everyone else cycles through the neon set. Used by the map and the leaderboard.
local function colorForId(id: number): { number }
	if myId ~= nil and id == myId then
		return Config.LocalPlayerColor
	end
	local n = #Config.PlayerColors
	return Config.PlayerColors[((id - 1) % n) + 1]
end

local CFG: any = Config -- for optional keys that may not exist yet

-- Optional terrain / country data from the generated world map.
local WorldMap: any = nil
do
	local mod = Shared:FindFirstChild("WorldMap") or Shared:WaitForChild("WorldMap", 10)
	if mod and mod:IsA("ModuleScript") then
		local ok, res = pcall(require, mod)
		if ok and type(res) == "table" then
			WorldMap = res
		end
	end
end

-- BEGIN paletteIndex (also used by the offline decode test)
-- ColorRows byte -> 1-based palette index. Bytes 35..91 map to 1..57 and
-- 94..126 to 58..90; 92 ('\') and 93 (']') are never used.
local function paletteIndex(b: number): number
	if b >= 94 then
		return b - 36
	end
	return b - 34
end
-- END paletteIndex

local function rowsOk(rows: any): boolean
	if type(rows) ~= "table" or #rows ~= h then
		return false
	end
	for y = 1, h do
		if type(rows[y]) ~= "string" or #rows[y] ~= w then
			return false
		end
	end
	return true
end

local brightness = if type(CFG.MapBrightness) == "number" then CFG.MapBrightness else 0.9
local function packBase(c: { number }): number
	return pack(c[1] * brightness, c[2] * brightness, c[3] * brightness)
end

local owner = snapshot -- local mirror of the owner grid (u8 per tile)
local pixels = buffer.create(tileCount * 4)
local imageSize = Vector2.new(w, h)

-- basePx: the natural terrain colour of every tile (packed RGBA), built once.
local basePx = buffer.create(tileCount * 4)
do
	local palette = if WorldMap then WorldMap.Palette else nil
	local colorRows = if WorldMap then WorldMap.ColorRows else nil
	local usePalette = type(palette) == "table" and #palette > 0 and rowsOk(colorRows)
	local waterPx = packC(Config.WaterColor)
	local landPx = packC(Config.NeutralColor)
	if usePalette then
		local packed: { number } = {}
		for k, c in palette do
			packed[k] = packBase(c)
		end
		local n = #palette
		for y = 0, h - 1 do
			local row: string = colorRows[y + 1]
			for x = 0, w - 1 do
				local i = y * w + x
				local idx = paletteIndex(string.byte(row, x + 1))
				local px = if idx >= 1 and idx <= n
					then packed[idx]
					elseif buffer.readu8(owner, i) == WATER then waterPx
					else landPx
				buffer.writeu32(basePx, i * 4, px)
			end
		end
	else
		-- Fallback: the old flat colours.
		for i = 0, tileCount - 1 do
			buffer.writeu32(basePx, i * 4, if buffer.readu8(owner, i) == WATER then waterPx else landPx)
		end
	end
end

-- terrain: one letter byte per tile (0 if unknown). country: u16 index per tile.
local terrainAt = buffer.create(tileCount)
if WorldMap and rowsOk(WorldMap.TerrainRows) then
	for y = 0, h - 1 do
		local row: string = WorldMap.TerrainRows[y + 1]
		for x = 0, w - 1 do
			buffer.writeu8(terrainAt, y * w + x, (string.byte(row, x + 1)))
		end
	end
end

local countryNames: { string } = if WorldMap and type(WorldMap.Countries) == "table" then WorldMap.Countries else {}
local countryAt = buffer.create(tileCount * 2)
if WorldMap and type(WorldMap.CountryRuns) == "string" then
	local pos = 0
	for idxS, countS in string.gmatch(WorldMap.CountryRuns, "(%d+):(%d+)") do
		local idx = tonumber(idxS) or 0
		local count = tonumber(countS) or 0
		if idx > 65535 then
			idx = 0
		end
		local stop = math.min(pos + count, tileCount)
		if idx ~= 0 then
			for i = pos, stop - 1 do
				buffer.writeu16(countryAt, i * 2, idx)
			end
		end
		pos = stop
		if pos >= tileCount then
			break
		end
	end
end

-- Colony tint: border tiles almost solid colony colour, interior a light
-- wash so the terrain shows through.
local INTERIOR_BLEND = if type(CFG.ColonyInteriorBlend) == "number" then CFG.ColonyInteriorBlend else 0.45
local BORDER_BLEND = if type(CFG.ColonyBorderBlend) == "number" then CFG.ColonyBorderBlend else 0.95
local colR, colG, colB = buffer.create(256), buffer.create(256), buffer.create(256)
for id = 1, 254 do
	local c = colorForId(id)
	buffer.writeu8(colR, id, c[1])
	buffer.writeu8(colG, id, c[2])
	buffer.writeu8(colB, id, c[3])
end

local function ownerAt(i: number): number
	return buffer.readu8(owner, i)
end

local function paint(i: number)
	local o = buffer.readu8(owner, i)
	local p = i * 4
	if o == WATER or o == NEUTRAL then
		buffer.writeu32(pixels, p, buffer.readu32(basePx, p))
		return
	end
	local x = i % w
	local left = buffer.readu8(owner, if x == 0 then i + w - 1 else i - 1)
	local right = buffer.readu8(owner, if x == w - 1 then i - w + 1 else i + 1)
	local up = if i >= w then buffer.readu8(owner, i - w) else o
	local down = if i + w < tileCount then buffer.readu8(owner, i + w) else o
	local a = if left ~= o or right ~= o or up ~= o or down ~= o then BORDER_BLEND else INTERIOR_BLEND
	local br, bg, bb = buffer.readu8(basePx, p), buffer.readu8(basePx, p + 1), buffer.readu8(basePx, p + 2)
	buffer.writeu32(
		pixels,
		p,
		pack(
			br + (buffer.readu8(colR, o) - br) * a,
			bg + (buffer.readu8(colG, o) - bg) * a,
			bb + (buffer.readu8(colB, o) - bb) * a
		)
	)
end

for i = 0, tileCount - 1 do
	paint(i)
end
editableImage:WritePixelsBuffer(Vector2.zero, imageSize, pixels)

-- Dirty tiles are repainted once per frame.
local dirtyFlag = buffer.create(tileCount)
local dirtyList: { number } = {}

local function markDirty(i: number)
	if i >= 0 and i < tileCount and buffer.readu8(dirtyFlag, i) == 0 then
		buffer.writeu8(dirtyFlag, i, 1)
		table.insert(dirtyList, i)
	end
end

applyDelta = function(buf: buffer)
	local len = buffer.len(buf)
	for o = 0, len - 5, 5 do
		local i = buffer.readu32(buf, o)
		if i < tileCount then
			buffer.writeu8(owner, i, buffer.readu8(buf, o + 4))
			local x = i % w
			markDirty(i)
			markDirty(if x == 0 then i + w - 1 else i - 1)
			markDirty(if x == w - 1 then i - w + 1 else i + 1)
			markDirty(i - w) -- markDirty ignores out-of-range rows
			markDirty(i + w)
		end
	end
end

for _, d in pendingDeltas do
	if d.tick > snapTick then
		applyDelta(d.buf)
	end
end
pendingDeltas = {}
ready = true

RunService.RenderStepped:Connect(function()
	if #dirtyList == 0 then
		return
	end
	for _, i in dirtyList do
		buffer.writeu8(dirtyFlag, i, 0)
		paint(i)
	end
	dirtyList = {}
	editableImage:WritePixelsBuffer(Vector2.zero, imageSize, pixels)
end)

----------------------------------------------------------------------------
-- Map image, zoom and pan

local mapImage = Instance.new("ImageLabel")
mapImage.Name = "Map"
mapImage.BackgroundTransparency = 1
mapImage.BorderSizePixel = 0
mapImage.Active = false
mapImage.ImageContent = Content.fromObject(editableImage)
mapImage.ResampleMode = Enum.ResamplerMode.Pixelated
mapImage.Parent = mapFrame

local zoom = 1
local MIN_ZOOM, MAX_ZOOM = 1, 24
local offset = Vector2.zero -- image top-left, relative to mapFrame

local function baseSize(): Vector2
	local v = mapFrame.AbsoluteSize
	local s = math.min(v.X / w, v.Y / h)
	return Vector2.new(w * s, h * s)
end

local function applyView()
	local size = baseSize() * zoom
	mapImage.Size = UDim2.fromOffset(size.X, size.Y)
	mapImage.Position = UDim2.fromOffset(offset.X, offset.Y)
end

local function centerView()
	offset = (mapFrame.AbsoluteSize - baseSize() * zoom) / 2
	applyView()
end

centerView()
mapFrame:GetPropertyChangedSignal("AbsoluteSize"):Connect(centerView)

-- Mouse position in the map frame's space. The frame covers the whole screen
-- from the top-left corner, and GetMouseLocation() is measured from that same
-- corner, so no AbsolutePosition is involved. (AbsolutePosition can be offset
-- by the top bar inset, which put spawns ~15 tiles away from the click.)
local function mouseInFrame(): Vector2
	return UserInputService:GetMouseLocation()
end

local function zoomAt(point: Vector2, factor: number)
	local oldSize = baseSize() * zoom
	local newZoom = math.clamp(zoom * factor, MIN_ZOOM, MAX_ZOOM)
	if newZoom == zoom then
		return
	end
	local u = (point - offset) / oldSize -- 0..1 position on the image under the cursor
	zoom = newZoom
	offset = point - u * (baseSize() * zoom)
	applyView()
end

-- Returns the tile under the mouse, or nil if the mouse is off the map.
local function tileUnderMouse(): number?
	local rel = (mouseInFrame() - offset) / (baseSize() * zoom)
	if rel.X < 0 or rel.X >= 1 or rel.Y < 0 or rel.Y >= 1 then
		return nil
	end
	local x = math.clamp(math.floor(rel.X * w), 0, w - 1)
	local y = math.clamp(math.floor(rel.Y * h), 0, h - 1)
	return y * w + x
end

----------------------------------------------------------------------------
-- HUD

-- Title, top-centre.
local title = makeLabel("Title", gui)
title.AnchorPoint = Vector2.new(0.5, 0)
title.Position = UDim2.new(0.5, 0, 0, 10)
title.Size = UDim2.fromOffset(320, 40)
title.TextSize = 34
title.TextColor3 = ACCENT
title.TextStrokeTransparency = 0
title.Text = "SPOREFALL"
title.ZIndex = 5

-- Stats panel, top-left.
local hud = Instance.new("Frame")
hud.Name = "Hud"
hud.Size = UDim2.fromOffset(280, 5 * 26 + 16)
hud.Position = UDim2.fromOffset(12, 60)
stylePanel(hud)
hud.Parent = gui

local sporesLabel = makeLabel("Spores", hud)
local tilesLabel = makeLabel("Tiles", hud)
local nutrientsLabel = makeLabel("Nutrients", hud)
local incomeLabel = makeLabel("Income", hud)
local flightLabel = makeLabel("InFlight", hud)
for k, l in { sporesLabel, tilesLabel, nutrientsLabel, incomeLabel, flightLabel } do
	l.Size = UDim2.new(1, -24, 0, 24)
	l.Position = UDim2.fromOffset(12, 8 + (k - 1) * 26)
	l.TextXAlignment = Enum.TextXAlignment.Left
	l.TextSize = 16
end
nutrientsLabel.TextColor3 = GOLD
incomeLabel.TextColor3 = GOLD
incomeLabel.TextTransparency = 0.25
incomeLabel.Text = "INCOME  +0.0/s"
sporesLabel.Text = "SPORES  -"
tilesLabel.Text = "TILES  0"
nutrientsLabel.Text = "NUTRIENTS  0"
flightLabel.Text = "SPREADING  0"

-- Hint / death message, under the title.
local hint = makeLabel("Hint", gui)
hint.AnchorPoint = Vector2.new(0.5, 0)
hint.Size = UDim2.new(1, 0, 0, 28)
hint.Position = UDim2.new(0.5, 0, 0, 52)
hint.TextSize = 18
hint.ZIndex = 5
hint.Text = if myId then "CLICK LAND TO PLANT YOUR COLONY" else "SERVER FULL - SPECTATING"

-- Leaderboard, top-right. Hidden until the server sends colony data.
local LEADER_ROWS = 5
local board = Instance.new("Frame")
board.Name = "Leaderboard"
board.AnchorPoint = Vector2.new(1, 0)
board.Position = UDim2.new(1, -12, 0, 60)
board.Size = UDim2.fromOffset(230, 34 + LEADER_ROWS * 22)
board.Visible = false
stylePanel(board)
board.Parent = gui

local boardTitle = makeLabel("Title", board)
boardTitle.Size = UDim2.new(1, -20, 0, 24)
boardTitle.Position = UDim2.fromOffset(10, 6)
boardTitle.TextSize = 16
boardTitle.TextColor3 = ACCENT
boardTitle.TextXAlignment = Enum.TextXAlignment.Left
boardTitle.Text = "TOP COLONIES"

local boardNames: { TextLabel } = {}
local boardTiles: { TextLabel } = {}
for r = 1, LEADER_ROWS do
	local y = 32 + (r - 1) * 22
	local nameL = makeLabel("Name" .. r, board)
	nameL.Size = UDim2.new(1, -90, 0, 20)
	nameL.Position = UDim2.fromOffset(10, y)
	nameL.TextSize = 14
	nameL.TextXAlignment = Enum.TextXAlignment.Left
	nameL.TextTruncate = Enum.TextTruncate.AtEnd
	local tilesL = makeLabel("Tiles" .. r, board)
	tilesL.Size = UDim2.fromOffset(70, 20)
	tilesL.Position = UDim2.new(1, -80, 0, y)
	tilesL.TextSize = 14
	tilesL.TextXAlignment = Enum.TextXAlignment.Right
	boardNames[r] = nameL
	boardTiles[r] = tilesL
end

local function updateBoard(colonies: any)
	if type(colonies) ~= "table" or #colonies == 0 then
		board.Visible = false
		return
	end
	local shown = 0
	for r = 1, LEADER_ROWS do
		local c = colonies[r]
		local nameL, tilesL = boardNames[r], boardTiles[r]
		if type(c) == "table" then
			shown = r
			local id = if type(c.id) == "number" then c.id else 0
			local col = if id >= 1 and id <= 254 then rgb(colorForId(id)) else TEXT
			nameL.Text = string.format("%d. %s", r, tostring(c.name or "?"))
			tilesL.Text = tostring(math.floor(if type(c.tiles) == "number" then c.tiles else 0))
			nameL.TextColor3 = col
			tilesL.TextColor3 = col
			nameL.Visible = true
			tilesL.Visible = true
		else
			nameL.Visible = false
			tilesL.Visible = false
		end
	end
	board.Size = UDim2.fromOffset(230, 38 + shown * 22)
	board.Visible = shown > 0
end

-- Send-% bar, bottom-centre: neon toggle buttons.
local bar = Instance.new("Frame")
bar.Name = "SendBar"
bar.AnchorPoint = Vector2.new(0.5, 1)
bar.Position = UDim2.new(0.5, 0, 1, -16)
bar.Size = UDim2.fromOffset(#Config.SendPresets * 98 + 90, 52)
stylePanel(bar)
bar.Parent = gui
local barLayout = Instance.new("UIListLayout")
barLayout.FillDirection = Enum.FillDirection.Horizontal
barLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
barLayout.VerticalAlignment = Enum.VerticalAlignment.Center
barLayout.Padding = UDim.new(0, 8)
barLayout.SortOrder = Enum.SortOrder.LayoutOrder
barLayout.Parent = bar

local sendTitle = makeLabel("SendTitle", bar)
sendTitle.Size = UDim2.fromOffset(70, 36)
sendTitle.TextColor3 = ACCENT
sendTitle.Text = "SEND"
sendTitle.LayoutOrder = 0

local share = Config.DefaultSend
local presetButtons: { TextButton } = {}

local function refreshButtons()
	for k, b in presetButtons do
		local selected = math.abs(Config.SendPresets[k] - share) < 1e-6
		b.BackgroundColor3 = if selected then ACCENT else PANEL
		b.BackgroundTransparency = if selected then 0 else 0.2
		b.TextColor3 = if selected then PANEL else ACCENT
		b.TextStrokeTransparency = if selected then 1 else 0.3
	end
end

local function selectPreset(k: number)
	local v = Config.SendPresets[k]
	if v then
		share = v
		refreshButtons()
	end
end

for k, v in Config.SendPresets do
	local b = Instance.new("TextButton")
	b.Name = "Send" .. k
	b.Size = UDim2.fromOffset(90, 36)
	b.LayoutOrder = k
	b.AutoButtonColor = false
	b.BorderSizePixel = 0
	b.FontFace = FONT
	b.TextSize = 15
	b.TextStrokeColor3 = TEXT_STROKE
	b.Text = string.format("%d%% [%d]", math.floor(v * 100 + 0.5), k)
	b.Parent = bar
	addCorner(b, 4)
	addStroke(b, ACCENT, 1)
	b.Activated:Connect(function()
		selectPreset(k)
	end)
	presetButtons[k] = b
end
refreshButtons()

-- Speed bar, under the stats panel: neon toggle buttons, one per speed.
local SPEEDS: { number } = if type(CFG.SpeedOptions) == "table" and #CFG.SpeedOptions > 0
	then CFG.SpeedOptions
	else { 1, 2, 3, 5 }
local speed = 1 -- current game speed as reported by the server
local speedButtons: { TextButton } = {}

local speedBar = Instance.new("Frame")
speedBar.Name = "SpeedBar"
speedBar.Position = UDim2.fromOffset(12, 60 + hud.Size.Y.Offset + 10)
speedBar.Size = UDim2.fromOffset(math.max(280, 80 + #SPEEDS * 50), 44)
stylePanel(speedBar)
speedBar.Parent = gui
local speedLayout = Instance.new("UIListLayout")
speedLayout.FillDirection = Enum.FillDirection.Horizontal
speedLayout.HorizontalAlignment = Enum.HorizontalAlignment.Left
speedLayout.VerticalAlignment = Enum.VerticalAlignment.Center
speedLayout.Padding = UDim.new(0, 6)
speedLayout.SortOrder = Enum.SortOrder.LayoutOrder
speedLayout.Parent = speedBar
local speedPad = Instance.new("UIPadding")
speedPad.PaddingLeft = UDim.new(0, 8)
speedPad.Parent = speedBar

local speedTitle = makeLabel("SpeedTitle", speedBar)
speedTitle.Size = UDim2.fromOffset(64, 30)
speedTitle.TextSize = 16
speedTitle.TextColor3 = ACCENT
speedTitle.Text = "SPEED"
speedTitle.LayoutOrder = 0

local function speedLabel(v: number): string
	return if v == math.floor(v) then string.format("%dx", v) else string.format("%gx", v)
end

local function refreshSpeedButtons()
	for k, b in speedButtons do
		local selected = math.abs(SPEEDS[k] - speed) < 1e-6
		b.BackgroundColor3 = if selected then ACCENT else PANEL
		b.BackgroundTransparency = if selected then 0 else 0.2
		b.TextColor3 = if selected then PANEL else ACCENT
		b.TextStrokeTransparency = if selected then 1 else 0.3
	end
end

local function requestSpeed(v: number)
	Action:FireServer("speed", v, 0)
	speed = v -- optimistic; the next Stats update confirms or corrects it
	refreshSpeedButtons()
end

-- Step to the next slower (-1) or faster (+1) speed option.
local function stepSpeed(dir: number)
	local cur = 1
	local best = math.huge
	for k, v in SPEEDS do
		local d = math.abs(v - speed)
		if d < best then
			best, cur = d, k
		end
	end
	local nxt = math.clamp(cur + dir, 1, #SPEEDS)
	if nxt ~= cur or best > 1e-6 then
		requestSpeed(SPEEDS[nxt])
	end
end

for k, v in SPEEDS do
	local b = Instance.new("TextButton")
	b.Name = "Speed" .. k
	b.Size = UDim2.fromOffset(44, 30)
	b.LayoutOrder = k
	b.AutoButtonColor = false
	b.BorderSizePixel = 0
	b.FontFace = FONT
	b.TextSize = 15
	b.TextStrokeColor3 = TEXT_STROKE
	b.Text = speedLabel(v)
	b.Parent = speedBar
	addCorner(b, 4)
	addStroke(b, ACCENT, 1)
	b.Activated:Connect(function()
		requestSpeed(v)
	end)
	speedButtons[k] = b
end
refreshSpeedButtons()

----------------------------------------------------------------------------
-- Growths (phase 3): buildings on your own tiles, paid for with nutrients.
-- The server sends the full list on every change; we keep a tile -> entry map.

local GROWTH_ORDER: { string } = if type(CFG.GrowthOrder) == "table" and #CFG.GrowthOrder > 0
	then CFG.GrowthOrder
	else { "fruiting", "wall", "dock" }
local FALLBACK_NAMES: { [string]: string } = {
	fruiting = "Fruiting Body",
	wall = "Chitin Wall",
	dock = "Spore Dock",
}

local function growthDef(kind: string): any
	local g = CFG.Growths
	if type(g) == "table" and type(g[kind]) == "table" then
		return g[kind]
	end
	return nil
end

local function growthName(kind: string): string
	local d = growthDef(kind)
	if d and type(d.name) == "string" then
		return d.name
	end
	return FALLBACK_NAMES[kind] or kind
end

local function growthMaxLevel(kind: string): number
	local d = growthDef(kind)
	return if d and type(d.maxLevel) == "number" then d.maxLevel else math.huge
end

type Growth = { tile: number, kind: string, level: number, owner: number }
local growthList: { Growth } = {}
local growthAt: { [number]: Growth } = {}
local myLevels: { [string]: number } = {} -- total levels of each kind you own
local onGrowthsChanged: () -> () -- defined with the map overlay below

local function setGrowths(list: any)
	table.clear(growthList)
	table.clear(growthAt)
	table.clear(myLevels)
	if type(list) == "table" then
		for _, g in list do
			if
				type(g) == "table"
				and type(g.tile) == "number"
				and type(g.kind) == "string"
				and g.tile >= 0
				and g.tile < tileCount
			then
				local e: Growth = {
					tile = g.tile,
					kind = g.kind,
					level = if type(g.level) == "number" then g.level else 1,
					owner = if type(g.owner) == "number" then g.owner else 0,
				}
				table.insert(growthList, e)
				growthAt[e.tile] = e
				if myId ~= nil and e.owner == myId then
					myLevels[e.kind] = (myLevels[e.kind] or 0) + e.level
				end
			end
		end
	end
	if onGrowthsChanged then
		onGrowthsChanged()
	end
end

-- Nutrient cost of the next level of `kind`, or nil if the config has no costs yet.
local function growthCost(kind: string): number?
	local owned = myLevels[kind] or 0
	if type(CFG.GrowthCost) == "function" then
		local ok, c = pcall(CFG.GrowthCost, kind, owned)
		if ok and type(c) == "number" then
			return c
		end
	end
	local d = growthDef(kind)
	if d and type(d.baseCost) == "number" then
		return d.baseCost
	end
	return nil
end

local function hasDock(): boolean
	return myId ~= nil and (myLevels.dock or 0) > 0
end

local nutrients = 0

-- Icon shapes, shared by the build buttons and the map icons:
-- fruiting body = round bulb, chitin wall = square plate, spore dock = diamond.
local function makeShape(kind: string, parent: Instance, color: Color3): (Frame, UIStroke)
	local shape = Instance.new("Frame")
	shape.Name = "Shape"
	shape.AnchorPoint = Vector2.new(0.5, 0.5)
	shape.Position = UDim2.fromScale(0.5, 0.5)
	shape.BackgroundColor3 = PANEL
	shape.BackgroundTransparency = 0.1
	shape.BorderSizePixel = 0
	shape.Active = false
	local corner = Instance.new("UICorner")
	if kind == "dock" then
		shape.Size = UDim2.fromScale(0.72, 0.72)
		shape.Rotation = 45
		corner.CornerRadius = UDim.new(0.15, 0)
	elseif kind == "wall" then
		shape.Size = UDim2.fromScale(0.9, 0.9)
		corner.CornerRadius = UDim.new(0.12, 0)
	else
		shape.Size = UDim2.fromScale(1, 1)
		corner.CornerRadius = UDim.new(0.5, 0)
	end
	corner.Parent = shape
	local stroke = addStroke(shape, color, if kind == "wall" then 2.5 else 2)
	shape.Parent = parent
	return shape, stroke
end

----------------------------------------------------------------------------
-- Build bar, bottom-centre above the send bar. Q / W / E pick a growth and
-- enter placement mode.

local BUILD_KEYS: { Enum.KeyCode } = {
	Enum.KeyCode.Q,
	Enum.KeyCode.W,
	Enum.KeyCode.E,
	Enum.KeyCode.R,
	Enum.KeyCode.T,
}
local BUILD_KEY_NAMES = { "Q", "W", "E", "R", "T" }
local VALID = rgb(if type(CFG.UiValidColor) == "table" then CFG.UiValidColor else { 80, 255, 130 })
local INVALID = rgb(if type(CFG.UiInvalidColor) == "table" then CFG.UiInvalidColor else { 255, 60, 90 })
local DISABLED = Color3.fromRGB(90, 100, 130)

local placingKind: string? = nil -- growth kind being placed, nil when not in placement mode

local buildBar = Instance.new("Frame")
buildBar.Name = "BuildBar"
buildBar.AnchorPoint = Vector2.new(0.5, 1)
buildBar.Position = UDim2.new(0.5, 0, 1, -16 - 52 - 10)
buildBar.Size = UDim2.fromOffset(#GROWTH_ORDER * 188 + 90, 52)
stylePanel(buildBar)
buildBar.Parent = gui
local buildLayout = Instance.new("UIListLayout")
buildLayout.FillDirection = Enum.FillDirection.Horizontal
buildLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
buildLayout.VerticalAlignment = Enum.VerticalAlignment.Center
buildLayout.Padding = UDim.new(0, 8)
buildLayout.SortOrder = Enum.SortOrder.LayoutOrder
buildLayout.Parent = buildBar

local buildTitle = makeLabel("BuildTitle", buildBar)
buildTitle.Size = UDim2.fromOffset(70, 36)
buildTitle.TextColor3 = ACCENT
buildTitle.Text = "GROW"
buildTitle.LayoutOrder = 0

type BuildButton = {
	button: TextButton,
	stroke: UIStroke,
	shapeStroke: UIStroke,
	name: TextLabel,
	cost: TextLabel,
}
local buildButtons: { BuildButton } = {}

local function refreshBuildButtons()
	for k, bb in buildButtons do
		local kind = GROWTH_ORDER[k]
		local cost = growthCost(kind)
		local affordable = cost == nil or nutrients >= cost
		local selected = placingKind == kind
		local fg = if selected then PANEL elseif affordable then ACCENT else DISABLED
		bb.button.BackgroundColor3 = if selected then ACCENT else PANEL
		bb.button.BackgroundTransparency = if selected then 0 else 0.2
		bb.stroke.Color = if affordable or selected then ACCENT else DISABLED
		bb.shapeStroke.Color = fg
		bb.name.TextColor3 = fg
		bb.name.TextStrokeTransparency = if selected then 1 else 0.3
		bb.cost.Text = if cost == nil then "?" elseif cost == math.huge then "-" else tostring(math.ceil(cost))
		bb.cost.TextColor3 = if selected then PANEL elseif affordable then GOLD else DANGER
		bb.cost.TextStrokeTransparency = if selected then 1 else 0.3
	end
end

local showToast: (string, Color3) -> () -- defined below

local function setPlacing(kind: string?)
	placingKind = kind
	refreshBuildButtons()
	if kind then
		showToast("PLACE " .. string.upper(growthName(kind)) .. "  -  SHIFT: KEEP PLACING  RIGHT CLICK / ESC: CANCEL", ACCENT)
	end
end

local function togglePlacing(k: number)
	local kind = GROWTH_ORDER[k]
	if not kind then
		return
	end
	setPlacing(if placingKind == kind then nil else kind)
end

for k, kind in GROWTH_ORDER do
	local b = Instance.new("TextButton")
	b.Name = "Build_" .. kind
	b.Size = UDim2.fromOffset(180, 40)
	b.LayoutOrder = k
	b.AutoButtonColor = false
	b.BorderSizePixel = 0
	b.Text = ""
	b.Parent = buildBar
	addCorner(b, 4)
	local stroke = addStroke(b, ACCENT, 1)

	local iconHolder = Instance.new("Frame")
	iconHolder.Name = "Icon"
	iconHolder.BackgroundTransparency = 1
	iconHolder.Size = UDim2.fromOffset(20, 20)
	iconHolder.Position = UDim2.fromOffset(8, 10)
	iconHolder.Parent = b
	local _, shapeStroke = makeShape(kind, iconHolder, ACCENT)

	local nameL = makeLabel("Name", b)
	nameL.Size = UDim2.new(1, -40, 0, 18)
	nameL.Position = UDim2.fromOffset(34, 3)
	nameL.TextSize = 14
	nameL.TextXAlignment = Enum.TextXAlignment.Left
	nameL.TextTruncate = Enum.TextTruncate.AtEnd
	local key = BUILD_KEY_NAMES[k]
	nameL.Text = string.upper(growthName(kind)) .. (if key then " [" .. key .. "]" else "")

	local costL = makeLabel("Cost", b)
	costL.Size = UDim2.new(1, -40, 0, 16)
	costL.Position = UDim2.fromOffset(34, 21)
	costL.TextSize = 13
	costL.TextXAlignment = Enum.TextXAlignment.Left

	b.Activated:Connect(function()
		togglePlacing(k)
	end)
	buildButtons[k] = { button = b, stroke = stroke, shapeStroke = shapeStroke, name = nameL, cost = costL }
end
refreshBuildButtons()

local function setNutrients(n: number)
	if n ~= nutrients then
		nutrients = n
		refreshBuildButtons()
	end
end

-- Toast: a short-lived message above the build bar.
local TOAST_SECONDS = if type(CFG.UiToastSeconds) == "number" then CFG.UiToastSeconds else 2.2
local toast = makeLabel("Toast", gui)
toast.AnchorPoint = Vector2.new(0.5, 1)
toast.Position = UDim2.new(0.5, 0, 1, -16 - 52 - 10 - 52 - 8)
toast.Size = UDim2.new(1, 0, 0, 26)
toast.TextSize = 18
toast.ZIndex = 6
toast.TextTransparency = 1
toast.TextStrokeTransparency = 1
local toastSerial = 0

showToast = function(text: string, color: Color3)
	toastSerial += 1
	local serial = toastSerial
	toast.Text = text
	toast.TextColor3 = color
	toast.TextTransparency = 0
	toast.TextStrokeTransparency = 0.15
	task.delay(TOAST_SECONDS, function()
		if serial ~= toastSerial then
			return
		end
		local info = TweenInfo.new(0.4)
		TweenService:Create(toast, info, { TextTransparency = 1, TextStrokeTransparency = 1 }):Play()
	end)
end

-- Latest leaderboard names, for the hover tooltip.
local boardNameOf: { [number]: string } = {}

local spawned = false
local alive = true

-- Income: nutrients gained per second, measured over ~1 s windows (spending is ignored).
local incomeGain, incomeStart, lastNutrients = 0, os.clock(), nil :: number?

StatsEvent.OnClientEvent:Connect(
	function(
		spores: number,
		cap: number,
		tiles: number,
		inFlight: number,
		isSpawned: boolean,
		isAlive: boolean,
		_id: number,
		nutrients: number?,
		colonies: any,
		serverSpeed: number?
	)
		local newSpeed = if type(serverSpeed) == "number" then serverSpeed else 1
		if newSpeed ~= speed then
			speed = newSpeed
			refreshSpeedButtons()
		end
		spawned = isSpawned
		alive = isAlive
		sporesLabel.Text = string.format("SPORES  %d / %d", spores, cap)
		tilesLabel.Text = string.format("TILES  %d", tiles)
		local n = if type(nutrients) == "number" then nutrients else 0
		nutrientsLabel.Text = string.format("NUTRIENTS  %d", math.floor(n))
		if lastNutrients ~= nil and n > lastNutrients then
			incomeGain += n - lastNutrients
		end
		lastNutrients = n
		local now = os.clock()
		if now - incomeStart >= 1 then
			incomeLabel.Text = string.format("INCOME  +%.1f/s", incomeGain / (now - incomeStart))
			incomeGain, incomeStart = 0, now
		end
		setNutrients(n)
		flightLabel.Text = string.format("SPREADING  %d", inFlight)
		if colonies ~= nil then -- the server sends the board about once a second; keep the last one between
			updateBoard(colonies)
			table.clear(boardNameOf)
			if type(colonies) == "table" then
				for _, c in colonies do
					if type(c) == "table" and type(c.id) == "number" and c.name ~= nil then
						boardNameOf[c.id] = tostring(c.name)
					end
				end
			end
		end
		if not myId then
			return
		elseif spawned and not alive then
			hint.Text = "YOUR COLONY WAS WIPED OUT"
			hint.TextColor3 = DANGER
		elseif spawned then
			hint.Text = "CLICK A NEIGHBOUR TO SPREAD"
			hint.TextColor3 = TEXT
		else
			hint.Text = "CLICK LAND TO PLANT YOUR COLONY"
			hint.TextColor3 = TEXT
		end
	end
)

----------------------------------------------------------------------------
-- Hover highlight: a neon outline around the tile under the mouse, so the
-- player sees exactly which tile a click will hit. Uses the same tile math
-- as tileUnderMouse (image top-left = offset, image size = baseSize() * zoom).

local HOVER_MIN = 6
local hover = Instance.new("Frame")
hover.Name = "Hover"
hover.BackgroundTransparency = 1
hover.BorderSizePixel = 0
hover.Active = false
hover.Visible = false
hover.ZIndex = 3
hover.Parent = mapFrame
local HOVER_COLOR = rgb(Config.HoverColor)
local hoverStroke = addStroke(hover, HOVER_COLOR, 2)

-- Tooltip next to the hover outline: country, terrain and owner.
local TERRAIN_NAMES: { [string]: string } = {
	w = "Deep Ocean",
	s = "Shallow Water",
	p = "Plains",
	f = "Forest",
	j = "Jungle",
	d = "Desert",
	t = "Tundra",
	h = "Hills",
	m = "Mountains",
	i = "Ice",
}

local function terrainName(letter: string): string?
	local t = CFG.Terrain
	if type(t) == "table" and type(t[letter]) == "table" and type(t[letter].name) == "string" then
		return t[letter].name
	end
	return TERRAIN_NAMES[letter]
end

local tip = Instance.new("Frame")
tip.Name = "Tooltip"
tip.AutomaticSize = Enum.AutomaticSize.XY
tip.Size = UDim2.fromOffset(0, 0)
tip.Active = false
tip.Visible = false
tip.ZIndex = 4
stylePanel(tip)
tip.Parent = mapFrame
local tipPad = Instance.new("UIPadding")
tipPad.PaddingLeft = UDim.new(0, 8)
tipPad.PaddingRight = UDim.new(0, 8)
tipPad.PaddingTop = UDim.new(0, 5)
tipPad.PaddingBottom = UDim.new(0, 5)
tipPad.Parent = tip
local tipLayout = Instance.new("UIListLayout")
tipLayout.FillDirection = Enum.FillDirection.Vertical
tipLayout.SortOrder = Enum.SortOrder.LayoutOrder
tipLayout.Padding = UDim.new(0, 2)
tipLayout.Parent = tip

local function tipLine(name: string, order: number, color: Color3): TextLabel
	local l = makeLabel(name, tip)
	l.AutomaticSize = Enum.AutomaticSize.XY
	l.Size = UDim2.fromOffset(0, 16)
	l.TextSize = 14
	l.TextXAlignment = Enum.TextXAlignment.Left
	l.TextColor3 = color
	l.LayoutOrder = order
	l.ZIndex = 3
	return l
end
local tipAction = tipLine("Action", 0, TEXT)
local tipCountry = tipLine("Country", 1, ACCENT)
local tipTerrain = tipLine("Terrain", 2, TEXT)
local tipOwner = tipLine("Owner", 3, TEXT)
local tipGrowth = tipLine("Growth", 4, GOLD)

local function setLine(l: TextLabel, text: string?)
	if text then
		if l.Text ~= text then
			l.Text = text
		end
		l.Visible = true
	else
		l.Visible = false
	end
end

local function ownerName(o: number): string
	if myId ~= nil and o == myId then
		return "Your colony"
	end
	return boardNameOf[o] or ("Colony #" .. o)
end

local function updateTooltip(i: number, anchor: Vector2, box: Vector2)
	local o = ownerAt(i)
	local letter = string.char(math.max(buffer.readu8(terrainAt, i), 1))
	local cIdx = buffer.readu16(countryAt, i * 2)
	local country = if cIdx > 0 then countryNames[cIdx] else nil
	local isWater = o == WATER or letter == "w" or letter == "s"
	if isWater and not country then
		setLine(tipCountry, "Ocean")
		setLine(tipTerrain, nil)
	else
		setLine(tipCountry, country or (if isWater then "Ocean" else "Unclaimed land"))
		setLine(tipTerrain, terrainName(letter))
	end
	if o ~= WATER and o ~= NEUTRAL then
		setLine(tipOwner, ownerName(o))
		tipOwner.TextColor3 = rgb(colorForId(o))
	else
		setLine(tipOwner, nil)
	end
	local g = growthAt[i]
	if g then
		setLine(tipGrowth, string.format("%s  LV %d", growthName(g.kind), g.level))
		tipGrowth.TextColor3 = if g.owner >= 1 and g.owner <= 254 then rgb(colorForId(g.owner)) else GOLD
	else
		setLine(tipGrowth, nil)
	end
	-- To the right of the outline; flip to the left near the screen edge.
	local ts = tip.AbsoluteSize
	local screen = mapFrame.AbsoluteSize
	local px = anchor.X + box.X + 10
	if px + ts.X > screen.X - 4 then
		px = anchor.X - 10 - ts.X
	end
	local py = math.clamp(anchor.Y + box.Y / 2 - ts.Y / 2, 4, math.max(4, screen.Y - ts.Y - 4))
	tip.Position = UDim2.fromOffset(px, py)
	tip.Visible = true
end

----------------------------------------------------------------------------
-- Neighbour helpers (x wraps around the world, y does not; same as paint()).

local function touchesOwner(i: number, o: number): boolean
	local x = i % w
	if ownerAt(if x == 0 then i + w - 1 else i - 1) == o then
		return true
	end
	if ownerAt(if x == w - 1 then i - w + 1 else i + 1) == o then
		return true
	end
	if i >= w and ownerAt(i - w) == o then
		return true
	end
	if i + w < tileCount and ownerAt(i + w) == o then
		return true
	end
	return false
end

-- Does any tile of colony `o` share a border with colony `me`?
local function colonyTouches(o: number, me: number): boolean
	for j = 0, tileCount - 1 do
		if buffer.readu8(owner, j) == o and touchesOwner(j, me) then
			return true
		end
	end
	return false
end

-- Is the neutral land region containing `start` connected to colony `me`?
-- (A neutral attack spreads into every neutral tile on your border, so a
-- region that does not touch you can only be reached by sea.)
local visitMark = buffer.create(tileCount * 4)
local visitGen = 0
local function neutralRegionTouches(start: number, me: number): boolean
	visitGen += 1
	local gen = visitGen
	local stack: { number } = { start }
	buffer.writeu32(visitMark, start * 4, gen)
	local found = false
	local function step(n: number)
		local o = buffer.readu8(owner, n)
		if o == me then
			found = true
		elseif o == NEUTRAL and buffer.readu32(visitMark, n * 4) ~= gen then
			buffer.writeu32(visitMark, n * 4, gen)
			table.insert(stack, n)
		end
	end
	while #stack > 0 and not found do
		local i = table.remove(stack) :: number
		local x = i % w
		step(if x == 0 then i + w - 1 else i - 1)
		step(if x == w - 1 then i - w + 1 else i + 1)
		if i >= w then
			step(i - w)
		end
		if i + w < tileCount then
			step(i + w)
		end
	end
	return found
end

----------------------------------------------------------------------------
-- Map overlay: growth icons and rafts, drawn above the map image and kept
-- in place on pan / zoom. Instances are pooled.

local overlay = Instance.new("Frame")
overlay.Name = "Overlay"
overlay.BackgroundTransparency = 1
overlay.BorderSizePixel = 0
overlay.Size = UDim2.fromScale(1, 1)
overlay.Active = false
overlay.ZIndex = 2
overlay.Parent = mapFrame

local ICON_MIN = if type(CFG.GrowthIconMin) == "number" then CFG.GrowthIconMin else 8
local ICON_MAX = if type(CFG.GrowthIconMax) == "number" then CFG.GrowthIconMax else 28

local function ownerColor(o: number): Color3
	return if o >= 1 and o <= 254 then rgb(colorForId(o)) else TEXT
end

type Icon = { root: Frame, stroke: UIStroke, label: TextLabel, kind: string }
local iconPools: { [string]: { Icon } } = {}
local activeIcons: { { icon: Icon, g: Growth } } = {}

local function makeIcon(kind: string): Icon
	local root = Instance.new("Frame")
	root.Name = "Growth_" .. kind
	root.AnchorPoint = Vector2.new(0.5, 0.5)
	root.BackgroundTransparency = 1
	root.BorderSizePixel = 0
	root.Active = false
	root.Parent = overlay
	local _, stroke = makeShape(kind, root, ACCENT)
	local label = Instance.new("TextLabel")
	label.Name = "Level"
	label.BackgroundTransparency = 1
	label.Size = UDim2.fromScale(1, 1)
	label.FontFace = FONT
	label.TextScaled = true
	label.TextStrokeColor3 = PANEL
	label.TextStrokeTransparency = 0.2
	label.ZIndex = 2
	label.Parent = root
	local limit = Instance.new("UITextSizeConstraint")
	limit.MinTextSize = 6
	limit.MaxTextSize = 14
	limit.Parent = label
	return { root = root, stroke = stroke, label = label, kind = kind }
end

local function acquireIcon(kind: string): Icon
	local pool = iconPools[kind]
	local icon = if pool and #pool > 0 then table.remove(pool) :: Icon else makeIcon(kind)
	icon.root.Visible = true
	return icon
end

onGrowthsChanged = function()
	for _, a in activeIcons do
		a.icon.root.Visible = false
		local pool = iconPools[a.icon.kind]
		if not pool then
			pool = {}
			iconPools[a.icon.kind] = pool
		end
		table.insert(pool, a.icon)
	end
	table.clear(activeIcons)
	for _, g in growthList do
		local icon = acquireIcon(g.kind)
		local c = ownerColor(g.owner)
		icon.stroke.Color = c
		icon.label.TextColor3 = c
		icon.label.Text = tostring(g.level)
		table.insert(activeIcons, { icon = icon, g = g })
	end
	refreshBuildButtons()
end

-- Rafts (spore rafts and trade pods) at float tile coordinates.
type Raft = {
	root: Frame,
	tx: number,
	ty: number,
	dx: number,
	dy: number,
	gen: number,
	trade: boolean,
	owner: number,
}
local rafts: { [any]: Raft } = {}
local raftPool: { Frame } = {}
local raftGen = 0

local function acquireRaftFrame(): Frame
	local f = table.remove(raftPool)
	if f then
		f.Visible = true
		return f
	end
	local root = Instance.new("Frame")
	root.Name = "Raft"
	root.AnchorPoint = Vector2.new(0.5, 0.5)
	root.BorderSizePixel = 0
	root.Active = false
	root.ZIndex = 3
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(0.5, 0)
	corner.Parent = root
	addStroke(root, PANEL, 1.5)
	root.Parent = overlay
	return root
end

local MAX_RAFTS = if type(CFG.MaxRaftsPerPlayer) == "number" then CFG.MaxRaftsPerPlayer else math.huge

local function myRaftsAtSea(): number
	local n = 0
	for _, e in rafts do
		if not e.trade and e.owner == myId then
			n += 1
		end
	end
	return n
end

local function setRafts(list: any)
	raftGen += 1
	if type(list) == "table" then
		for _, r in list do
			if type(r) == "table" and r.id ~= nil and type(r.x) == "number" and type(r.y) == "number" then
				local rx: number, ry: number = r.x, r.y
				local e: Raft? = rafts[r.id]
				if not e then
					local root = acquireRaftFrame()
					local trade = r.kind == "trade"
					local o = if type(r.owner) == "number" then r.owner else 0
					local c = ownerColor(o)
					root.BackgroundColor3 = if trade then c:Lerp(GOLD, 0.65) else c
					local stroke = root:FindFirstChildOfClass("UIStroke")
					if stroke then
						stroke.Color = if trade then c else PANEL
					end
					e = { root = root, tx = rx, ty = ry, dx = rx, dy = ry, gen = raftGen, trade = trade, owner = o }
					rafts[r.id] = e
				end
				local cur = e :: Raft
				if math.abs(rx - cur.dx) > w / 2 then
					cur.dx = rx -- wrapped around the date line: jump instead of sliding across the map
				end
				cur.tx, cur.ty, cur.gen = rx, ry, raftGen
			end
		end
	end
	for id, e in rafts do
		if e.gen ~= raftGen then
			e.root.Visible = false
			table.insert(raftPool, e.root)
			rafts[id] = nil
		end
	end
end

RunService.RenderStepped:Connect(function(dt: number)
	local size = baseSize() * zoom
	local cellX = size.X / w
	local screen = mapFrame.AbsoluteSize
	local iconPx = math.clamp(cellX * 1.3, ICON_MIN, ICON_MAX)
	local iconSize = UDim2.fromOffset(iconPx, iconPx)
	for _, a in activeIcons do
		local t = a.g.tile
		local p = offset + Vector2.new(((t % w) + 0.5) / w, ((t // w) + 0.5) / h) * size
		local root = a.icon.root
		local vis = p.X > -iconPx and p.Y > -iconPx and p.X < screen.X + iconPx and p.Y < screen.Y + iconPx
		root.Visible = vis
		if vis then
			root.Position = UDim2.fromOffset(p.X, p.Y)
			root.Size = iconSize
		end
	end
	if next(rafts) ~= nil then
		local alpha = 1 - math.exp(-dt * 12)
		local raftPx = math.clamp(cellX * 0.9, 6, 16)
		local tradePx = math.max(4, raftPx * 0.65)
		for _, e in rafts do
			e.dx += (e.tx - e.dx) * alpha
			e.dy += (e.ty - e.dy) * alpha
			-- +0.5: tile coordinates count from the tile's corner, draw at its centre
			local p = offset + Vector2.new(e.dx / w, e.dy / h) * size
			local px = if e.trade then tradePx else raftPx
			e.root.Position = UDim2.fromOffset(p.X, p.Y)
			e.root.Size = UDim2.fromOffset(px, px)
		end
	end
end)

-- Hook the phase 3 remotes without blocking if the server does not have them.
local function hookRemote(name: string, fn: (any) -> ())
	local ev = net:FindFirstChild(name)
	if ev and ev:IsA("RemoteEvent") then
		ev.OnClientEvent:Connect(fn)
		return
	end
	task.spawn(function()
		local e = net:WaitForChild(name, 30)
		if e and e:IsA("RemoteEvent") then
			(e :: RemoteEvent).OnClientEvent:Connect(fn)
		else
			warn("[Sporefall] remote " .. name .. " not found; feature disabled")
		end
	end)
end

setGrowths(snapGrowths)
hookRemote("Growths", setGrowths)
hookRemote("Rafts", setRafts)

----------------------------------------------------------------------------
-- Placement checks (client-side guess; the server decides).

local function costText(cost: number?): string
	return if cost == nil then "?" elseif cost == math.huge then "-" else tostring(math.ceil(cost))
end

local SPACING = if type(CFG.GrowthMinSpacing) == "number" then CFG.GrowthMinSpacing else 0

-- Is another of your growths within GrowthMinSpacing tiles (Chebyshev, x wraps)?
local function tooCloseToOwnGrowth(i: number): boolean
	if SPACING <= 0 then
		return false
	end
	local x, y = i % w, i // w
	for _, g in growthList do
		if g.owner == myId and g.tile ~= i then
			local dx = math.abs(g.tile % w - x)
			dx = math.min(dx, w - dx)
			if dx <= SPACING and math.abs(g.tile // w - y) <= SPACING then
				return true
			end
		end
	end
	return false
end

-- Returns whether `kind` can be built / upgraded on tile `i`, and the tooltip text.
local function evalPlacement(i: number, kind: string): (boolean, string)
	if not myId then
		return false, "Spectating"
	elseif not spawned then
		return false, "Plant your colony first"
	elseif not alive then
		return false, "Your colony was wiped out"
	end
	if ownerAt(i) ~= myId then
		return false, "Build on your own land"
	end
	local name = growthName(kind)
	local cost = growthCost(kind)
	local text: string
	local g = growthAt[i]
	if g then
		if g.kind ~= kind then
			return false, "Tile has a " .. growthName(g.kind)
		end
		if g.level >= growthMaxLevel(kind) then
			return false, name .. " is at max level"
		end
		text = string.format("Upgrade to level %d (%s)", g.level + 1, costText(cost))
	else
		local def = growthDef(kind)
		local coastal = if def and def.coastal ~= nil then def.coastal == true else kind == "dock"
		if coastal and not touchesOwner(i, WATER) then
			return false, name .. " must touch water"
		end
		if tooCloseToOwnGrowth(i) then
			return false, "Too close to another growth"
		end
		text = string.format("Build %s (%s)", name, costText(cost))
	end
	if cost and nutrients < cost then
		return false, string.format("%s - need %s nutrients", text, costText(cost))
	end
	return true, text
end

RunService.RenderStepped:Connect(function()
	local i = tileUnderMouse()
	if not i then
		hover.Visible = false
		tip.Visible = false
		return
	end
	local x, y = i % w, i // w
	local size = baseSize() * zoom
	local cell = size / Vector2.new(w, h)
	local box = Vector2.new(math.max(cell.X, HOVER_MIN), math.max(cell.Y, HOVER_MIN))
	local pos = offset + Vector2.new(x / w, y / h) * size + (cell - box) / 2
	hover.Position = UDim2.fromOffset(pos.X, pos.Y)
	hover.Size = UDim2.fromOffset(box.X, box.Y)
	hover.Visible = true
	if placingKind then
		local ok, text = evalPlacement(i, placingKind)
		local c = if ok then VALID else INVALID
		hoverStroke.Color = c
		tipAction.TextColor3 = c
		setLine(tipAction, text)
	else
		hoverStroke.Color = HOVER_COLOR
		setLine(tipAction, nil)
	end
	updateTooltip(i, pos, box)
end)

----------------------------------------------------------------------------
-- Input

local NUMBER_KEYS: { [Enum.KeyCode]: number } = {
	[Enum.KeyCode.One] = 1,
	[Enum.KeyCode.Two] = 2,
	[Enum.KeyCode.Three] = 3,
	[Enum.KeyCode.Four] = 4,
}

local BUILD_KEY_INDEX: { [Enum.KeyCode]: number } = {}
for k, key in BUILD_KEYS do
	if k <= #GROWTH_ORDER then
		BUILD_KEY_INDEX[key] = k
	end
end

local panning = false
local panLast = Vector2.zero
local rightDownAt = Vector2.zero
local CLICK_SLOP = 6 -- px a right press may move and still count as a click (cancel)

local function shiftHeld(): boolean
	return UserInputService:IsKeyDown(Enum.KeyCode.LeftShift) or UserInputService:IsKeyDown(Enum.KeyCode.RightShift)
end

local function placeAt(i: number, kind: string)
	local ok, text = evalPlacement(i, kind)
	if not ok then
		showToast(string.upper(text), INVALID)
		return
	end
	local k = table.find(GROWTH_ORDER, kind)
	if not k then
		return
	end
	Action:FireServer("build", i, k)
	if not shiftHeld() then
		setPlacing(nil)
	end
end

local function onClick()
	if not myId or (spawned and not alive) then
		return
	end
	local i = tileUnderMouse()
	if not i then
		return
	end
	if placingKind then
		placeAt(i, placingKind)
		return
	end
	local me = myId :: number
	local o = ownerAt(i)
	if not spawned then
		if o == NEUTRAL then
			Action:FireServer("spawn", i, share)
		end
	elseif o ~= WATER and o ~= me then
		-- Reachable by land: the tile touches you, or (attacks hit a whole
		-- colony) its colony / neutral region shares a border with you.
		local byLand = touchesOwner(i, me)
			or (if o == NEUTRAL then neutralRegionTouches(i, me) else colonyTouches(o, me))
		if byLand then
			Action:FireServer("attack", i, share)
		elseif hasDock() and myRaftsAtSea() >= MAX_RAFTS then
			showToast(string.format("ALL %d RAFTS ARE AT SEA", MAX_RAFTS), DANGER)
		elseif hasDock() then
			Action:FireServer("raft", i, share)
			showToast("RAFT LAUNCHED", ACCENT)
		else
			showToast("NEED A SPORE DOCK TO CROSS WATER", DANGER)
		end
	end
end

UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
	if input.KeyCode == Enum.KeyCode.Escape and placingKind then
		setPlacing(nil)
		return
	end
	if processed then
		return
	end
	if input.UserInputType == Enum.UserInputType.MouseButton1 then
		onClick()
	elseif input.UserInputType == Enum.UserInputType.MouseButton2 then
		panning = true
		panLast = UserInputService:GetMouseLocation()
		rightDownAt = panLast
	elseif input.UserInputType == Enum.UserInputType.Keyboard then
		local k = NUMBER_KEYS[input.KeyCode]
		local b = BUILD_KEY_INDEX[input.KeyCode]
		if k then
			selectPreset(k)
		elseif b then
			togglePlacing(b)
		elseif input.KeyCode == Enum.KeyCode.Comma then
			stepSpeed(-1)
		elseif input.KeyCode == Enum.KeyCode.Period then
			stepSpeed(1)
		end
	end
end)

UserInputService.InputEnded:Connect(function(input: InputObject)
	if input.UserInputType == Enum.UserInputType.MouseButton2 then
		panning = false
		-- A right click (not a drag) cancels placement mode.
		if placingKind and (UserInputService:GetMouseLocation() - rightDownAt).Magnitude <= CLICK_SLOP then
			setPlacing(nil)
		end
	end
end)

UserInputService.InputChanged:Connect(function(input: InputObject, processed: boolean)
	if input.UserInputType == Enum.UserInputType.MouseMovement then
		if panning then
			local m = UserInputService:GetMouseLocation()
			offset += m - panLast
			panLast = m
			applyView()
		end
	elseif input.UserInputType == Enum.UserInputType.MouseWheel and not processed then
		local factor = if input.Position.Z > 0 then 1.25 else 1 / 1.25
		zoomAt(mouseInFrame(), factor)
	end
end)
