--!strict
-- Sporefall client: draws the world grid into an EditableImage, handles
-- clicks / zoom / pan and shows the HUD. The server is authoritative; this
-- script only mirrors the owner grid and sends requests.

local Players = game:GetService("Players")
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

local okSnap, w: number, h: number, snapshot: buffer, myId: number?, snapTick: number = pcall(function()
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
-- Colours: one packed RGBA u32 per owner code, full and dimmed.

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

local fullColor = buffer.create(256 * 4)
local dimColor = buffer.create(256 * 4)
do
	local function set(code: number, c: { number }, dimmable: boolean)
		buffer.writeu32(fullColor, code * 4, packC(c))
		local k = if dimmable then Config.InteriorDim else 1
		buffer.writeu32(dimColor, code * 4, pack(c[1] * k, c[2] * k, c[3] * k))
	end
	-- Water and neutral land are drawn flat; only colonies get bright borders.
	set(NEUTRAL, Config.NeutralColor, false)
	set(WATER, Config.WaterColor, false)
	for id = 1, 254 do
		set(id, colorForId(id), true)
	end
end
local WATER_PX = packC(Config.WaterColor)
local GRID_PX = packC(Config.WaterGridColor)
local COAST_PX = packC(Config.CoastColor)
local GRID_N = math.max(0, math.floor(Config.WaterGridSpacing))

local owner = snapshot -- local mirror of the owner grid (u8 per tile)
local pixels = buffer.create(tileCount * 4)
local imageSize = Vector2.new(w, h)

local function ownerAt(i: number): number
	return buffer.readu8(owner, i)
end

local function paint(i: number)
	local o = buffer.readu8(owner, i)
	local x = i % w
	local px: number
	if o == WATER then
		-- Faint retro grid: every Nth row/column of water is slightly lighter.
		local y = i // w
		px = if GRID_N > 0 and (x % GRID_N == 0 or y % GRID_N == 0) then GRID_PX else WATER_PX
	else
		local left = buffer.readu8(owner, if x == 0 then i + w - 1 else i - 1)
		local right = buffer.readu8(owner, if x == w - 1 then i - w + 1 else i + 1)
		local up = if i >= w then buffer.readu8(owner, i - w) else o
		local down = if i + w < tileCount then buffer.readu8(owner, i + w) else o
		if o == NEUTRAL then
			-- Neutral land touching water glows as a cyan coastline.
			local coast = left == WATER or right == WATER or up == WATER or down == WATER
			px = if coast then COAST_PX else buffer.readu32(fullColor, o * 4)
		else
			local border = left ~= o or right ~= o or up ~= o or down ~= o
			px = buffer.readu32(if border then fullColor else dimColor, o * 4)
		end
	end
	buffer.writeu32(pixels, i * 4, px)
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
hud.Size = UDim2.fromOffset(280, 4 * 26 + 16)
hud.Position = UDim2.fromOffset(12, 60)
stylePanel(hud)
hud.Parent = gui

local sporesLabel = makeLabel("Spores", hud)
local tilesLabel = makeLabel("Tiles", hud)
local nutrientsLabel = makeLabel("Nutrients", hud)
local flightLabel = makeLabel("InFlight", hud)
for k, l in { sporesLabel, tilesLabel, nutrientsLabel, flightLabel } do
	l.Size = UDim2.new(1, -24, 0, 24)
	l.Position = UDim2.fromOffset(12, 8 + (k - 1) * 26)
	l.TextXAlignment = Enum.TextXAlignment.Left
	l.TextSize = 16
end
nutrientsLabel.TextColor3 = GOLD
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

local spawned = false
local alive = true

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
		colonies: any
	)
		spawned = isSpawned
		alive = isAlive
		sporesLabel.Text = string.format("SPORES  %d / %d", spores, cap)
		tilesLabel.Text = string.format("TILES  %d", tiles)
		nutrientsLabel.Text = string.format("NUTRIENTS  %d", math.floor(if type(nutrients) == "number" then nutrients else 0))
		flightLabel.Text = string.format("SPREADING  %d", inFlight)
		if colonies ~= nil then -- the server sends the board about once a second; keep the last one between
			updateBoard(colonies)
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
hover.ZIndex = 2
hover.Parent = mapFrame
addStroke(hover, rgb(Config.HoverColor), 2)

RunService.RenderStepped:Connect(function()
	local i = tileUnderMouse()
	if not i then
		hover.Visible = false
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
end)

----------------------------------------------------------------------------
-- Input

local NUMBER_KEYS: { [Enum.KeyCode]: number } = {
	[Enum.KeyCode.One] = 1,
	[Enum.KeyCode.Two] = 2,
	[Enum.KeyCode.Three] = 3,
	[Enum.KeyCode.Four] = 4,
}

local panning = false
local panLast = Vector2.zero

local function onClick()
	if not myId or (spawned and not alive) then
		return
	end
	local i = tileUnderMouse()
	if not i then
		return
	end
	local o = ownerAt(i)
	if not spawned then
		if o == NEUTRAL then
			Action:FireServer("spawn", i, share)
		end
	elseif o ~= WATER and o ~= myId then
		Action:FireServer("attack", i, share)
	end
end

UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
	if processed then
		return
	end
	if input.UserInputType == Enum.UserInputType.MouseButton1 then
		onClick()
	elseif input.UserInputType == Enum.UserInputType.MouseButton2 then
		panning = true
		panLast = UserInputService:GetMouseLocation()
	elseif input.UserInputType == Enum.UserInputType.Keyboard then
		local k = NUMBER_KEYS[input.KeyCode]
		if k then
			selectPreset(k)
		end
	end
end)

UserInputService.InputEnded:Connect(function(input: InputObject)
	if input.UserInputType == Enum.UserInputType.MouseButton2 then
		panning = false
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
