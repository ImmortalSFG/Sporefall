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

local function makeLabel(name: string, parent: Instance): TextLabel
	local l = Instance.new("TextLabel")
	l.Name = name
	l.BackgroundTransparency = 1
	l.TextColor3 = Color3.new(1, 1, 1)
	l.TextStrokeTransparency = 0.4
	l.Font = Enum.Font.GothamBold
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
	l.TextColor3 = Color3.fromRGB(255, 120, 120)
	l.Text = message
	l.ZIndex = 10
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

local fullColor = buffer.create(256 * 4)
local dimColor = buffer.create(256 * 4)
do
	local function set(code: number, c: { number }, dimmable: boolean)
		buffer.writeu32(fullColor, code * 4, pack(c[1], c[2], c[3]))
		local k = if dimmable then Config.InteriorDim else 1
		buffer.writeu32(dimColor, code * 4, pack(c[1] * k, c[2] * k, c[3] * k))
	end
	-- Water and neutral land are drawn flat; only colonies get bright borders.
	set(NEUTRAL, Config.NeutralColor, false)
	set(WATER, Config.WaterColor, false)
	local n = #Config.PlayerColors
	for id = 1, 254 do
		set(id, Config.PlayerColors[((id - 1) % n) + 1], true)
	end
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

local owner = snapshot -- local mirror of the owner grid (u8 per tile)
local pixels = buffer.create(tileCount * 4)
local imageSize = Vector2.new(w, h)

local function ownerAt(i: number): number
	return buffer.readu8(owner, i)
end

local function paint(i: number)
	local o = buffer.readu8(owner, i)
	local x = i % w
	local border = false
	if o ~= WATER and o ~= NEUTRAL then
		local left = if x == 0 then i + w - 1 else i - 1
		local right = if x == w - 1 then i - w + 1 else i + 1
		border = buffer.readu8(owner, left) ~= o
			or buffer.readu8(owner, right) ~= o
			or (i >= w and buffer.readu8(owner, i - w) ~= o)
			or (i + w < tileCount and buffer.readu8(owner, i + w) ~= o)
	end
	local src = if border or o == WATER or o == NEUTRAL then fullColor else dimColor
	buffer.writeu32(pixels, i * 4, buffer.readu32(src, o * 4))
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

local hud = Instance.new("Frame")
hud.Name = "Hud"
hud.Size = UDim2.fromOffset(260, 96)
hud.Position = UDim2.fromOffset(12, 60)
hud.BackgroundColor3 = Color3.new(0, 0, 0)
hud.BackgroundTransparency = 0.45
hud.BorderSizePixel = 0
hud.Parent = gui
Instance.new("UICorner").Parent = hud

local sporesLabel = makeLabel("Spores", hud)
local tilesLabel = makeLabel("Tiles", hud)
local flightLabel = makeLabel("InFlight", hud)
for k, l in { sporesLabel, tilesLabel, flightLabel } do
	l.Size = UDim2.new(1, -20, 0, 26)
	l.Position = UDim2.fromOffset(10, 6 + (k - 1) * 28)
	l.TextXAlignment = Enum.TextXAlignment.Left
end
sporesLabel.Text = "Spores: -"
tilesLabel.Text = "Tiles: 0"
flightLabel.Text = "Spreading: 0"

local hint = makeLabel("Hint", gui)
hint.Size = UDim2.new(1, 0, 0, 36)
hint.Position = UDim2.fromOffset(0, 14)
hint.TextSize = 22
hint.Text = if myId then "Click land to plant your colony" else "The server is full - spectating"

local bar = Instance.new("Frame")
bar.Name = "SendBar"
bar.AnchorPoint = Vector2.new(0.5, 1)
bar.Position = UDim2.new(0.5, 0, 1, -16)
bar.Size = UDim2.fromOffset(#Config.SendPresets * 86 + 90, 48)
bar.BackgroundColor3 = Color3.new(0, 0, 0)
bar.BackgroundTransparency = 0.45
bar.BorderSizePixel = 0
bar.Parent = gui
Instance.new("UICorner").Parent = bar
local barLayout = Instance.new("UIListLayout")
barLayout.FillDirection = Enum.FillDirection.Horizontal
barLayout.HorizontalAlignment = Enum.HorizontalAlignment.Center
barLayout.VerticalAlignment = Enum.VerticalAlignment.Center
barLayout.Padding = UDim.new(0, 6)
barLayout.SortOrder = Enum.SortOrder.LayoutOrder
barLayout.Parent = bar

local sendTitle = makeLabel("SendTitle", bar)
sendTitle.Size = UDim2.fromOffset(70, 36)
sendTitle.Text = "Send"
sendTitle.LayoutOrder = 0

local share = Config.DefaultSend
local presetButtons: { TextButton } = {}

local function refreshButtons()
	for k, b in presetButtons do
		local selected = math.abs(Config.SendPresets[k] - share) < 1e-6
		b.BackgroundColor3 = if selected then Color3.fromRGB(120, 255, 160) else Color3.fromRGB(40, 48, 40)
		b.TextColor3 = if selected then Color3.new(0, 0, 0) else Color3.new(1, 1, 1)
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
	b.Size = UDim2.fromOffset(80, 36)
	b.LayoutOrder = k
	b.AutoButtonColor = true
	b.BorderSizePixel = 0
	b.Font = Enum.Font.GothamBold
	b.TextSize = 16
	b.Text = string.format("%d%%  [%d]", math.floor(v * 100 + 0.5), k)
	b.Parent = bar
	Instance.new("UICorner").Parent = b
	b.Activated:Connect(function()
		selectPreset(k)
	end)
	presetButtons[k] = b
end
refreshButtons()

local spawned = false
local alive = true

StatsEvent.OnClientEvent:Connect(
	function(spores: number, cap: number, tiles: number, inFlight: number, isSpawned: boolean, isAlive: boolean, _id: number)
		spawned = isSpawned
		alive = isAlive
		sporesLabel.Text = string.format("Spores: %d / %d", spores, cap)
		tilesLabel.Text = string.format("Tiles: %d", tiles)
		flightLabel.Text = string.format("Spreading: %d", inFlight)
		if not myId then
			return
		elseif spawned and not alive then
			hint.Text = "Your colony was wiped out"
			hint.TextColor3 = Color3.fromRGB(255, 120, 120)
		elseif spawned then
			hint.Text = "Click a neighbour to spread"
		else
			hint.Text = "Click land to plant your colony"
		end
	end
)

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
