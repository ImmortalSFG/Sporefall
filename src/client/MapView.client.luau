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
local WITHERED = 254 -- blighted land left by a Wither Pod; neutral for clicks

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

-- Dark translucent navy-to-violet panel with a cyan-to-magenta neon outline.
-- Panels fade in whenever they are shown.
local function stylePanel(f: GuiObject)
	f.BackgroundColor3 = Color3.new(1, 1, 1)
	f.BackgroundTransparency = Config.UiPanelTransparency
	f.BorderSizePixel = 0
	addCorner(f, 8)
	local bg = Instance.new("UIGradient")
	bg.Color = ColorSequence.new(rgb(Config.UiPanelColor), Color3.fromRGB(28, 10, 52))
	bg.Rotation = 90
	bg.Parent = f
	local st = addStroke(f, Color3.new(1, 1, 1), 1.5)
	local sg = Instance.new("UIGradient")
	sg.Color = ColorSequence.new({
		ColorSequenceKeypoint.new(0, ACCENT),
		ColorSequenceKeypoint.new(0.55, Color3.fromRGB(120, 140, 255)),
		ColorSequenceKeypoint.new(1, Color3.fromRGB(230, 80, 255)),
	})
	sg.Rotation = 35
	sg.Parent = st
	local base = f.BackgroundTransparency
	f:GetPropertyChangedSignal("Visible"):Connect(function()
		if f.Visible then
			local TweenService = game:GetService("TweenService")
			local info = TweenInfo.new(0.18, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
			f.BackgroundTransparency = 1
			st.Transparency = 1
			TweenService:Create(f, info, { BackgroundTransparency = base }):Play()
			TweenService:Create(st, info, { Transparency = 0 }):Play()
		end
	end)
end

-- Hover and press feel for any button: brighter outline on hover, a quick
-- squash on press.
local function animateButton(b: GuiButton, stroke: UIStroke?)
	local TweenService = game:GetService("TweenService")
	local sc = Instance.new("UIScale")
	sc.Parent = b
	local fast = TweenInfo.new(0.12, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	local base = if stroke then stroke.Thickness else 1
	b.MouseEnter:Connect(function()
		TweenService:Create(sc, fast, { Scale = 1.06 }):Play()
		if stroke then
			TweenService:Create(stroke, fast, { Thickness = base + 1 }):Play()
		end
	end)
	b.MouseLeave:Connect(function()
		TweenService:Create(sc, fast, { Scale = 1 }):Play()
		if stroke then
			TweenService:Create(stroke, fast, { Thickness = base }):Play()
		end
	end)
	b.MouseButton1Down:Connect(function()
		TweenService:Create(sc, TweenInfo.new(0.06), { Scale = 0.94 }):Play()
	end)
	b.MouseButton1Up:Connect(function()
		TweenService:Create(sc, TweenInfo.new(0.2, Enum.EasingStyle.Back, Enum.EasingDirection.Out), { Scale = 1.06 }):Play()
	end)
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

local okSnap, w: number, h: number, snapOwner: buffer, myId: number?, snapTick: number, snapGrowths: any, snapNames: any = pcall(
	function()
		return GetSnapshot:InvokeServer()
	end
)
if
	not okSnap
	or type(w) ~= "number"
	or type(h) ~= "number"
	or w < 1
	or h < 1
	or typeof(snapOwner) ~= "buffer"
then
	fatal("Could not fetch the world from the server.")
	return
end
w, h = math.floor(w), math.floor(h)
local tileCount = w * h
if type(snapTick) ~= "number" then
	snapTick = -math.huge
end

-- BEGIN decodeOwner (also used by the offline RLE test)
-- Owner grid from the snapshot: 5-byte records (u8 owner, u32 run length),
-- row-major. A buffer of exactly w*h bytes is the old raw u8-per-tile grid.
-- Runs past the end are clipped; a short stream leaves the rest as 0 (neutral).
local function decodeOwner(src: buffer, count: number): buffer
	local len = buffer.len(src)
	if len == count then
		local out = buffer.create(count)
		buffer.copy(out, 0, src, 0, count)
		return out
	end
	local out = buffer.create(count)
	local pos = 0
	for o = 0, len - 5, 5 do
		if pos >= count then
			break
		end
		local v = buffer.readu8(src, o)
		local run = math.min(buffer.readu32(src, o + 1), count - pos)
		if v ~= 0 and run > 0 then
			buffer.fill(out, pos, v, run)
		end
		pos += run
	end
	return out
end
-- END decodeOwner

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
	if id == 252 then -- Superflora of Life (blasted land nobody owns)
		local c = (Config :: any).SuperfloraColor
		return if type(c) == "table" then c else { 70, 255, 110 }
	end
	local n = #Config.PlayerColors
	return Config.PlayerColors[((id - 1) % n) + 1]
end

local CFG: any = Config -- for optional keys that may not exist yet

-- Optional terrain / country data from the generated world map.
-- The server names the map module in ReplicatedStorage's "SporefallMap"
-- attribute (the host can pick a continent map before a match).
local WorldMap: any = nil
do
	local name = ReplicatedStorage:GetAttribute("SporefallMap")
	local mod = Shared:FindFirstChild(if type(name) == "string" then name else "WorldMap")
		or Shared:WaitForChild(if type(name) == "string" then name else "WorldMap", 10)
	if mod and mod:IsA("ModuleScript") then
		local ok, res = pcall(require, mod)
		if ok and type(res) == "table" then
			WorldMap = res
		end
	end
	-- A new map means a new grid size, image and HUD: restart every client
	-- script (and their screens) so they start over on the new map. Also when
	-- the snapshot and the module disagree (the map changed in between).
	local loaded = name
	local reloading = false
	local function reload()
		if reloading then
			return
		end
		reloading = true
		local folder = script.Parent
		for _, s in folder:GetChildren() do
			if s:IsA("LocalScript") and s ~= script then
				local c = s:Clone()
				s:Destroy()
				c.Parent = folder
			end
		end
		for _, g in playerGui:GetChildren() do
			if g:IsA("ScreenGui") and string.sub(g.Name, 1, 9) == "Sporefall" then
				g:Destroy()
			end
		end
		local me = script:Clone()
		me.Parent = folder
		script:Destroy()
	end
	ReplicatedStorage:GetAttributeChangedSignal("SporefallMap"):Connect(function()
		if ReplicatedStorage:GetAttribute("SporefallMap") ~= loaded then
			reload()
		end
	end)
	if WorldMap and (WorldMap.Width ~= w or WorldMap.Height ~= h) then
		task.defer(reload)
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

local owner = decodeOwner(snapOwner, tileCount) -- local mirror of the owner grid (u8 per tile)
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
-- Withered land: a sickly grey-purple blight over the terrain.
local WITHER_RGB: { number } = if type(CFG.WitheredColor) == "table" and #CFG.WitheredColor >= 3
	then CFG.WitheredColor
	else { 64, 48, 72 }
local WITHER_BLEND = if type(CFG.WitheredBlend) == "number" then CFG.WitheredBlend else 0.7
buffer.writeu8(colR, WITHERED, WITHER_RGB[1])
buffer.writeu8(colG, WITHERED, WITHER_RGB[2])
buffer.writeu8(colB, WITHERED, WITHER_RGB[3])

local function ownerAt(i: number): number
	return buffer.readu8(owner, i)
end

local function paint(i: number)
	local o = buffer.readu8(owner, i)
	local p = i * 4
	if o == WATER or o == NEUTRAL or o == 253 then -- 253: the void edge of a continent map
		buffer.writeu32(pixels, p, buffer.readu32(basePx, p))
		return
	end
	if o == 252 then
		-- Superflora of Life: glowing green over the terrain, a little mottled.
		local br, bg, bb = buffer.readu8(basePx, p), buffer.readu8(basePx, p + 1), buffer.readu8(basePx, p + 2)
		local a = (if type(CFG.SuperfloraBlend) == "number" then CFG.SuperfloraBlend else 0.75)
			+ (((i * 7919) % 13) - 6) * 0.012
		buffer.writeu32(
			pixels,
			p,
			pack(
				br + (buffer.readu8(colR, o) - br) * a,
				bg + (buffer.readu8(colG, o) - bg) * a,
				bb + (buffer.readu8(colB, o) - bb) * a
			)
		)
		return
	end
	if o == WITHERED then
		local br, bg, bb = buffer.readu8(basePx, p), buffer.readu8(basePx, p + 1), buffer.readu8(basePx, p + 2)
		local a = WITHER_BLEND
		buffer.writeu32(
			pixels,
			p,
			pack(br + (WITHER_RGB[1] - br) * a, bg + (WITHER_RGB[2] - bg) * a, bb + (WITHER_RGB[3] - bb) * a)
		)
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
	local minY, maxY = h, -1
	for _, i in dirtyList do
		buffer.writeu8(dirtyFlag, i, 0)
		paint(i)
		local y = i // w
		if y < minY then
			minY = y
		end
		if y > maxY then
			maxY = y
		end
	end
	dirtyList = {}
	-- Upload only the band of rows that changed (one contiguous slice).
	local rows = maxY - minY + 1
	if rows >= h then
		editableImage:WritePixelsBuffer(Vector2.zero, imageSize, pixels)
	elseif rows > 0 then
		local band = buffer.create(rows * w * 4)
		buffer.copy(band, 0, pixels, minY * w * 4, rows * w * 4)
		editableImage:WritePixelsBuffer(Vector2.new(0, minY), Vector2.new(w, rows), band)
	end
end)

----------------------------------------------------------------------------
-- Map image, zoom and pan

local mapImage = Instance.new("ImageLabel")
mapImage.Name = "Map"
mapImage.BackgroundTransparency = 1
mapImage.BorderSizePixel = 0
mapImage.Active = false
mapImage.ImageContent = Content.fromObject(editableImage)
mapImage.ResampleMode = Enum.ResamplerMode.Pixelated -- crisp tiles, never bilinear
mapImage.ScaleType = Enum.ScaleType.Stretch -- the label itself always has the exact w:h aspect
mapImage.Parent = mapFrame

local zoom = 1
local MIN_ZOOM, MAX_ZOOM = 1, 40
local offset = Vector2.zero -- image top-left, relative to mapFrame (whole pixels)

local function baseSize(): Vector2
	local v = mapFrame.AbsoluteSize
	local s = math.min(v.X / w, v.Y / h)
	return Vector2.new(w * s, h * s)
end

-- On-screen image size in whole pixels, keeping the exact w:h aspect (the
-- height follows the rounded width). Every tile / mouse calculation uses this
-- same size, so the hover outline and clicks match what is drawn.
local function imgSize(): Vector2
	local bw = math.max(1, math.floor(baseSize().X * zoom + 0.5))
	return Vector2.new(bw, math.max(1, math.floor(bw * h / w + 0.5)))
end

local function applyView()
	-- Whole-pixel position and size: a fractional position makes the GPU
	-- resample the pixelated image between texels, which looks soft.
	offset = Vector2.new(math.floor(offset.X + 0.5), math.floor(offset.Y + 0.5))
	local size = imgSize()
	mapImage.Size = UDim2.fromOffset(size.X, size.Y)
	mapImage.Position = UDim2.fromOffset(offset.X, offset.Y)
end

local function centerView()
	offset = (mapFrame.AbsoluteSize - imgSize()) / 2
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
	local oldSize = imgSize()
	local newZoom = math.clamp(zoom * factor, MIN_ZOOM, MAX_ZOOM)
	if newZoom == zoom then
		return
	end
	local u = (point - offset) / oldSize -- 0..1 position on the image under the cursor
	zoom = newZoom
	offset = point - u * imgSize()
	applyView()
end

-- Returns the tile under the mouse, or nil if the mouse is off the map.
local function tileUnderMouse(): number?
	local rel = (mouseInFrame() - offset) / imgSize()
	if rel.X < 0 or rel.X >= 1 or rel.Y < 0 or rel.Y >= 1 then
		return nil
	end
	local x = math.clamp(math.floor(rel.X * w), 0, w - 1)
	local y = math.clamp(math.floor(rel.Y * h), 0, h - 1)
	if buffer.readu8(owner, y * w + x) == 253 then
		return nil -- the void edge of a continent map: nothing there
	end
	return y * w + x
end

----------------------------------------------------------------------------
-- HUD. Each HUD block carries its own UIScale (never the ScreenGui or the map,
-- so the mouse / tile math stays in plain screen pixels). Sizes below are
-- design pixels for a UiReferenceSize screen (1600 x 900); the scale follows
-- the viewport, so 1366x768 is ~0.85 and 1920x1080 is 1.2.

local function cfgColor(key: string, fallback: { number }): Color3
	local c = CFG[key]
	return rgb(if type(c) == "table" and #c >= 3 then c else fallback)
end

local GOOD = cfgColor("UiGoodColor", { 80, 255, 130 })
local WARN = cfgColor("UiWarnColor", { 255, 170, 40 })
local MUTED = cfgColor("UiMutedColor", { 120, 160, 215 })
local BAR_BG = Color3.fromRGB(14, 22, 58)

local UI_REF = if type(CFG.UiReferenceSize) == "table" and #CFG.UiReferenceSize >= 2
	then Vector2.new(CFG.UiReferenceSize[1], CFG.UiReferenceSize[2])
	else Vector2.new(1600, 900)
local UI_MIN = if type(CFG.UiScaleMin) == "number" then CFG.UiScaleMin else 0.75
local UI_MAX = if type(CFG.UiScaleMax) == "number" then CFG.UiScaleMax else 1.5
local MARGIN = 12 -- screen px between HUD blocks and the screen edge

-- Spore pool fill (share of the cap) where regrowth is near its peak.
local OPT_LOW, OPT_HIGH = 0.35, 0.6
do
	local of = CFG.OptimalFill
	if type(of) == "table" then
		local lo = if type(of.low) == "number" then of.low else of[1]
		local hi = if type(of.high) == "number" then of.high else of[2]
		if type(lo) == "number" and type(hi) == "number" and hi > lo then
			OPT_LOW, OPT_HIGH = math.clamp(lo, 0, 1), math.clamp(hi, 0, 1)
		end
	end
end

local uiScale = 1
local uiScales: { UIScale } = {}
local function scaled(f: GuiObject)
	local s = Instance.new("UIScale")
	s.Scale = uiScale
	s.Parent = f
	table.insert(uiScales, s)
end
local function updateUiScale()
	local v = mapFrame.AbsoluteSize -- the map frame covers the whole screen
	if v.X <= 0 or v.Y <= 0 then
		return
	end
	uiScale = math.clamp(math.min(v.X / UI_REF.X, v.Y / UI_REF.Y), UI_MIN, UI_MAX)
	for _, s in uiScales do
		s.Scale = uiScale
	end
end
updateUiScale()
mapFrame:GetPropertyChangedSignal("AbsoluteSize"):Connect(updateUiScale)

local function hex(c: Color3): string
	return string.format("#%02x%02x%02x", math.floor(c.R * 255 + 0.5), math.floor(c.G * 255 + 0.5), math.floor(c.B * 255 + 0.5))
end

-- 1234567 -> "1,234,567"
local function fmtInt(n: number): string
	if n ~= n or math.abs(n) >= 1e15 then
		return "-"
	end
	local s = string.format("%.0f", math.abs(n))
	local out = string.reverse((string.gsub(string.reverse(s), "(%d%d%d)", "%1,")))
	if string.sub(out, 1, 1) == "," then
		out = string.sub(out, 2)
	end
	return (if n <= -0.5 then "-" else "") .. out
end

-- Per-second rates: one decimal below 100, whole numbers above.
local function fmtRate(r: number): string
	local sign = if r < 0 then "-" else "+"
	local a = math.abs(r)
	return sign .. (if a >= 100 then fmtInt(a) else string.format("%.1f", a))
end

local function text(name: string, parent: Instance, size: number, color: Color3, height: number): TextLabel
	local l = makeLabel(name, parent)
	l.Size = UDim2.new(1, 0, 0, height)
	l.TextSize = size
	l.TextColor3 = color
	l.TextXAlignment = Enum.TextXAlignment.Left
	return l
end

local function listLayout(parent: Instance, dir: Enum.FillDirection, pad: number): UIListLayout
	local l = Instance.new("UIListLayout")
	l.FillDirection = dir
	l.Padding = UDim.new(0, pad)
	l.SortOrder = Enum.SortOrder.LayoutOrder
	l.VerticalAlignment = Enum.VerticalAlignment.Center
	l.Parent = parent
	return l
end

local function padding(parent: Instance, x: number, y: number)
	local p = Instance.new("UIPadding")
	p.PaddingLeft = UDim.new(0, x)
	p.PaddingRight = UDim.new(0, x)
	p.PaddingTop = UDim.new(0, y)
	p.PaddingBottom = UDim.new(0, y)
	p.Parent = parent
end

local function blank(name: string, parent: Instance): Frame
	local f = Instance.new("Frame")
	f.Name = name
	f.BackgroundTransparency = 1
	f.BorderSizePixel = 0
	f.Parent = parent
	return f
end

-- Neon toggle button style shared by the send and speed buttons.
local function styleToggle(b: TextButton, selected: boolean)
	b.BackgroundColor3 = if selected then ACCENT else PANEL
	b.BackgroundTransparency = if selected then 0 else 0.2
	b.TextColor3 = if selected then PANEL else ACCENT
	b.TextStrokeTransparency = if selected then 1 else 0.3
	for _, c in b:GetChildren() do
		if c:IsA("TextLabel") then
			c.TextColor3 = if selected then PANEL else MUTED
			c.TextStrokeTransparency = if selected then 1 else 0.4
		end
	end
end

local function toggleButton(name: string, parent: Instance, size: Vector2, label: string, key: string?): TextButton
	local b = Instance.new("TextButton")
	b.Name = name
	b.Size = UDim2.fromOffset(size.X, size.Y)
	b.AutoButtonColor = false
	b.BorderSizePixel = 0
	b.FontFace = FONT
	b.TextSize = 18
	b.TextStrokeColor3 = TEXT_STROKE
	b.Text = label
	b.Parent = parent
	addCorner(b, 6)
	animateButton(b, addStroke(b, ACCENT, 1))
	if key then
		b.TextYAlignment = Enum.TextYAlignment.Top
		local p = Instance.new("UIPadding")
		p.PaddingTop = UDim.new(0, 6)
		p.Parent = b
		local k = makeLabel("Key", b)
		k.AnchorPoint = Vector2.new(0.5, 1)
		k.Position = UDim2.new(0.5, 0, 1, -2)
		k.Size = UDim2.new(1, 0, 0, 12)
		k.TextSize = 11
		k.Text = key
	end
	return b
end

-- Title and hint, top-centre. The title stays small; the hint says what a click does.
local topCenter = blank("TopCenter", gui)
topCenter.AnchorPoint = Vector2.new(0.5, 0)
topCenter.Position = UDim2.new(0.5, 0, 0, MARGIN)
topCenter.Size = UDim2.fromOffset(560, 48)
topCenter.ZIndex = 5
scaled(topCenter)

local title = makeLabel("Title", topCenter)
title.Size = UDim2.new(1, 0, 0, 20)
title.TextSize = 18
title.TextColor3 = ACCENT
title.TextStrokeTransparency = 0
title.Text = "SPOREFALL"

local hint = makeLabel("Hint", topCenter)
hint.Position = UDim2.fromOffset(0, 24)
hint.Size = UDim2.new(1, 0, 0, 22)
hint.TextSize = 16
hint.Text = if myId then "CLICK LAND TO PLANT YOUR COLONY" else "SERVER FULL - SPECTATING"

----------------------------------------------------------------------------
-- Colony panel, top-left (compact): your name, then SPORES and NUTRIENTS side
-- by side as the two big numbers with their per-second rates, the spore bar
-- with the optimal band, one advice line and a small tiles / spreading line.
-- MatchUI's SYMBIOSIS / FLAG buttons stack right under it.

local PANEL_W = 320
-- Left stack: one column down the left edge, below Roblox's top-bar buttons.
-- The colony panel, MatchUI's SYMBIOSIS / FLAG buttons and Symbiosis panel,
-- other scripts' left panels and the Studio debug panel all go in it (by
-- LayoutOrder), so they can never overlap each other.
do
	local stack = blank("LeftStack", gui)
	stack.Size = UDim2.fromOffset(0, 0)
	stack.AutomaticSize = Enum.AutomaticSize.XY
	local l = listLayout(stack, Enum.FillDirection.Vertical, 8)
	l.VerticalAlignment = Enum.VerticalAlignment.Top
	local GuiService = game:GetService("GuiService")
	local function fit()
		local inset = GuiService:GetGuiInset()
		stack.Position = UDim2.fromOffset(MARGIN, MARGIN + math.max(inset.Y, 0))
	end
	fit()
	pcall(function()
		GuiService:GetPropertyChangedSignal("TopbarInset"):Connect(fit)
	end)
	task.delay(1, fit) -- the inset can be 0 for the first frames
end
local colonyPanel = Instance.new("Frame")
colonyPanel.Name = "ColonyPanel"
colonyPanel.LayoutOrder = 1
colonyPanel.Size = UDim2.fromOffset(PANEL_W, 0)
colonyPanel.AutomaticSize = Enum.AutomaticSize.Y
stylePanel(colonyPanel)
colonyPanel.Active = true -- clicks on the HUD do not reach the map
colonyPanel.Parent = gui:FindFirstChild("LeftStack")
scaled(colonyPanel)
padding(colonyPanel, 12, 10)
listLayout(colonyPanel, Enum.FillDirection.Vertical, 4)

local sporesBig: TextLabel, capLabel: TextLabel, sporeFill: Frame, fightFill: Frame, marker: Frame
local rateLabel: TextLabel, rateHint: TextLabel, tilesValue: TextLabel, nutrientsValue: TextLabel
local spreadingValue: TextLabel, nutrientRateLabel: TextLabel
do
	local head = blank("Head", colonyPanel)
	head.Size = UDim2.new(1, 0, 0, 22)
	head.LayoutOrder = 1
	local whoName = text("Who", head, 19, rgb(Config.LocalPlayerColor), 22)
	whoName.Size = UDim2.new(1, -90, 0, 22)
	whoName.TextTruncate = Enum.TextTruncate.AtEnd
	whoName.Text = string.upper(localPlayer.Name)
	local whoCaption = text("WhoCaption", head, 11, MUTED, 22)
	whoCaption.TextXAlignment = Enum.TextXAlignment.Right
	whoCaption.Text = if myId then "YOUR COLONY" else "SPECTATING"

	-- The two resources, side by side: spores (white) | nutrients (gold).
	local res = blank("Resources", colonyPanel)
	res.Size = UDim2.new(1, 0, 0, 62)
	res.LayoutOrder = 2
	local function resource(name: string, caption: string, color: Color3, x: number): (TextLabel, TextLabel)
		local box = Instance.new("Frame")
		box.Name = name
		box.Position = UDim2.new(x, if x > 0 then 4 else 0, 0, 0)
		box.Size = UDim2.new(0.5, -4, 1, 0)
		box.BackgroundColor3 = Color3.new(0, 0, 0)
		box.BackgroundTransparency = 0.55
		box.BorderSizePixel = 0
		box.Parent = res
		addCorner(box, 6)
		addStroke(box, color, 1).Transparency = 0.55
		local cap = text("Caption", box, 11, color, 14)
		cap.Position = UDim2.fromOffset(8, 3)
		cap.Size = UDim2.new(1, -16, 0, 14)
		cap.Text = caption
		local big = text("Value", box, 28, color, 28)
		big.Position = UDim2.fromOffset(8, 16)
		big.Size = UDim2.new(1, -16, 0, 28)
		big.TextScaled = false
		big.TextTruncate = Enum.TextTruncate.AtEnd
		big.Text = "-"
		local rate = text("Rate", box, 13, GOOD, 14)
		rate.Position = UDim2.fromOffset(8, 44)
		rate.Size = UDim2.new(1, -16, 0, 14)
		rate.Text = "+0.0/s"
		return big, rate
	end
	sporesBig, rateLabel = resource("Spores", "SPORES", TEXT, 0)
	nutrientsValue, nutrientRateLabel = resource("Nutrients", "NUTRIENTS", GOLD, 0.5)

	-- Spore bar: fill = spores / cap, the optimal band in green, a bright marker at the fill.
	local barHolder = blank("SporeBar", colonyPanel)
	barHolder.Size = UDim2.new(1, 0, 0, 26)
	barHolder.LayoutOrder = 3
	capLabel = text("Cap", barHolder, 11, MUTED, 12)
	capLabel.Position = UDim2.fromOffset(0, 14)
	capLabel.TextXAlignment = Enum.TextXAlignment.Right
	capLabel.Text = "CAP -"

	local sporeBar = Instance.new("Frame")
	sporeBar.Name = "Bar"
	sporeBar.Position = UDim2.fromOffset(0, 2)
	sporeBar.Size = UDim2.new(1, 0, 0, 10)
	sporeBar.BackgroundColor3 = BAR_BG
	sporeBar.BorderSizePixel = 0
	sporeBar.Parent = barHolder
	addCorner(sporeBar, 3)
	addStroke(sporeBar, ACCENT, 1).Transparency = 0.5

	sporeFill = Instance.new("Frame")
	sporeFill.Name = "Fill"
	sporeFill.Size = UDim2.fromScale(0, 1)
	sporeFill.BackgroundColor3 = ACCENT
	sporeFill.BackgroundTransparency = 0.35
	sporeFill.BorderSizePixel = 0
	sporeFill.ZIndex = 1
	sporeFill.Parent = sporeBar
	addCorner(sporeFill, 3)

	-- Spores out fighting: a translucent blue stretch right after your home spores.
	fightFill = Instance.new("Frame")
	fightFill.Name = "Fighting"
	fightFill.Size = UDim2.fromScale(0, 1)
	fightFill.BackgroundColor3 = Color3.fromRGB(70, 140, 255)
	fightFill.BackgroundTransparency = 0.6
	fightFill.BorderSizePixel = 0
	fightFill.ZIndex = 1
	fightFill.Parent = sporeBar

	local band = Instance.new("Frame")
	band.Name = "OptimalBand"
	band.Position = UDim2.fromScale(OPT_LOW, 0)
	band.Size = UDim2.fromScale(OPT_HIGH - OPT_LOW, 1)
	band.BackgroundColor3 = GOOD
	band.BackgroundTransparency = 0.6
	band.BorderSizePixel = 0
	band.ZIndex = 2
	band.Parent = sporeBar
	addStroke(band, GOOD, 1).Transparency = 0.2

	marker = Instance.new("Frame")
	marker.Name = "Marker"
	marker.AnchorPoint = Vector2.new(0.5, 0.5)
	marker.Position = UDim2.fromScale(0, 0.5)
	marker.Size = UDim2.new(0, 3, 1, 6)
	marker.BackgroundColor3 = TEXT
	marker.BorderSizePixel = 0
	marker.ZIndex = 3
	marker.Parent = sporeBar

	local bandLabel = makeLabel("OptimalLabel", barHolder)
	bandLabel.AnchorPoint = Vector2.new(0.5, 0)
	bandLabel.Position = UDim2.new((OPT_LOW + OPT_HIGH) / 2, 0, 0, 14)
	bandLabel.Size = UDim2.fromOffset(80, 11)
	bandLabel.TextSize = 10
	bandLabel.TextColor3 = GOOD
	bandLabel.Text = "OPTIMAL"
	-- Thriving (pool in the green zone): the band glows and says so.
	local bandStroke = band:FindFirstChildOfClass("UIStroke")
	local glowT = 0
	RunService.RenderStepped:Connect(function(dt)
		local on = colonyPanel:GetAttribute("Thriving") == true
		if on then
			glowT += dt
			local pulse = 0.5 + 0.5 * math.sin(glowT * 5)
			band.BackgroundTransparency = 0.35 - 0.25 * pulse
			if bandStroke then
				bandStroke.Thickness = 1 + 1.5 * pulse
			end
			bandLabel.Text = "THRIVING"
			bandLabel.TextSize = 11
		else
			band.BackgroundTransparency = 0.6
			if bandStroke then
				bandStroke.Thickness = 1
			end
			bandLabel.Text = "OPTIMAL"
			bandLabel.TextSize = 10
		end
	end)

	rateHint = text("SporeHint", colonyPanel, 12, MUTED, 0)
	rateHint.AutomaticSize = Enum.AutomaticSize.Y
	rateHint.TextWrapped = true
	rateHint.Text = "Plant your colony to start growing"
	rateHint.LayoutOrder = 4

	local stats = blank("Stats", colonyPanel)
	stats.Size = UDim2.new(1, 0, 0, 16)
	stats.LayoutOrder = 5
	tilesValue = text("Tiles", stats, 13, TEXT, 16)
	tilesValue.Size = UDim2.new(0.5, 0, 0, 16)
	tilesValue.RichText = true
	spreadingValue = text("Spreading", stats, 13, TEXT, 16)
	spreadingValue.Position = UDim2.fromScale(0.5, 0)
	spreadingValue.Size = UDim2.new(0.5, 0, 0, 16)
	spreadingValue.TextXAlignment = Enum.TextXAlignment.Right
	spreadingValue.RichText = true

	-- The big numbers count smoothly toward the latest values; nutrients
	-- flash brighter while they go up.
	local shownS, shownN = 0, 0
	local nutrientsLabel = nutrientsValue
	-- Up to 999,999 in full; past that compact (1.25M), so it never gets cut off.
	local function big(n: number): string
		if math.abs(n) < 1e6 then
			return fmtInt(n)
		end
		return string.format(if math.abs(n) < 1e9 then "%.2fM" else "%.2fB", n / (if math.abs(n) < 1e9 then 1e6 else 1e9))
	end
	RunService.RenderStepped:Connect(function(dt)
		local ts = colonyPanel:GetAttribute("Spores")
		local tn = colonyPanel:GetAttribute("Nutrients")
		local k = 1 - math.exp(-dt * 12)
		if type(ts) == "number" then
			shownS = if math.abs(ts - shownS) < 1 then ts else shownS + (ts - shownS) * k
			sporesBig.Text = big(math.floor(shownS + 0.5))
		end
		if type(tn) == "number" then
			local rising = tn - shownN > math.max(50, math.abs(tn) * 0.02) -- a big jump (trade, capture)
			shownN = if math.abs(tn - shownN) < 1 then tn else shownN + (tn - shownN) * k
			nutrientsLabel.Text = big(math.floor(shownN))
			nutrientsLabel.TextColor3 = nutrientsLabel.TextColor3:Lerp(if rising then Color3.fromRGB(255, 245, 170) else GOLD, k)
		end
	end)
end

----------------------------------------------------------------------------
-- Right column, top-right: speed buttons, then the leaderboard. Other
-- scripts put their right-side panels in it too (by LayoutOrder, after 2),
-- so nothing on the right overlaps; the weapons panel shrinks to fit below.

local RIGHT_W = 380
local rightCol = blank("RightColumn", gui)
rightCol.AnchorPoint = Vector2.new(1, 0)
rightCol.Position = UDim2.new(1, -MARGIN, 0, MARGIN)
rightCol.Size = UDim2.fromOffset(RIGHT_W, 0)
rightCol.AutomaticSize = Enum.AutomaticSize.Y
scaled(rightCol)
listLayout(rightCol, Enum.FillDirection.Vertical, 8)

local SPEEDS: { number } = if type(CFG.SpeedOptions) == "table" and #CFG.SpeedOptions > 0
	then CFG.SpeedOptions
	else { 1, 2, 3, 5 }
local speed = 1 -- current game speed as reported by the server
local speedButtons: { TextButton } = {}

local speedBar = Instance.new("Frame")
speedBar.Name = "SpeedBar"
speedBar.Size = UDim2.new(1, 0, 0, 42)
speedBar.LayoutOrder = 1
stylePanel(speedBar)
speedBar.Active = true
speedBar.Parent = rightCol
padding(speedBar, 10, 0)
listLayout(speedBar, Enum.FillDirection.Horizontal, 5)

local speedTitle = makeLabel("SpeedTitle", speedBar)
speedTitle.Size = UDim2.fromOffset(54, 28)
speedTitle.TextSize = 14
speedTitle.TextColor3 = ACCENT
speedTitle.TextXAlignment = Enum.TextXAlignment.Left
speedTitle.Text = "SPEED"
speedTitle.LayoutOrder = 0

local speedKeys = makeLabel("SpeedKeys", speedBar)
speedKeys.Size = UDim2.fromOffset(28, 28)
speedKeys.TextSize = 12
speedKeys.TextColor3 = MUTED
speedKeys.Text = ", ."
speedKeys.LayoutOrder = 100

local function speedLabel(v: number): string
	return if v == math.floor(v) then string.format("%dx", v) else string.format("%gx", v)
end

local function refreshSpeedButtons()
	for k, b in speedButtons do
		styleToggle(b, math.abs(SPEEDS[k] - speed) < 1e-6)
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
	local b = toggleButton("Speed" .. k, speedBar, Vector2.new(38, 28), speedLabel(v), nil)
	b.TextSize = 15
	b.LayoutOrder = k
	b.Activated:Connect(function()
		requestSpeed(v)
	end)
	speedButtons[k] = b
end
refreshSpeedButtons()

-- Colony names: from the snapshot and the Names remote ({ [tostring(id)] = name }),
-- with the leaderboard names as a fallback.
local nameOf: { [number]: string } = {}
local boardNameOf: { [number]: string } = {}

local function setNames(map: any)
	if type(map) ~= "table" then
		return
	end
	table.clear(nameOf)
	for k, v in map do
		local id = tonumber(k)
		if id and v ~= nil then
			nameOf[id] = tostring(v)
		end
	end
end
setNames(snapNames)

local function ownerName(o: number): string
	if myId ~= nil and o == myId then
		return "Your colony (" .. localPlayer.Name .. ")"
	end
	if o == 252 then
		return "Superflora of Life (irradiated, nobody's: costs more to take, pays nutrients)"
	end
	return nameOf[o] or boardNameOf[o] or ("Colony #" .. o)
end

-- Leaderboard: flag, name, land share, spores, nutrients. The top 8 from the
-- server, plus your own row when you are not in it. Hidden until data arrives.
local LEADER_ROWS = 9
local updateBoard = (function()
local board = Instance.new("Frame")
board.Name = "Leaderboard"
board.Size = UDim2.fromScale(1, 0)
board.AutomaticSize = Enum.AutomaticSize.Y
board.LayoutOrder = 2
board.Visible = false
stylePanel(board)
board.Active = true
board.Parent = rightCol
padding(board, 12, 8)
listLayout(board, Enum.FillDirection.Vertical, 2)

local boardTitle = text("Title", board, 14, ACCENT, 20)
boardTitle.Text = "TOP COLONIES"
boardTitle.LayoutOrder = -1
do
	-- Minimize / expand button on the title row (the board shrinks to its title).
	local mini = Instance.new("TextButton")
	mini.Name = "Minimize"
	mini.AnchorPoint = Vector2.new(1, 0.5)
	mini.Position = UDim2.new(1, 0, 0.5, 0)
	mini.Size = UDim2.fromOffset(26, 18)
	mini.BackgroundColor3 = PANEL
	mini.BackgroundTransparency = 0.2
	mini.AutoButtonColor = false
	mini.FontFace = FONT
	mini.TextSize = 14
	mini.TextColor3 = ACCENT
	mini.Text = "-"
	mini.Parent = boardTitle
	addCorner(mini, 4)
	animateButton(mini, addStroke(mini, ACCENT, 1))
	mini.Activated:Connect(function()
		local on = not board:GetAttribute("Minimized")
		board:SetAttribute("Minimized", on)
		mini.Text = if on then "+" else "-"
		boardTitle.Text = if on then "TOP COLONIES  (HIDDEN)" else "TOP COLONIES"
		for _, c in board:GetChildren() do
			if c:IsA("GuiObject") and c.Name ~= "Title" then
				c.Visible = not on
			end
		end
		if not on then
			-- rows come back on the next update; show the header now
			local head = board:FindFirstChild("Head") :: GuiObject?
			if head then
				head.Visible = true
			end
		end
	end)
end
do
	local head = blank("Head", board)
	head.Size = UDim2.new(1, 0, 0, 14)
	head.LayoutOrder = 0
	for k, cap in { "LAND", "SPORES", "NUTRIENTS" } do
		local l = text("H" .. k, head, 11, MUTED, 14)
		l.AnchorPoint = Vector2.new(1, 0)
		l.Position = UDim2.new(1, -({ 136, 64, 0 })[k], 0, 0)
		l.Size = UDim2.fromOffset(({ 50, 70, 64 })[k], 14)
		l.TextXAlignment = Enum.TextXAlignment.Right
		l.Text = cap
	end
end

local boardNames: { TextLabel } = {}
local boardTiles: { TextLabel } = {}
local boardRows: { Frame } = {}
for r = 1, LEADER_ROWS do
	local row = blank("Row" .. r, board)
	row.Size = UDim2.new(1, 0, 0, 22)
	row.LayoutOrder = r
	local flag = (require(Shared:WaitForChild("FlagArt")) :: any).new(row)
	flag.Size = UDim2.fromOffset(16, 12)
	flag.Position = UDim2.fromOffset(0, 5)
	local nameL = text("Name", row, 13, TEXT, 22)
	nameL.Position = UDim2.fromOffset(21, 0)
	nameL.Size = UDim2.new(1, -21 - 190, 0, 22)
	nameL.TextTruncate = Enum.TextTruncate.AtEnd
	-- "Tiles" shows the land share; spores and nutrients sit to its right.
	local tilesL = text("Tiles", row, 13, TEXT, 22)
	tilesL.AnchorPoint = Vector2.new(1, 0)
	tilesL.Position = UDim2.new(1, -136, 0, 0)
	tilesL.Size = UDim2.fromOffset(50, 22)
	tilesL.TextXAlignment = Enum.TextXAlignment.Right
	for k, nm in { "Spores", "Nutrients" } do
		local l = text(nm, row, 13, TEXT, 22)
		l.AnchorPoint = Vector2.new(1, 0)
		l.Position = UDim2.new(1, -({ 64, 0 })[k], 0, 0)
		l.Size = UDim2.fromOffset(({ 70, 64 })[k], 22)
		l.TextXAlignment = Enum.TextXAlignment.Right
	end
	boardRows[r] = row
	boardNames[r] = nameL
	boardTiles[r] = tilesL
end

local function updateBoard(colonies: any, mine: any)
	table.clear(boardNameOf)
	if type(colonies) ~= "table" then
		board.Visible = false
		return
	end
	-- Land tiles on the map, counted once (for the land share column).
	local land = board:GetAttribute("LandTiles")
	if type(land) ~= "number" then
		local n = 0
		for i = 0, tileCount - 1 do
			if buffer.readu8(owner, i) ~= WATER then
				n += 1
			end
		end
		land = math.max(1, n)
		board:SetAttribute("LandTiles", land)
	end
	local list = {}
	local meIn = false
	for k, c in colonies do
		if type(c) == "table" and type(c.id) == "number" then
			if c.name ~= nil then
				boardNameOf[c.id] = tostring(c.name)
			end
			if k <= LEADER_ROWS - 1 then
				table.insert(list, { c = c, place = k })
				meIn = meIn or c.id == myId
			end
		end
	end
	if not meIn and myId and type(mine) == "table" and (mine.tiles or 0) > 0 then
		table.insert(list, { c = { id = myId, tiles = mine.tiles, spores = mine.spores, nutrients = mine.nutrients }, place = nil })
	end
	local function short(v: any): string
		local n = if type(v) == "number" then v else 0
		if n >= 1e6 then
			return string.format("%.1fM", n / 1e6)
		elseif n >= 1e3 then
			return string.format("%.1fK", n / 1e3)
		end
		return tostring(math.floor(n))
	end
	local shown = 0
	for r = 1, LEADER_ROWS do
		local e = list[r]
		local row = boardRows[r]
		if e then
			shown = r
			local c = e.c
			local id = if type(c.id) == "number" then c.id else 0
			local col = if id >= 1 and id <= 254 then rgb(colorForId(id)) else TEXT
			local nm = if id >= 1 then ownerName(id) else tostring(c.name or "?")
			local tiles = if type(c.tiles) == "number" then c.tiles else 0
			boardNames[r].Text = if e.place then string.format("%d. %s", e.place, nm) else "- " .. nm
			boardTiles[r].Text = string.format("%.1f%%", tiles / (land :: number) * 100)
			boardNames[r].TextColor3 = col
			boardTiles[r].TextColor3 = col
			local sp = row:FindFirstChild("Spores") :: TextLabel
			local nu = row:FindFirstChild("Nutrients") :: TextLabel
			sp.Text = short(c.spores)
			nu.Text = short(c.nutrients)
			sp.TextColor3 = col
			nu.TextColor3 = GOLD
			do
				local art = require(Shared:WaitForChild("FlagArt")) :: any
				art.apply(row:FindFirstChild("Flag") :: ImageLabel, art.codeFor(id))
			end
			row.BackgroundTransparency = if id == myId then 0.75 else 1
			row.BackgroundColor3 = ACCENT
			row.Visible = true
		else
			row.Visible = false
		end
	end
	board.Visible = shown > 0
	if board:GetAttribute("Minimized") then
		for _, c in board:GetChildren() do
			if c:IsA("GuiObject") and c.Name ~= "Title" then
				c.Visible = false
			end
		end
	end
end
return updateBoard
end)()

----------------------------------------------------------------------------
-- Bottom dock, bottom-centre: GROW (build buttons, filled in below) | SEND %.

local dock = Instance.new("Frame")
dock.Name = "Dock"
dock.AnchorPoint = Vector2.new(0.5, 1)
dock.Position = UDim2.new(0.5, 0, 1, -MARGIN)
dock.Size = UDim2.fromOffset(0, 0)
dock.AutomaticSize = Enum.AutomaticSize.XY
stylePanel(dock)
dock.Active = true
dock.Parent = gui
scaled(dock)
padding(dock, 12, 8)
listLayout(dock, Enum.FillDirection.Horizontal, 14)

-- A captioned group of buttons; returns the row the buttons go in.
local function dockSection(name: string, caption: string, order: number): Frame
	local sec = blank(name, dock)
	sec.Size = UDim2.fromOffset(0, 66)
	sec.AutomaticSize = Enum.AutomaticSize.X
	sec.LayoutOrder = order
	local l = listLayout(sec, Enum.FillDirection.Vertical, 4)
	l.VerticalAlignment = Enum.VerticalAlignment.Top
	local cap = makeLabel("Caption", sec)
	cap.Size = UDim2.fromOffset(0, 16)
	cap.AutomaticSize = Enum.AutomaticSize.X
	cap.TextSize = 12
	cap.TextColor3 = MUTED
	cap.TextXAlignment = Enum.TextXAlignment.Left
	cap.Text = caption
	cap.LayoutOrder = 0
	local row = blank("Buttons", sec)
	row.Size = UDim2.fromOffset(0, 46)
	row.AutomaticSize = Enum.AutomaticSize.X
	row.LayoutOrder = 1
	listLayout(row, Enum.FillDirection.Horizontal, 6)
	return row
end

local growRow = dockSection("Grow", "GROW  (NUTRIENTS)", 1)

local dockSep = Instance.new("Frame")
dockSep.Name = "Separator"
dockSep.Size = UDim2.fromOffset(1, 58)
dockSep.BackgroundColor3 = ACCENT
dockSep.BackgroundTransparency = 0.6
dockSep.BorderSizePixel = 0
dockSep.LayoutOrder = 2
dockSep.Parent = dock

local sendRow = dockSection("Send", "SEND SPORES  (6-9 PRESETS)", 3)

local share = Config.DefaultSend
-- Send slider: drag (or click) anywhere on the track to pick 1-100%; the
-- 6-9 keys jump to the presets, marked as ticks on the track.
local selectPreset: (k: number) -> ()
do
	local W, H = 300, 46
	local holder = blank("SendSlider", sendRow)
	holder.Size = UDim2.fromOffset(W, H)
	holder.LayoutOrder = 1

	local value = makeLabel("Value", holder)
	value.Size = UDim2.fromOffset(70, 22)
	value.TextSize = 22
	value.TextColor3 = ACCENT
	value.TextXAlignment = Enum.TextXAlignment.Left

	local amount = makeLabel("Amount", holder)
	amount.Position = UDim2.fromOffset(70, 2)
	amount.Size = UDim2.new(1, -70, 0, 20)
	amount.TextSize = 13
	amount.TextColor3 = MUTED
	amount.TextXAlignment = Enum.TextXAlignment.Right

	local track = Instance.new("TextButton")
	track.Name = "Track"
	track.Text = ""
	track.AutoButtonColor = false
	track.Position = UDim2.fromOffset(0, 28)
	track.Size = UDim2.new(1, 0, 0, 10)
	track.BackgroundColor3 = BAR_BG
	track.BorderSizePixel = 0
	track.Parent = holder
	addCorner(track, 5)
	addStroke(track, ACCENT, 1).Transparency = 0.5

	local fill = Instance.new("Frame")
	fill.Name = "Fill"
	fill.Size = UDim2.fromScale(share, 1)
	fill.BackgroundColor3 = Color3.new(1, 1, 1)
	fill.BorderSizePixel = 0
	fill.Parent = track
	addCorner(fill, 5)
	local grad = Instance.new("UIGradient")
	grad.Color = ColorSequence.new(Color3.fromRGB(60, 200, 255), Color3.fromRGB(190, 90, 255))
	grad.Parent = fill

	for _, v in Config.SendPresets do
		local t = Instance.new("Frame")
		t.Name = "Tick"
		t.AnchorPoint = Vector2.new(0.5, 0)
		t.Position = UDim2.new(v, 0, 1, 2)
		t.Size = UDim2.fromOffset(2, 5)
		t.BackgroundColor3 = MUTED
		t.BorderSizePixel = 0
		t.Parent = track
	end

	local knob = Instance.new("Frame")
	knob.Name = "Knob"
	knob.AnchorPoint = Vector2.new(0.5, 0.5)
	knob.Position = UDim2.fromScale(share, 0.5)
	knob.Size = UDim2.fromOffset(18, 18)
	knob.BackgroundColor3 = TEXT
	knob.BorderSizePixel = 0
	knob.ZIndex = 3
	knob.Parent = track
	addCorner(knob, 9)
	local knobStroke = addStroke(knob, ACCENT, 2)

	local shown = share
	local lastSpores = 0
	local function render()
		value.Text = string.format("%d%%", math.floor(share * 100 + 0.5))
		amount.Text = if lastSpores > 0 then fmtInt(math.floor(lastSpores * share)) .. " SPORES PER CLICK" else "OF YOUR SPORES"
	end
	-- The fill and knob glide to the new value.
	RunService.RenderStepped:Connect(function(dt)
		if math.abs(shown - share) > 1e-4 then
			shown += (share - shown) * (1 - math.exp(-dt * 18))
			fill.Size = UDim2.fromScale(shown, 1)
			knob.Position = UDim2.fromScale(shown, 0.5)
		end
	end)
	holder:SetAttribute("Spores", 0)
	holder:GetAttributeChangedSignal("Spores"):Connect(function()
		lastSpores = holder:GetAttribute("Spores") :: number? or 0
		render()
	end)

	local function setShare(v: number)
		share = math.clamp(math.floor(v * 100 + 0.5) / 100, 0.01, 1)
		render()
	end
	local dragging = false
	local function fromX(x: number)
		local w = track.AbsoluteSize.X
		if w > 0 then
			setShare((x - track.AbsolutePosition.X) / w)
		end
	end
	track.InputBegan:Connect(function(input)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			knob.Size = UDim2.fromOffset(22, 22)
			knobStroke.Thickness = 3
			fromX(input.Position.X)
		end
	end)
	UserInputService.InputChanged:Connect(function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			fromX(input.Position.X)
		end
	end)
	UserInputService.InputEnded:Connect(function(input)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch) then
			dragging = false
			knob.Size = UDim2.fromOffset(18, 18)
			knobStroke.Thickness = 2
		end
	end)
	selectPreset = function(k: number)
		local v = Config.SendPresets[k]
		if v then
			setShare(v)
		end
	end
	render()
end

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

local nutrients = 0

-- Icon shapes, shared by the build buttons and the map icons:
-- fruiting body = round bulb, chitin wall = square plate, spore dock = diamond.
local function makeShape(kind: string, parent: Instance, color: Color3): (Frame, UIStroke)
	-- A dark round badge with the building's own glyph (Icons.luau), tinted
	-- with the stroke colour (owner colour on the map, state on buttons).
	local shape = Instance.new("Frame")
	shape.Name = "Shape"
	shape.AnchorPoint = Vector2.new(0.5, 0.5)
	shape.Position = UDim2.fromScale(0.5, 0.5)
	shape.Size = UDim2.fromScale(1, 1)
	shape.BackgroundColor3 = if kind == "pit" then Color3.fromRGB(30, 10, 30) else PANEL
	shape.BackgroundTransparency = 0.1
	shape.BorderSizePixel = 0
	shape.Active = false
	local corner = Instance.new("UICorner")
	corner.CornerRadius = UDim.new(if kind == "wall" then 0.2 else 0.5, 0)
	corner.Parent = shape
	local stroke = addStroke(shape, color, 2)
	local glyph = (require(Shared:WaitForChild("IconArt")) :: any).glyph(shape, kind)
	glyph.ImageColor3 = color
	stroke:GetPropertyChangedSignal("Color"):Connect(function()
		glyph.ImageColor3 = stroke.Color
	end)
	shape.Parent = parent
	return shape, stroke
end

----------------------------------------------------------------------------
-- Build buttons, in the dock's GROW section. number keys 1-5 pick a growth and
-- enter placement mode.

local BUILD_KEYS: { Enum.KeyCode } = {
	Enum.KeyCode.One,
	Enum.KeyCode.Two,
	Enum.KeyCode.Three,
	Enum.KeyCode.Four,
	Enum.KeyCode.Five,
}
local BUILD_KEY_NAMES = { "1", "2", "3", "4", "5" }
local VALID = rgb(if type(CFG.UiValidColor) == "table" then CFG.UiValidColor else { 80, 255, 130 })
local INVALID = rgb(if type(CFG.UiInvalidColor) == "table" then CFG.UiInvalidColor else { 255, 60, 90 })
local DISABLED = Color3.fromRGB(90, 100, 130)

local placingKind: string? = nil -- growth kind being placed, nil when not in placement mode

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
		bb.cost.Text = if cost == nil then "?" elseif cost == math.huge then "-" else fmtInt(math.ceil(cost)) .. " N"
		bb.cost.TextColor3 = if selected then PANEL elseif affordable then GOLD else DANGER
		bb.cost.TextStrokeTransparency = if selected then 1 else 0.3
	end
end

local showToast: (string, Color3) -> () -- defined below

local function setPlacing(kind: string?)
	placingKind = kind
	refreshBuildButtons()
	if kind then
		showToast("PLACE " .. string.upper(growthName(kind)) .. " - CLICK TO BUILD, AS MANY AS YOU LIKE  -  RIGHT CLICK / ESC: DONE", ACCENT)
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
	b.Size = UDim2.fromOffset(if #GROWTH_ORDER > 3 then 140 else 176, 46)
	b.LayoutOrder = k
	b.AutoButtonColor = false
	b.BorderSizePixel = 0
	b.Text = ""
	b.Parent = growRow
	addCorner(b, 6)
	local stroke = addStroke(b, ACCENT, 1)
	animateButton(b, stroke)

	local iconHolder = Instance.new("Frame")
	iconHolder.Name = "Icon"
	iconHolder.BackgroundTransparency = 1
	iconHolder.Size = UDim2.fromOffset(22, 22)
	iconHolder.Position = UDim2.fromOffset(9, 12)
	iconHolder.Parent = b
	local _, shapeStroke = makeShape(kind, iconHolder, ACCENT)

	local nameL = makeLabel("Name", b)
	nameL.Size = UDim2.new(1, -44, 0, 18)
	nameL.Position = UDim2.fromOffset(38, 5)
	nameL.TextSize = 14
	nameL.TextXAlignment = Enum.TextXAlignment.Left
	nameL.TextTruncate = Enum.TextTruncate.AtEnd
	local key = BUILD_KEY_NAMES[k]
	nameL.Text = (if key then "[" .. key .. "] " else "") .. string.upper(growthName(kind))

	local costL = makeLabel("Cost", b)
	costL.Size = UDim2.new(1, -44, 0, 16)
	costL.Position = UDim2.fromOffset(38, 24)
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

-- Toast: a short-lived message just above the dock (scales with it).
local TOAST_SECONDS = if type(CFG.UiToastSeconds) == "number" then CFG.UiToastSeconds else 2.2
-- (Its own scaled holder, not a dock child: the dock's list layout and
-- automatic size would take it in.) DOCK_H = section 66 + padding 2 * 8.
local DOCK_H = 82
local toastHolder = blank("ToastHolder", gui)
toastHolder.AnchorPoint = Vector2.new(0.5, 1)
toastHolder.Position = UDim2.new(0.5, 0, 1, -MARGIN)
toastHolder.Size = UDim2.fromOffset(1000, DOCK_H + 10 + 24)
scaled(toastHolder)
local toast = makeLabel("Toast", toastHolder)
toast.Size = UDim2.new(1, 0, 0, 24)
toast.TextSize = 16
toast.ZIndex = 6
toast.TextTransparency = 1
toast.TextStrokeTransparency = 1
local toastSerial = 0

showToast = function(msg: string, color: Color3)
	toastSerial += 1
	local serial = toastSerial
	toast.Text = msg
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

----------------------------------------------------------------------------
-- Stats: fill the colony panel.

local spawned = false
local alive = true

-- Fallback rate measurement when the server does not send rates: gains per
-- second over ~1 s windows (spending is ignored, so this is regrowth / income).
type RateMeter = { gain: number, start: number, last: number?, rate: number }
local function newMeter(): RateMeter
	return { gain = 0, start = os.clock(), last = nil, rate = 0 }
end
local function feedMeter(m: RateMeter, v: number)
	if m.last ~= nil and v > (m.last :: number) then
		m.gain += v - (m.last :: number)
	end
	m.last = v
	local now = os.clock()
	if now - m.start >= 1 then
		m.rate = m.gain / (now - m.start)
		m.gain, m.start = 0, now
	end
end
local sporeMeter, nutrientMeter = newMeter(), newMeter()

local function num(v: any): number
	return if type(v) == "number" and v == v then v else 0
end

-- Colour and advice for the current pool fill (share of the cap).
local function growthAdvice(fill: number): (Color3, string)
	if not myId then
		return MUTED, "Spectating"
	elseif not spawned then
		return MUTED, "Plant your colony to start growing"
	elseif not alive then
		return DANGER, "Your colony was wiped out"
	elseif fill > OPT_HIGH then
		return (if fill >= 0.97 then DANGER else WARN), "Too full: send spores to get back to the green zone"
	elseif fill < OPT_LOW then
		return (if fill < OPT_LOW * 0.5 then DANGER else WARN), "Too few: wait to regrow into the green zone"
	end
	local function pct(v: any): number
		return math.floor((if type(v) == "number" then v else 0) * 100 + 0.5)
	end
	return GOOD,
		string.format(
			"THRIVING: +%d%% NUTRIENTS  -%d%% ATTACK COST  +%d%% DEFENCE",
			pct(CFG.ThriveNutrientBonus),
			pct(CFG.ThriveAttackDiscount),
			pct(CFG.ThriveDefenseBonus)
		)
end

local startedClock: number? = nil
-- Set by the battle indicator section below; gets Stats arg 14 (your attacks).
local battleHook: ((any) -> ())? = nil
-- Set by the battle indicator: remembers where you clicked to attack.
local noteAttackClick: ((number) -> ())? = nil -- when this client first saw the match running

-- Big banner while the match waits for the first colony to be planted.
local startBanner = Instance.new("TextLabel")
startBanner.Name = "StartBanner"
startBanner.AnchorPoint = Vector2.new(0.5, 0.5)
startBanner.Position = UDim2.fromScale(0.5, 0.3)
startBanner.Size = UDim2.fromOffset(640, 64)
startBanner.BackgroundColor3 = Color3.fromRGB(6, 14, 34)
startBanner.BackgroundTransparency = 0.25
startBanner.FontFace = FONT
startBanner.TextSize = 26
startBanner.TextColor3 = TEXT
startBanner.TextStrokeTransparency = 0.5
startBanner.Text = "PLACE YOUR COLONY TO START"
startBanner.Active = false
startBanner.ZIndex = 20
startBanner.Visible = false
startBanner.Parent = gui
scaled(startBanner)
do
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, 10)
	c.Parent = startBanner
	local st = Instance.new("UIStroke")
	st.Color = TEXT
	st.Thickness = 2
	st.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	st.Parent = startBanner
end

StatsEvent.OnClientEvent:Connect(
	function(
		sporesArg: any,
		capArg: any,
		tilesArg: any,
		inFlightArg: any,
		isSpawned: any,
		isAlive: any,
		_id: any,
		nutrientsArg: any,
		colonies: any,
		serverSpeed: any,
		sporeRateArg: any,
		nutrientRateArg: any,
		startedArg: any,
		attacksArg: any
	)
		local newSpeed = if type(serverSpeed) == "number" then serverSpeed else 1
		if newSpeed ~= speed then
			speed = newSpeed
			refreshSpeedButtons()
		end
		spawned = isSpawned == true
		alive = isAlive ~= false
		local spores, cap = num(sporesArg), num(capArg)
		local n = num(nutrientsArg)
		feedMeter(sporeMeter, spores)
		feedMeter(nutrientMeter, n)
		local sporeRate = if type(sporeRateArg) == "number" then sporeRateArg else sporeMeter.rate
		local nutrientRate = if type(nutrientRateArg) == "number" then nutrientRateArg else nutrientMeter.rate

		-- Spores, bar and growth advice.
		local fill = if cap > 0 then math.clamp(spores / cap, 0, 1) else 0
		local color, advice = growthAdvice(fill)
		colonyPanel:SetAttribute("Spores", spores)
		;(sendRow:FindFirstChild("SendSlider") :: any):SetAttribute("Spores", spores)
		capLabel.Text = if cap > 0 then string.format("%d%% OF %s", math.floor(fill * 100 + 0.5), fmtInt(cap)) else "CAP -"
		sporeFill.Size = UDim2.fromScale(fill, 1)
		local fightShare = if cap > 0 then math.clamp(num(inFlightArg) / cap, 0, 1 - fill) else 0
		fightFill.Position = UDim2.fromScale(fill, 0)
		fightFill.Size = UDim2.fromScale(fightShare, 1)
		if battleHook then
			battleHook(attacksArg)
		end
		marker.Position = UDim2.fromScale(fill, 0.5)
		marker.BackgroundColor3 = if color == GOOD then TEXT else color
		local live = spawned and alive
		rateLabel.Text = fmtRate(if live then sporeRate else 0) .. "/s"
		rateLabel.TextColor3 = if live then color else MUTED
		rateHint.Text = advice
		rateHint.TextColor3 = color
		colonyPanel:SetAttribute("Thriving", live and color == GOOD)

		local muted = hex(MUTED)
		tilesValue.Text = string.format('<font color="%s">TILES</font> %s', muted, fmtInt(num(tilesArg)))
		colonyPanel:SetAttribute("Nutrients", n)
		local nr = if live then nutrientRate else 0
		nutrientRateLabel.Text = fmtRate(nr) .. "/s"
		nutrientRateLabel.TextColor3 = if nr >= 0 then GOOD else DANGER
		spreadingValue.Text = string.format('<font color="%s">SPREADING</font> %s', muted, fmtInt(num(inFlightArg)))
		setNutrients(n)

		if colonies ~= nil then -- the server sends the board about once a second; keep the last one between
			updateBoard(colonies, { tiles = num(tilesArg), spores = spores, nutrients = n })
		end
		startBanner.Visible = startedArg == false and not spawned
		if startedArg == true and startedClock == nil then
			startedClock = os.clock()
		elseif startedArg == false and spawned == false then
			startedClock = nil -- a new match (phase 5): the launch grace starts over
		end
		if not myId then
			return
		elseif spawned and not alive then
			hint.Text = "WIPED OUT - CLICK OPEN LAND TO REPLANT"
			hint.TextColor3 = DANGER
		elseif spawned then
			hint.Text = "LEFT CLICK: ATTACK  -  RIGHT CLICK: ACTIONS"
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
-- as tileUnderMouse (image top-left = offset, image size = imgSize()).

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
scaled(tip)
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
	-- level number in the bottom-right corner, clear of the glyph
	label.AnchorPoint = Vector2.new(0.5, 0.5)
	label.Position = UDim2.fromScale(0.92, 0.9)
	label.Size = UDim2.fromScale(0.55, 0.55)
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

-- Rafts (spore rafts and trade pods) at float tile coordinates. A spore raft
-- is a top-down sprite: a leaf-boat hull in the owner's colour carrying a
-- spotted mushroom cap, turned to its heading, with a short fading trail of
-- spore puffs behind it. Trade pods stay small gold dots.
type Raft = {
	root: Frame,
	tx: number,
	ty: number,
	dx: number,
	dy: number,
	gen: number,
	trade: boolean,
	owner: number,
	ang: number,
	trail: { Frame },
	hist: { Vector2 },
	histT: number,
}
local rafts: { [any]: Raft } = {}
local raftPool: { [string]: { Frame } } = { pod = {}, raft = {}, puff = {} }
local raftGen = 0

local function acquireRaftFrame(kind: string): Frame
	local f = table.remove(raftPool[kind])
	if f then
		f.Visible = true
		return f
	end
	local function round(x: Frame)
		local c = Instance.new("UICorner")
		c.CornerRadius = UDim.new(0.5, 0)
		c.Parent = x
	end
	local root = Instance.new("Frame")
	root.Name = if kind == "raft" then "Raft" elseif kind == "puff" then "RaftTrail" else "Pod"
	root.AnchorPoint = Vector2.new(0.5, 0.5)
	root.BorderSizePixel = 0
	root.Active = false
	root.ZIndex = if kind == "puff" then 2 else 3
	if kind == "raft" then
		root.BackgroundTransparency = 1
		local hull = Instance.new("Frame")
		hull.Name = "Hull"
		hull.AnchorPoint = Vector2.new(0.5, 0.5)
		hull.Position = UDim2.fromScale(0.5, 0.5)
		hull.Size = UDim2.fromScale(1, 0.52)
		hull.BorderSizePixel = 0
		hull.ZIndex = 3
		round(hull)
		addStroke(hull, PANEL, 1.5)
		hull.Parent = root
		local bow = Instance.new("Frame") -- a pale tip at the front
		bow.Name = "Bow"
		bow.AnchorPoint = Vector2.new(0.5, 0.5)
		bow.Position = UDim2.fromScale(0.86, 0.5)
		bow.Size = UDim2.fromScale(0.2, 0.2)
		bow.BorderSizePixel = 0
		bow.BackgroundColor3 = Color3.fromRGB(235, 250, 255)
		bow.ZIndex = 4
		round(bow)
		bow.Parent = root
		local cap = Instance.new("Frame")
		cap.Name = "Cap"
		cap.AnchorPoint = Vector2.new(0.5, 0.5)
		cap.Position = UDim2.fromScale(0.42, 0.5)
		cap.Size = UDim2.fromScale(0.56, 0.56)
		cap.BorderSizePixel = 0
		cap.BackgroundColor3 = Color3.fromRGB(246, 232, 205)
		cap.ZIndex = 4
		round(cap)
		addStroke(cap, PANEL, 1)
		cap.Parent = root
		for k, pos in { Vector2.new(0.32, 0.4), Vector2.new(0.6, 0.38), Vector2.new(0.46, 0.68) } do
			local dot = Instance.new("Frame")
			dot.Name = "Spot" .. k
			dot.AnchorPoint = Vector2.new(0.5, 0.5)
			dot.Position = UDim2.fromScale(pos.X, pos.Y)
			dot.Size = UDim2.fromScale(0.26, 0.26)
			dot.BorderSizePixel = 0
			dot.ZIndex = 5
			round(dot)
			dot.Parent = cap
		end
	else
		round(root)
		if kind == "pod" then
			addStroke(root, PANEL, 1.5)
		end
	end
	root.Parent = overlay
	return root
end

-- Owner colour on a raft sprite's hull and cap spots.
local function paintRaft(root: Frame, c: Color3)
	local hull = root:FindFirstChild("Hull") :: Frame?
	if hull then
		hull.BackgroundColor3 = c
	end
	local cap = root:FindFirstChild("Cap")
	if cap then
		for _, d in cap:GetChildren() do
			if d:IsA("Frame") then
				d.BackgroundColor3 = c:Lerp(Color3.new(0, 0, 0), 0.15)
			end
		end
	end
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
					local trade = r.kind == "trade"
					local root = acquireRaftFrame(if trade then "pod" else "raft")
					local o = if type(r.owner) == "number" then r.owner else 0
					local c = ownerColor(o)
					local trail: { Frame } = {}
					if trade then
						root.BackgroundColor3 = c:Lerp(GOLD, 0.65)
						local stroke = root:FindFirstChildOfClass("UIStroke")
						if stroke then
							stroke.Color = c
						end
					else
						paintRaft(root, c)
						for k = 1, 5 do
							local puff = acquireRaftFrame("puff")
							puff.BackgroundColor3 = c:Lerp(Color3.new(1, 1, 1), 0.45)
							puff.Visible = false
							trail[k] = puff
						end
					end
					e = {
						root = root, tx = rx, ty = ry, dx = rx, dy = ry, gen = raftGen, trade = trade, owner = o,
						ang = 0, trail = trail, hist = {}, histT = 0,
					}
					rafts[r.id] = e
				end
				local cur = e :: Raft
				if math.abs(rx - cur.dx) > w / 2 then
					cur.dx = rx -- wrapped around the date line: jump instead of sliding across the map
					table.clear(cur.hist)
				end
				cur.tx, cur.ty, cur.gen = rx, ry, raftGen
			end
		end
	end
	for id, e in rafts do
		if e.gen ~= raftGen then
			e.root.Visible = false
			table.insert(raftPool[if e.trade then "pod" else "raft"], e.root)
			for _, puff in e.trail do
				puff.Visible = false
				table.insert(raftPool.puff, puff)
			end
			rafts[id] = nil
		end
	end
end

RunService.RenderStepped:Connect(function(dt: number)
	local size = imgSize()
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
		local turn = 1 - math.exp(-dt * 8)
		local raftPx = math.clamp(cellX * 1.6, 12, 26)
		local tradePx = math.clamp(cellX * 0.6, 4, 10)
		for _, e in rafts do
			local vx, vy = e.tx - e.dx, e.ty - e.dy
			e.dx += vx * alpha
			e.dy += vy * alpha
			-- x, y from the server are already tile-centre coordinates
			local p = offset + Vector2.new(e.dx / w, e.dy / h) * size
			local px = if e.trade then tradePx else raftPx
			e.root.Position = UDim2.fromOffset(p.X, p.Y)
			e.root.Size = UDim2.fromOffset(px, px)
			if not e.trade then
				-- Turn smoothly toward the heading.
				if vx * vx + vy * vy > 0.0004 then
					local target = math.atan2(vy, vx)
					local d = (target - e.ang + math.pi) % (2 * math.pi) - math.pi
					e.ang += d * turn
				end
				e.root.Rotation = math.deg(e.ang)
				-- Trail: a puff dropped every 0.07 s, the oldest fading out.
				e.histT += dt
				if e.histT >= 0.07 then
					e.histT = 0
					table.insert(e.hist, 1, Vector2.new(e.dx, e.dy))
					if #e.hist > #e.trail then
						table.remove(e.hist)
					end
				end
				for k, puff in e.trail do
					local q = e.hist[k]
					if q then
						local pp = offset + Vector2.new(q.X / w, q.Y / h) * size
						local ps = px * (0.42 - 0.06 * k)
						puff.Position = UDim2.fromOffset(pp.X, pp.Y)
						puff.Size = UDim2.fromOffset(ps, ps)
						puff.BackgroundTransparency = 0.25 + 0.14 * k
						puff.Visible = true
					else
						puff.Visible = false
					end
				end
			end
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
hookRemote("Names", setNames)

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
-- Returns ok, the tooltip text, and the tile it would build on: coastal
-- growths (docks) snap to your nearest free coast tile within 4 tiles of the
-- click (water included), so you don't have to hit the exact shore pixel.
local function evalPlacement(i: number, kind: string): (boolean, string, number)
	if not myId then
		return false, "Spectating", i
	elseif not spawned then
		return false, "Plant your colony first", i
	elseif not alive then
		return false, "Your colony was wiped out", i
	end
	do
		local def = growthDef(kind)
		local coastal = if def and def.coastal ~= nil then def.coastal == true else kind == "dock"
		local g0 = growthAt[i]
		if coastal and not (g0 and g0.kind == kind and g0.owner == myId) and (ownerAt(i) ~= myId or not touchesOwner(i, WATER)) then
			local cx, cy = i % w, i // w
			local best, bd = -1, math.huge
			for dy = -4, 4 do
				for dx = -4, 4 do
					local yy = cy + dy
					local d = dx * dx + dy * dy
					if yy >= 0 and yy < h and d <= 17 and d < bd then
						local j = yy * w + (cx + dx) % w
						local gj = growthAt[j]
						if ownerAt(j) == myId and touchesOwner(j, WATER) and (gj == nil or gj.kind == kind) and (gj or not tooCloseToOwnGrowth(j)) then
							best, bd = j, d
						end
					end
				end
			end
			if best >= 0 then
				i = best
			end
		end
	end
	if ownerAt(i) ~= myId then
		return false, "Build on your own land", i
	end
	local name = growthName(kind)
	local cost = growthCost(kind)
	local text: string
	local g = growthAt[i]
	if g then
		if g.kind ~= kind then
			return false, "Tile has a " .. growthName(g.kind), i
		end
		if g.level >= growthMaxLevel(kind) then
			return false, name .. " is at max level", i
		end
		text = string.format("Upgrade to level %d (%s)", g.level + 1, costText(cost))
	else
		local def = growthDef(kind)
		local coastal = if def and def.coastal ~= nil then def.coastal == true else kind == "dock"
		if coastal and not touchesOwner(i, WATER) then
			return false, name .. " must touch water", i
		end
		if tooCloseToOwnGrowth(i) then
			return false, "Too close to another growth", i
		end
		text = string.format("Build %s (%s)", name, costText(cost))
	end
	if cost and nutrients < cost then
		return false, string.format("%s - need %s nutrients", text, costText(cost)), i
	end
	return true, text, i
end

RunService.RenderStepped:Connect(function()
	local i = tileUnderMouse()
	if not i then
		hover.Visible = false
		tip.Visible = false
		return
	end
	local x, y = i % w, i // w
	local size = imgSize()
	local cell = size / Vector2.new(w, h)
	local box = Vector2.new(math.max(cell.X, HOVER_MIN), math.max(cell.Y, HOVER_MIN))
	local pos = offset + Vector2.new(x / w, y / h) * size + (cell - box) / 2
	hover.Position = UDim2.fromOffset(pos.X, pos.Y)
	hover.Size = UDim2.fromOffset(box.X, box.Y)
	hover.Visible = true
	if placingKind then
		local ok, text, at = evalPlacement(i, placingKind)
		if at ~= i then
			-- snapped to the coast: outline the tile it will really use
			local p2 = offset + Vector2.new((at % w) / w, (at // w) / h) * size + (cell - box) / 2
			hover.Position = UDim2.fromOffset(p2.X, p2.Y)
		end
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
	[Enum.KeyCode.Six] = 1,
	[Enum.KeyCode.Seven] = 2,
	[Enum.KeyCode.Eight] = 3,
	[Enum.KeyCode.Nine] = 4,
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

local function placeAt(i: number, kind: string)
	local ok, text, at = evalPlacement(i, kind)
	i = at
	if not ok then
		showToast(string.upper(text), INVALID)
		return
	end
	local k = table.find(GROWTH_ORDER, kind)
	if not k then
		return
	end
	-- Placement stays on, so you can drop several buildings in a row (they
	-- all build at once). Esc, right click or the same key again stops it.
	Action:FireServer("build", i, k)
end

-- Set by the weapons section below: handles a map click while aiming a weapon.
local weaponClickHook: ((number) -> boolean)? = nil

local function onClick()
	if not myId then
		return
	end
	local i = tileUnderMouse()
	if not i then
		return
	end
	if spawned and not alive then
		-- Wiped out: a click on open land replants your colony there.
		if ownerAt(i) == NEUTRAL then
			Action:FireServer("respawn", i, 0)
		end
		return
	end
	if weaponClickHook and weaponClickHook(i) then
		return
	end
	if placingKind then
		placeAt(i, placingKind)
		return
	end
	local me = myId :: number
	local o = ownerAt(i)
	local allyList = localPlayer:GetAttribute("SporefallAllies")
	local isAlly = type(allyList) == "string" and string.find("," .. allyList .. ",", "," .. o .. ",", 1, true) ~= nil
	if o ~= WATER and o ~= NEUTRAL and o ~= WITHERED and o ~= 252 and (o == me or isAlly or not spawned) then
		-- Yourself, an ally, or anyone before you plant: the match UI shows
		-- the colony's info panel. (Right click opens the action menu.)
		localPlayer:SetAttribute("SporefallSelected", o)
		localPlayer:SetAttribute("SporefallSelectedAt", os.clock())
		if isAlly then
			return
		end
	end
	if not spawned or (startedClock == nil and o == NEUTRAL) then
		-- Before the match starts (germination) a click on open land moves your colony.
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
			if noteAttackClick then
				noteAttackClick(i)
			end
		elseif myRaftsAtSea() >= MAX_RAFTS then
			showToast(string.format("ALL %d RAFTS ARE AT SEA", MAX_RAFTS), DANGER)
		else
			-- No dock needed: the raft leaves from your nearest coast on the same water.
			Action:FireServer("raft", i, share) -- the server says whether it launched
			showToast("SENDING RAFT...", ACCENT)
		end
	elseif o == WATER and not localPlayer:GetAttribute("SporefallShipSelected") then
		-- Water near a shore: the raft lands on the nearest coast (the server picks it).
		if myRaftsAtSea() >= MAX_RAFTS then
			showToast(string.format("ALL %d RAFTS ARE AT SEA", MAX_RAFTS), DANGER)
		else
			Action:FireServer("raft", i, share)
			showToast("SENDING RAFT...", ACCENT)
		end
	end
end

-- Naval invasion from the right-click menu (MatchUI sets SporefallNaval*).
localPlayer:GetAttributeChangedSignal("SporefallNavalAt"):Connect(function()
	local i = localPlayer:GetAttribute("SporefallNavalTile")
	if type(i) ~= "number" or not myId or not spawned then
		return
	end
	if myRaftsAtSea() >= MAX_RAFTS then
		showToast(string.format("ALL %d RAFTS ARE AT SEA", MAX_RAFTS), DANGER)
		return
	end
	-- Inland click: land on that colony's coast nearest the clicked spot.
	if not touchesOwner(i, WATER) then
		local o = ownerAt(i)
		local cx, cy = i % w, i // w
		local found: number? = nil
		for r = 1, 120 do
			for dy = -r, r do
				local y = cy + dy
				if y >= 0 and y < h then
					local step = if math.abs(dy) == r then 1 else 2 * r
					for dx = -r, r, step do
						local j = y * w + (cx + dx) % w
						if ownerAt(j) == o and touchesOwner(j, WATER) then
							found = j
							break
						end
					end
				end
				if found then
					break
				end
			end
			if found then
				break
			end
		end
		if not found then
			showToast("NO COAST TO LAND ON", DANGER)
			return
		end
		i = found
	end
	Action:FireServer("raft", i, share)
	showToast("NAVAL INVASION LAUNCHED", ACCENT)
end)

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
		-- A right click (not a drag) cancels placement mode, or else opens the
		-- action menu (MatchUI) on the colony under the mouse.
		local m = UserInputService:GetMouseLocation()
		if (m - rightDownAt).Magnitude <= CLICK_SLOP then
			if placingKind then
				setPlacing(nil)
			else
				local i = tileUnderMouse()
				local o = if i then ownerAt(i) else WATER
				local coastal = i ~= nil and o ~= WATER and touchesOwner(i, WATER)
				if o ~= WATER and o ~= WITHERED and (o ~= NEUTRAL or coastal) then
					localPlayer:SetAttribute("SporefallRadialCoastal", coastal)
					localPlayer:SetAttribute("SporefallRadialX", m.X)
					localPlayer:SetAttribute("SporefallRadialY", m.Y)
					localPlayer:SetAttribute("SporefallRadialTile", i)
					localPlayer:SetAttribute("SporefallRadial", o)
					localPlayer:SetAttribute("SporefallRadialAt", os.clock())
				end
			end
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

----------------------------------------------------------------------------
-- Colony name labels: each colony's name hovers over the middle of its
-- biggest region (the server picks the spot, ~2x a second), with its spore
-- count underneath. Positions glide between updates; text never blocks clicks.

;(function()
local LabelsRemote = net:FindFirstChild("Labels") :: RemoteEvent?
local labelFont = Font.new("rbxasset://fonts/families/GothamSSm.json", Enum.FontWeight.Bold)
local labelLayer = Instance.new("Frame")
labelLayer.Name = "ColonyLabels"
labelLayer.BackgroundTransparency = 1
labelLayer.Size = UDim2.fromScale(1, 1)
labelLayer.Active = false
labelLayer.ZIndex = 2
labelLayer.Parent = mapFrame

type LabelView = {
	root: Frame,
	name: TextLabel,
	spores: TextLabel,
	x: number, y: number, -- shown position (tile coords)
	tx: number, ty: number, -- target position
	r: number,
	shown: number, target: number, -- spore count (glides)
	seen: boolean,
}
local labelViews: { [number]: LabelView } = {}

local function compact(n: number): string
	n = math.max(0, math.floor(n))
	if n >= 1e6 then
		return string.format("%.1fM", n / 1e6)
	elseif n >= 1e4 then
		return string.format("%.1fK", n / 1e3)
	end
	return tostring(n)
end

local function makeLabelView(): LabelView
	local root = Instance.new("Frame")
	root.BackgroundTransparency = 1
	root.AnchorPoint = Vector2.new(0.5, 0.5)
	root.Size = UDim2.fromOffset(300, 60)
	root.Active = false
	root.ZIndex = 2
	local function text(name: string, yScale: number, hScale: number): TextLabel
		local t = Instance.new("TextLabel")
		t.Name = name
		t.BackgroundTransparency = 1
		t.Active = false
		t.FontFace = labelFont
		t.TextColor3 = Color3.new(1, 1, 1)
		t.TextStrokeColor3 = Color3.fromRGB(5, 10, 25)
		t.TextStrokeTransparency = 0.2
		t.TextScaled = false
		t.Position = UDim2.fromScale(0, yScale)
		t.Size = UDim2.fromScale(1, hScale)
		t.ZIndex = 2
		t.Parent = root
		return t
	end
	local view: LabelView = {
		root = root,
		name = text("Name", 0, 0.6),
		spores = text("Spores", 0.6, 0.4),
		x = 0, y = 0, tx = 0, ty = 0, r = 1, shown = 0, target = 0, seen = false,
	}
	root.Parent = labelLayer
	return view
end

local function onLabels(list: any)
	if type(list) ~= "table" then
		return
	end
	for _, v in labelViews do
		v.seen = false
	end
	for _, l in list do
		if type(l) == "table" and type(l.id) == "number" and type(l.x) == "number" and type(l.y) == "number" then
			local v = labelViews[l.id]
			if not v then
				v = makeLabelView()
				v.x, v.y = l.x, l.y
				v.shown = if type(l.spores) == "number" then l.spores else 0
				labelViews[l.id] = v
			end
			-- shortest way round the east-west wrap
			local tx = l.x
			local dx = tx - v.x
			if dx > w / 2 then
				v.x += w
			elseif dx < -w / 2 then
				v.x -= w
			end
			v.tx, v.ty = tx, l.y
			v.r = if type(l.r) == "number" then l.r else 1
			v.target = if type(l.spores) == "number" then l.spores else v.target
			v.seen = true
		end
	end
	for id, v in labelViews do
		if not v.seen then
			v.root:Destroy()
			labelViews[id] = nil
		end
	end
end
if LabelsRemote then
	LabelsRemote.OnClientEvent:Connect(onLabels)
else
	task.spawn(function()
		local r = net:WaitForChild("Labels", 30) :: RemoteEvent?
		if r then
			r.OnClientEvent:Connect(onLabels)
		else
			warn("[Sporefall] Labels remote missing; colony names won't show on the map")
		end
	end)
end

-- Flags beside the names (FlagArt: one atlas image for every flag).
local FlagArt = require(Shared:WaitForChild("FlagArt"))
FlagArt.listen()
local function labelFlagHook(root: Frame, id: number, textPx: number, _nameText: string)
	local flag = root:FindFirstChild("Flag") :: ImageLabel?
	if not flag then
		flag = FlagArt.new(root)
	end
	local f = flag :: ImageLabel
	FlagArt.apply(f, FlagArt.codeFor(id))
	local nameL = root:FindFirstChild("Name") :: TextLabel?
	if f.Visible and nameL then
		local fh = math.floor(textPx * 0.9 + 0.5)
		local fw = math.floor(fh * 4 / 3 + 0.5)
		local half = nameL.TextBounds.X / 2
		f.AnchorPoint = Vector2.new(1, 0.5)
		f.Size = UDim2.fromOffset(fw, fh)
		f.Position = UDim2.new(0.5, -half - math.max(3, textPx * 0.25), 0.3, 0)
		f.ZIndex = 2
	end
end

local MY_LABEL_COLOR = Color3.fromRGB(150, 245, 255)
local ALLY_LABEL_COLOR = Color3.fromRGB(120, 255, 160)
-- Allies come from the match UI script (a "SporefallAllies" attribute on the
-- local player: comma-separated colony ids).
local allySet: { [number]: boolean } = {}
local function readAllies()
	table.clear(allySet)
	local a = localPlayer:GetAttribute("SporefallAllies")
	if type(a) == "string" then
		for part in string.gmatch(a, "%d+") do
			allySet[tonumber(part) :: number] = true
		end
	end
end
readAllies()
localPlayer:GetAttributeChangedSignal("SporefallAllies"):Connect(readAllies)

-- Labels never overlap: biggest first (yours always), a smaller label whose
-- box would touch one already placed is hidden until there is room.
type Placed = { x0: number, y0: number, x1: number, y1: number }
;(function()
local order: { number } = {}
-- HUD panels count as already placed, so map labels never show under (or
-- through) the UI. Refreshed a few times a second.
local hudRects: { Placed } = {}
local hudAt = 0
local function hudBoxes()
	if os.clock() - hudAt < 0.2 then
		return
	end
	hudAt = os.clock()
	table.clear(hudRects)
	local function add(f: Instance?)
		if f and f:IsA("GuiObject") and f.Visible and f.AbsoluteSize.X > 0 then
			local p0, sz = f.AbsolutePosition, f.AbsoluteSize
			table.insert(hudRects, { x0 = p0.X, y0 = p0.Y, x1 = p0.X + sz.X, y1 = p0.Y + sz.Y })
		end
	end
	local function addChildren(f: Instance?)
		if f then
			for _, c in f:GetChildren() do
				add(c)
			end
		end
	end
	addChildren(gui:FindFirstChild("LeftStack"))
	addChildren(gui:FindFirstChild("RightColumn"))
	add(gui:FindFirstChild("Dock"))
	add(gui:FindFirstChild("Weapons"))
	add(gui:FindFirstChild("TopCenter"))
	local pg = gui.Parent
	local matchGui = pg and pg:FindFirstChild("SporefallMatchGui")
	addChildren(matchGui and matchGui:FindFirstChild("TopStack"))
end
RunService.RenderStepped:Connect(function(dt: number)
	hudBoxes()
	local size = imgSize()
	local pxPerTile = size.X / w
	local screen = mapFrame.AbsoluteSize
	local a = 1 - math.exp(-dt * 6)
	table.clear(order)
	for id in labelViews do
		table.insert(order, id)
	end
	table.sort(order, function(x: number, y: number): boolean
		local mx, my = myId ~= nil and x == myId, myId ~= nil and y == myId
		if mx ~= my then
			return mx
		end
		local rx, ry = labelViews[x].r, labelViews[y].r
		if rx ~= ry then
			return rx > ry
		end
		return x < y
	end)
	local placed: { Placed } = {}
	for _, id in order do
		local v = labelViews[id]
		v.x += (v.tx - v.x) * a
		v.y += (v.ty - v.y) * a
		if v.x < 0 then
			v.x += w
			v.tx += w
		elseif v.x >= w then
			v.x -= w
			v.tx -= w
		end
		v.shown += (v.target - v.shown) * a
		local mine = myId ~= nil and id == myId
		local radiusPx = v.r * pxPerTile
		local textPx = math.clamp(radiusPx * 0.9, 9, 40)
		local visible = mine or radiusPx >= 6
		local p = offset + Vector2.new(v.x / w, v.y / h) * size
		if visible and (p.X < -200 or p.Y < -60 or p.X > screen.X + 200 or p.Y > screen.Y + 60) then
			visible = false
		end
		local nameText = if mine then localPlayer.Name else (nameOf[id] or boardNameOf[id] or ("Colony #" .. id))
		if visible then
			-- Estimated text box (Gotham bold ~0.62 em per character), plus room for the flag.
			local bw = (#nameText * 0.62 + 1.6) * textPx
			local bh = textPx * 1.8
			local box = { x0 = p.X - bw / 2, y0 = p.Y - bh / 2, x1 = p.X + bw / 2, y1 = p.Y + bh / 2 }
			for _, q in hudRects do
				if box.x0 < q.x1 and box.x1 > q.x0 and box.y0 < q.y1 and box.y1 > q.y0 then
					visible = false -- never under the HUD, yours included
					break
				end
			end
			local others: { Placed } = if visible then placed else {}
			for _, q in others do
				if box.x0 < q.x1 and box.x1 > q.x0 and box.y0 < q.y1 and box.y1 > q.y0 then
					visible = mine -- yours always shows
					break
				end
			end
			if visible then
				table.insert(placed, box)
			end
		end
		v.root.Visible = visible
		if visible then
			v.root.Position = UDim2.fromOffset(math.floor(p.X + 0.5), math.floor(p.Y + 0.5))
			v.root.Size = UDim2.fromOffset(math.max(120, textPx * 14), textPx * 1.9)
			v.name.TextSize = textPx
			v.spores.TextSize = math.max(8, textPx * 0.7)
			v.name.Text = nameText
			v.name.TextColor3 = if mine then MY_LABEL_COLOR elseif allySet[id] then ALLY_LABEL_COLOR else Color3.new(1, 1, 1)
			v.spores.Text = compact(v.shown)
			labelFlagHook(v.root, id, textPx, nameText)
			-- linked-rings ally icon on the right of the name
			local allyIcon = v.root:FindFirstChild("AllyIcon") :: ImageLabel?
			if allySet[id] and not allyIcon then
				local g = (require(Shared:WaitForChild("IconArt")) :: any).glyph(v.root, "ally")
				g.Name = "AllyIcon"
				g.ImageColor3 = ALLY_LABEL_COLOR
				g.ZIndex = 2
				allyIcon = g
			end
			if allyIcon then
				allyIcon.Visible = allySet[id] == true
				local side = math.floor(textPx * 1.05 + 0.5)
				allyIcon.AnchorPoint = Vector2.new(0, 0.5)
				allyIcon.Size = UDim2.fromOffset(side, side)
				allyIcon.Position = UDim2.new(0.5, v.name.TextBounds.X / 2 + math.max(3, textPx * 0.25), 0.3, 0)
			end
		end
	end
end)
end)()


----------------------------------------------------------------------------
-- Phase 4: superweapons. WEAPONS panel (bottom-right, Z / X / C), aiming
-- mode with a blast-radius circle, bombs flying in arcs, blast flashes.
end)()

-- Wrapped in a function: the script's top level is out of local slots.
;(function()
local TweenService = game:GetService("TweenService")
local WEAPON_ORDER: { string } = if type(CFG.WeaponOrder) == "table" then CFG.WeaponOrder else { "wither", "great", "burst" }
local WEAPON_KEYS = { Enum.KeyCode.Z, Enum.KeyCode.X, Enum.KeyCode.C }
local WEAPON_KEY_NAMES = { "Z", "X", "C" }
local BLIGHT = Color3.fromRGB(190, 90, 255)
local WARN_RING = Color3.fromRGB(255, 120, 60)

local function weaponDef(kind: string): any
	local ws = CFG.Weapons
	return if type(ws) == "table" then ws[kind] else nil
end
local function weaponName(kind: string): string
	local d = weaponDef(kind)
	return if d and type(d.name) == "string" then d.name else kind
end
local function weaponCost(kind: string): number
	local d = weaponDef(kind)
	return if d and type(d.cost) == "number" then d.cost else math.huge
end
local function weaponRadius(kind: string): number
	local d = weaponDef(kind)
	return if d and type(d.radius) == "number" then d.radius else 5
end
local function hasPit(): boolean
	return myId ~= nil and (myLevels.pit or 0) > 0
end
local function graceLeft(): number
	local g = if type(CFG.LaunchGraceSeconds) == "number" then CFG.LaunchGraceSeconds else 0
	if not startedClock then
		return g
	end
	return math.max(0, g - (os.clock() - startedClock) * speed)
end

local aiming: string? = nil

local weaponPanel = Instance.new("Frame")
weaponPanel.Name = "Weapons"
weaponPanel.AnchorPoint = Vector2.new(1, 1)
weaponPanel.Position = UDim2.new(1, -MARGIN, 1, -MARGIN)
weaponPanel.Size = UDim2.fromOffset(0, 0)
weaponPanel.AutomaticSize = Enum.AutomaticSize.XY
stylePanel(weaponPanel)
weaponPanel.Active = true
weaponPanel.Parent = gui
scaled(weaponPanel)
padding(weaponPanel, 10, 8)
listLayout(weaponPanel, Enum.FillDirection.Vertical, 6)
do
	local cap = makeLabel("Caption", weaponPanel)
	cap.Size = UDim2.fromOffset(170, 16)
	cap.TextSize = 12
	cap.TextColor3 = MUTED
	cap.TextXAlignment = Enum.TextXAlignment.Left
	cap.Text = "WEAPONS  (NEED A PIT)"
	cap.LayoutOrder = 0
end

type WeaponButton = { button: TextButton, stroke: UIStroke, name: TextLabel, cost: TextLabel }
local weaponButtons: { WeaponButton } = {}

local function refreshWeaponButtons()
	local pit = hasPit()
	local grace = graceLeft()
	for k, wb in weaponButtons do
		local kind = WEAPON_ORDER[k]
		local cost = weaponCost(kind)
		local ok = pit and nutrients >= cost and grace <= 0
		local selected = aiming == kind
		local fg = if selected then PANEL elseif ok then BLIGHT else DISABLED
		wb.button.BackgroundColor3 = if selected then BLIGHT else PANEL
		wb.button.BackgroundTransparency = if selected then 0 else 0.2
		wb.stroke.Color = if ok or selected then BLIGHT else DISABLED
		wb.name.TextColor3 = fg
		wb.cost.Text = if not pit then "NO BLIGHT PIT"
			elseif grace > 0 then string.format("UNLOCKS IN %ds", math.ceil(grace))
			else fmtInt(math.ceil(cost)) .. " N"
		wb.cost.TextColor3 = if selected then PANEL elseif ok then GOLD else DANGER
	end
end

local aimRing = Instance.new("Frame")
aimRing.Name = "AimRing"
aimRing.AnchorPoint = Vector2.new(0.5, 0.5)
aimRing.BackgroundColor3 = WARN_RING
aimRing.BackgroundTransparency = 0.85
aimRing.Active = false
aimRing.Visible = false
aimRing.ZIndex = 3
aimRing.Parent = mapFrame
do
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0.5, 0)
	c.Parent = aimRing
	addStroke(aimRing, WARN_RING, 2)
end

local function setAiming(kind: string?)
	aiming = kind
	if kind then
		setPlacing(nil)
		showToast("AIM " .. string.upper(weaponName(kind)) .. "  -  CLICK TO LAUNCH  RIGHT CLICK / ESC: CANCEL", BLIGHT)
	end
	aimRing.Visible = kind ~= nil
	refreshWeaponButtons()
end

for k, kind in WEAPON_ORDER do
	local b = Instance.new("TextButton")
	b.Name = "Weapon_" .. kind
	b.Size = UDim2.fromOffset(170, 42)
	b.LayoutOrder = k
	b.AutoButtonColor = false
	b.BorderSizePixel = 0
	b.Text = ""
	b.Parent = weaponPanel
	addCorner(b, 6)
	local stroke = addStroke(b, BLIGHT, 1)
	animateButton(b, stroke)
	local nameL = makeLabel("Name", b)
	nameL.Size = UDim2.new(1, -16, 0, 18)
	nameL.Position = UDim2.fromOffset(8, 3)
	nameL.TextSize = 14
	nameL.TextXAlignment = Enum.TextXAlignment.Left
	nameL.Text = "[" .. (WEAPON_KEY_NAMES[k] or "?") .. "] " .. string.upper(weaponName(kind))
	local costL = makeLabel("Cost", b)
	costL.Size = UDim2.new(1, -16, 0, 16)
	costL.Position = UDim2.fromOffset(8, 22)
	costL.TextSize = 12
	costL.TextXAlignment = Enum.TextXAlignment.Left
	b.MouseButton1Click:Connect(function()
		setAiming(if aiming == kind then nil else kind)
	end)
	weaponButtons[k] = { button = b, stroke = stroke, name = nameL, cost = costL }
end
refreshWeaponButtons()
task.spawn(function()
	while true do
		task.wait(0.5)
		refreshWeaponButtons()
	end
end)

weaponClickHook = function(i: number): boolean
	local kind = aiming
	if not kind then
		return false
	end
	if not hasPit() then
		showToast("BUILD A BLIGHT PIT FIRST  [4]", DANGER)
	elseif graceLeft() > 0 then
		showToast(string.format("WEAPONS UNLOCK IN %ds", math.ceil(graceLeft())), DANGER)
	elseif nutrients < weaponCost(kind) then
		showToast("NOT ENOUGH NUTRIENTS", DANGER)
	else
		local idx = table.find(WEAPON_ORDER, kind) or 1
		Action:FireServer("launch", i, idx)
		showToast(string.upper(weaponName(kind)) .. " LAUNCHED", BLIGHT)
	end
	if not (UserInputService:IsKeyDown(Enum.KeyCode.LeftShift) or UserInputService:IsKeyDown(Enum.KeyCode.RightShift)) then
		setAiming(nil)
	end
	return true
end

UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
	if input.KeyCode == Enum.KeyCode.Escape and aiming then
		setAiming(nil)
		return
	end
	if input.UserInputType == Enum.UserInputType.MouseButton2 and aiming then
		setAiming(nil)
		return
	end
	if processed or input.UserInputType ~= Enum.UserInputType.Keyboard then
		return
	end
	local k = table.find(WEAPON_KEYS, input.KeyCode)
	if k and WEAPON_ORDER[k] then
		local kind = WEAPON_ORDER[k]
		setAiming(if aiming == kind then nil else kind)
	end
end)

-- Bombs in flight: a glowing dot on an arc, a short trail, a ring on the target.
type BombView = { dot: Frame, trail: { Frame }, ring: Frame, t: number, tt: number, b: any }
local bombViews: { [number]: BombView } = {}
local TRAIL = 6

local function circleFrame(parent: Instance, color: Color3, transparency: number, z: number): Frame
	local f = Instance.new("Frame")
	f.AnchorPoint = Vector2.new(0.5, 0.5)
	f.BackgroundColor3 = color
	f.BackgroundTransparency = transparency
	f.BorderSizePixel = 0
	f.Active = false
	f.ZIndex = z
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0.5, 0)
	c.Parent = f
	f.Parent = parent
	return f
end

local function onBombs(list: any)
	if type(list) ~= "table" then
		return
	end
	local seen: { [number]: boolean } = {}
	for _, b in list do
		if type(b) == "table" and type(b.id) == "number" then
			seen[b.id] = true
			local v = bombViews[b.id]
			if not v then
				local col = ownerColor(if type(b.owner) == "number" then b.owner else 0)
				local trail = {}
				for k = 1, TRAIL do
					trail[k] = circleFrame(overlay, col, 0.3 + k * 0.1, 3)
				end
				local ring = circleFrame(overlay, WARN_RING, 0.9, 2)
				addStroke(ring, WARN_RING, 1.5)
				v = { dot = circleFrame(overlay, Color3.new(1, 1, 1), 0, 4), trail = trail, ring = ring, t = b.t or 0, tt = b.t or 0, b = b }
				addStroke(v.dot, col, 2)
				bombViews[b.id] = v
			end
			v.b = b
			v.tt = if type(b.t) == "number" then b.t else v.tt
		end
	end
	for id, v in bombViews do
		if not seen[id] then
			v.dot:Destroy()
			v.ring:Destroy()
			for _, f in v.trail do
				f:Destroy()
			end
			bombViews[id] = nil
		end
	end
end

local function hookRemote(name: string, fn: (any) -> ())
	local r = net:FindFirstChild(name) :: RemoteEvent?
	if r then
		r.OnClientEvent:Connect(fn)
	else
		task.spawn(function()
			local r2 = net:WaitForChild(name, 30) :: RemoteEvent?
			if r2 then
				r2.OnClientEvent:Connect(fn)
			else
				warn("[Sporefall] " .. name .. " remote missing")
			end
		end)
	end
end
hookRemote("Bombs", onBombs)

-- Blast flash: an expanding ring that fades out.
hookRemote("Blasts", function(ev: any)
	if type(ev) ~= "table" or type(ev.x) ~= "number" or type(ev.y) ~= "number" then
		return
	end
	local size = imgSize()
	local px = size.X / w
	local p = offset + Vector2.new(ev.x / w, ev.y / h) * size
	local r = (if type(ev.radius) == "number" then ev.radius else 5) * px
	local col = if ev.intercepted then Color3.new(1, 1, 1) else BLIGHT
	if ev.intercepted then
		r = math.max(10, r * 0.3)
	end
	local f = circleFrame(overlay, col, 0.3, 4)
	f.Position = UDim2.fromOffset(p.X, p.Y)
	f.Size = UDim2.fromOffset(r * 0.3, r * 0.3)
	local st = addStroke(f, col, 3)
	TweenService:Create(f, TweenInfo.new(0.9, Enum.EasingStyle.Quad, Enum.EasingDirection.Out), {
		Size = UDim2.fromOffset(r * 2, r * 2),
		BackgroundTransparency = 1,
	}):Play()
	TweenService:Create(st, TweenInfo.new(0.9), { Transparency = 1 }):Play()
	task.delay(1, function()
		f:Destroy()
	end)
	if ev.intercepted then
		showToast("A SPORE NET SHOT DOWN A BOMB", Color3.new(1, 1, 1))
	end
end)

RunService.RenderStepped:Connect(function(dt: number)
	local size = imgSize()
	local px = size.X / w
	-- aiming circle follows the mouse
	if aiming then
		local i = tileUnderMouse()
		if i then
			local p = offset + Vector2.new((i % w + 0.5) / w, (i // w + 0.5) / h) * size
			local d = weaponRadius(aiming) * 2 * px
			aimRing.Position = UDim2.fromOffset(p.X, p.Y)
			aimRing.Size = UDim2.fromOffset(math.max(8, d), math.max(8, d))
			aimRing.Visible = true
		else
			aimRing.Visible = false
		end
	end
	-- bombs
	local a = 1 - math.exp(-dt * 10)
	for _, v in bombViews do
		local b = v.b
		v.t += (v.tt - v.t) * a
		local sx, sy, tx, ty = b.sx or 0, b.sy or 0, b.tx or 0, b.ty or 0
		local dist = math.sqrt((tx - sx) ^ 2 + (ty - sy) ^ 2)
		local function at(t: number): Vector2
			local x = sx + (tx - sx) * t
			local y = sy + (ty - sy) * t - dist * 0.25 * 4 * t * (1 - t) -- arc height ~ a quarter of the distance
			return offset + Vector2.new(x / w, y / h) * size
		end
		local p = at(v.t)
		v.dot.Position = UDim2.fromOffset(p.X, p.Y)
		v.dot.Size = UDim2.fromOffset(8, 8)
		for k, f in v.trail do
			local q = at(math.max(0, v.t - k * 0.015))
			f.Position = UDim2.fromOffset(q.X, q.Y)
			f.Size = UDim2.fromOffset(math.max(2, 6 - k * 0.7), math.max(2, 6 - k * 0.7))
		end
		local tp = offset + Vector2.new(tx / w, ty / h) * size
		local d = weaponRadius(b.kind or "wither") * 2 * px * (1 + 0.08 * math.sin(os.clock() * 8))
		v.ring.Position = UDim2.fromOffset(tp.X, tp.Y)
		v.ring.Size = UDim2.fromOffset(math.max(8, d), math.max(8, d))
	end
end)
end)()


----------------------------------------------------------------------------
-- Debug panel (Roblox Studio only; the server also ignores it on live
-- servers): unlimited spores / nutrients for testing.
;(function()
	if not RunService:IsStudio() or CFG.DebugTools == false then
		return
	end
	local panel = Instance.new("Frame")
	panel.Name = "Debug"
	-- Last in the left stack, under every other left panel.
	panel.LayoutOrder = 100
	panel.Size = UDim2.fromOffset(0, 0)
	panel.AutomaticSize = Enum.AutomaticSize.XY
	stylePanel(panel)
	panel.Active = true
	panel.Parent = gui:FindFirstChild("LeftStack")
	scaled(panel)
	padding(panel, 8, 6)
	listLayout(panel, Enum.FillDirection.Vertical, 4)
	local cap = makeLabel("Caption", panel)
	cap.Size = UDim2.fromOffset(150, 14)
	cap.TextSize = 11
	cap.TextColor3 = DANGER
	cap.TextXAlignment = Enum.TextXAlignment.Left
	cap.Text = "DEBUG (STUDIO ONLY)"
	cap.LayoutOrder = 0
	for which, label in { "UNLIMITED SPORES", "UNLIMITED NUTRIENTS" } do
		local on = false
		local b = toggleButton("Debug" .. which, panel, Vector2.new(190, 28), label .. ": OFF", nil)
		b.TextSize = 12
		b.LayoutOrder = which
		styleToggle(b, false)
		b.MouseButton1Click:Connect(function()
			on = not on
			Action:FireServer("debug", which, if on then 1 else 0)
			styleToggle(b, on)
			b.Text = label .. (if on then ": ON" else ": OFF")
		end)
	end
end)()

----------------------------------------------------------------------------
-- Battle indicator: where you clicked to attack, a badge shows your spores in
-- the fight vs the enemy's spores. Green: you're stronger. Red: they are.
-- Also: WASD / arrow keys move the camera.
;(function()
	-- A badge eases toward a smoothed anchor (the front's tile averaged over
	-- recent updates) with a damped spring, so it never jumps; its numbers
	-- count toward the latest values; it fades in and out. Fixed width with
	-- centred text, so a changing number does not shift it sideways.
	type Badge = {
		frame: Frame,
		label: TextLabel,
		tile: number,
		seen: number,
		px: number,
		py: number,
		vx: number,
		vy: number,
		ax: number,
		ay: number,
		placed: boolean,
		mine: number,
		enemy: number,
		showMine: number,
		showEnemy: number,
		neutral: boolean,
		alpha: number,
		dying: boolean,
	}
	local badges: { [number]: Badge } = {} -- by target owner code

	local function compactN(n: number): string
		n = math.max(0, math.floor(n))
		if n >= 1e6 then
			return string.format("%.2fM", n / 1e6)
		elseif n >= 1e4 then
			return string.format("%.1fK", n / 1e3)
		end
		return tostring(n)
	end

	local function makeBadge(tile: number): Badge
		local f = Instance.new("Frame")
		f.AnchorPoint = Vector2.new(0.5, 1)
		f.Size = UDim2.fromOffset(220, 24)
		f.BackgroundTransparency = 1 -- plain text over the front, no box
		f.BorderSizePixel = 0
		f.Active = false
		f.ZIndex = 5
		local l = Instance.new("TextLabel")
		l.BackgroundTransparency = 1
		l.Size = UDim2.fromScale(1, 1)
		l.FontFace = Font.new("rbxasset://fonts/families/GothamSSm.json", Enum.FontWeight.Bold)
		l.TextSize = 15
		l.TextColor3 = Color3.new(1, 1, 1)
		l.TextStrokeColor3 = Color3.fromRGB(5, 10, 25)
		l.TextStrokeTransparency = 1
		l.TextTransparency = 1
		l.Active = false
		l.ZIndex = 5
		l.Parent = f
		f.Parent = mapFrame
		local tx, ty = (tile % w) + 0.5, (tile // w) + 0.5
		return {
			frame = f,
			label = l,
			tile = tile,
			seen = os.clock(),
			px = tx,
			py = ty,
			vx = 0,
			vy = 0,
			ax = tx,
			ay = ty,
			placed = false,
			mine = 0,
			enemy = 0,
			showMine = 0,
			showEnemy = 0,
			neutral = false,
			alpha = 0,
			dying = false,
		}
	end

	-- Fold a new front tile into the smoothed anchor (wrap aware).
	local function feedAnchor(b: Badge, tile: number, weight: number)
		local tx, ty = (tile % w) + 0.5, (tile // w) + 0.5
		local dx = tx - b.ax
		if dx > w / 2 then
			tx -= w
		elseif dx < -w / 2 then
			tx += w
		end
		b.ax += (tx - b.ax) * weight
		b.ay += (ty - b.ay) * weight
	end

	noteAttackClick = function(i: number)
		local target = ownerAt(i)
		local b = badges[target]
		if b then
			b.tile = i
			b.dying = false
			feedAnchor(b, i, 0.5)
		else
			badges[target] = makeBadge(i)
		end
		badges[target].seen = os.clock()
	end

	battleHook = function(list: any)
		local live: { [number]: boolean } = {}
		if type(list) == "table" then
			for _, a in list do
				if type(a) == "table" and type(a.target) == "number" then
					live[a.target] = true
					local front = if type(a.tile) == "number" and a.tile >= 0 then a.tile else nil
					local b = badges[a.target]
					if not b and front then
						b = makeBadge(front)
						badges[a.target] = b
					end
					if b and front then
						b.tile = front
						b.dying = false
						feedAnchor(b, front, 0.3) -- average out tick-to-tick jumps
					end
					if b then
						b.mine = if type(a.spores) == "number" then a.spores else 0
						b.enemy = if type(a.enemy) == "number" then a.enemy else 0
						b.neutral = a.target == 0
						b.seen = os.clock()
					end
				end
			end
		end
		-- Fights that ended: the spores came home; fade the badge out.
		for target, b in badges do
			if not live[target] and os.clock() - b.seen > 1 then
				b.dying = true
			end
		end
	end

	local PAN_KEYS: { [Enum.KeyCode]: Vector2 } = {
		[Enum.KeyCode.W] = Vector2.new(0, 1),
		[Enum.KeyCode.Up] = Vector2.new(0, 1),
		[Enum.KeyCode.S] = Vector2.new(0, -1),
		[Enum.KeyCode.Down] = Vector2.new(0, -1),
		[Enum.KeyCode.A] = Vector2.new(1, 0),
		[Enum.KeyCode.Left] = Vector2.new(1, 0),
		[Enum.KeyCode.D] = Vector2.new(-1, 0),
		[Enum.KeyCode.Right] = Vector2.new(-1, 0),
	}
	local PAN_SPEED = 700 -- screen pixels per second

	RunService.RenderStepped:Connect(function(dt: number)
		-- camera keys (not while typing in chat)
		if not UserInputService:GetFocusedTextBox() then
			local dir = Vector2.zero
			for key, v in PAN_KEYS do
				if UserInputService:IsKeyDown(key) then
					dir += v
				end
			end
			if dir.Magnitude > 0 then
				offset += dir.Unit * PAN_SPEED * dt
				applyView()
			end
		end
		-- Q / E zoom in / out around the screen centre (held keys zoom smoothly)
		if not UserInputService:GetFocusedTextBox() then
			local zq = UserInputService:IsKeyDown(Enum.KeyCode.Q)
			local ze = UserInputService:IsKeyDown(Enum.KeyCode.E)
			if zq ~= ze then
				zoomAt(mapFrame.AbsoluteSize / 2, (if zq then 2.2 else 1 / 2.2) ^ dt)
			end
		end
		-- Badges: a critically damped spring toward the smoothed anchor, numbers
		-- counting toward the latest values, fade in / out.
		local size = imgSize()
		local K = 30 -- spring stiffness; damping 2*sqrt(K) = no overshoot
		local D = 2 * math.sqrt(K)
		local step = math.min(dt, 0.05)
		local count = 1 - math.exp(-dt * 10)
		local fade = 1 - math.exp(-dt * 10)
		for target, b in badges do
			if not b.placed then
				b.px, b.py, b.placed = b.ax, b.ay, true
			end
			-- keep the position next to the anchor across the east-west wrap
			if b.ax - b.px > w / 2 then
				b.px += w
			elseif b.ax - b.px < -w / 2 then
				b.px -= w
			end
			b.vx += ((b.ax - b.px) * K - b.vx * D) * step
			b.vy += ((b.ay - b.py) * K - b.vy * D) * step
			b.px += b.vx * step
			b.py += b.vy * step
			b.showMine += (b.mine - b.showMine) * count
			b.showEnemy += (b.enemy - b.showEnemy) * count
			b.alpha += ((if b.dying then 0 else 1) - b.alpha) * fade
			if b.dying and b.alpha < 0.02 then
				b.frame:Destroy()
				badges[target] = nil
				continue
			end
			local l = b.label
			local winning = b.mine >= b.enemy
			l.TextColor3 = l.TextColor3:Lerp(
				if b.neutral or winning then Color3.fromRGB(120, 255, 160) else Color3.fromRGB(255, 110, 130),
				fade
			)
			l.Text = if b.neutral
				then compactN(b.showMine)
				else compactN(b.showMine) .. "  VS  " .. compactN(b.showEnemy)
			l.TextTransparency = 1 - b.alpha
			l.TextStrokeTransparency = 1 - b.alpha
			local p = offset + Vector2.new((b.px % w) / w, b.py / h) * size
			b.frame.Position = UDim2.fromOffset(p.X, p.Y - 6)
		end
	end)
end)()

----------------------------------------------------------------------------
-- Building / weapon explanations, capture flash and hover glow.
;(function()
	-- 1. Explanations: hovering a build or weapon button shows what it does.
	local info = Instance.new("Frame")
	info.Name = "InfoTip"
	info.AnchorPoint = Vector2.new(0.5, 1)
	info.Size = UDim2.fromOffset(300, 0)
	info.AutomaticSize = Enum.AutomaticSize.Y
	info.Visible = false
	info.ZIndex = 30
	stylePanel(info)
	info.Parent = gui
	scaled(info)
	padding(info, 10, 8)
	listLayout(info, Enum.FillDirection.Vertical, 4)
	local title = makeLabel("Title", info)
	title.Size = UDim2.new(1, 0, 0, 18)
	title.TextSize = 15
	title.TextColor3 = ACCENT
	title.TextXAlignment = Enum.TextXAlignment.Left
	title.ZIndex = 31
	title.LayoutOrder = 1
	local body = makeLabel("Body", info)
	body.Size = UDim2.new(1, 0, 0, 0)
	body.AutomaticSize = Enum.AutomaticSize.Y
	body.TextSize = 13
	body.TextWrapped = true
	body.TextXAlignment = Enum.TextXAlignment.Left
	body.TextColor3 = TEXT
	body.ZIndex = 31
	body.LayoutOrder = 2

	local function hook(button: GuiObject, def: any)
		if type(def) ~= "table" or type(def.desc) ~= "string" then
			return
		end
		button.MouseEnter:Connect(function()
			title.Text = string.upper(tostring(def.name or ""))
			body.Text = def.desc
				.. (if type(def.buildSeconds) == "number" then string.format("\nBUILDS IN %d S (UPGRADES TOO). NO LEVEL CAP.", def.buildSeconds) else "")
			local p = button.AbsolutePosition
			info.Position = UDim2.fromOffset(
				math.floor(p.X + button.AbsoluteSize.X / 2),
				math.floor(p.Y - 8)
			)
			info.Visible = true
		end)
		button.MouseLeave:Connect(function()
			info.Visible = false
		end)
	end
	task.defer(function()
		for _, d in gui:GetDescendants() do
			if d:IsA("TextButton") then
				local kind = string.match(d.Name, "^Build_(.+)$")
				local weapon = string.match(d.Name, "^Weapon_(.+)$")
				if kind then
					hook(d, (CFG.Growths or {})[kind])
				elseif weapon then
					hook(d, (CFG.Weapons or {})[weapon])
				end
			end
		end
	end)

	-- 2. Capture flash: land that changes hands lights up and fades into its
	-- new colour over FLASH seconds, so fronts visibly roll forward.
	local FLASH = 0.45
	local MAX_FLASH = 6000
	local flashAt: { [number]: number } = {}
	local flashCount = 0
	-- 3. Hover glow: every tile of the colony under the mouse is brightened.
	local hovered = -1
	-- 4. Chitin Wall cover: your land inside one of your walls' radius is shaded darker.
	local wallCover = buffer.create(tileCount)
	local WALL_SHADE = 0.68

	local basePaint = paint
	paint = function(i: number)
		basePaint(i)
		local o = buffer.readu8(owner, i)
		local amt = 0
		local t = flashAt[i]
		if t then
			local age = os.clock() - t
			if age >= FLASH then
				flashAt[i] = nil
				flashCount -= 1
			else
				amt = 0.6 * (1 - age / FLASH)
			end
		end
		if myId and o == myId and buffer.readu8(wallCover, i) == 1 then
			local p = i * 4
			for c = 0, 2 do
				buffer.writeu8(pixels, p + c, math.floor(buffer.readu8(pixels, p + c) * WALL_SHADE + 0.5))
			end
		end
		if hovered >= 0 and o == hovered then
			amt = math.max(amt, 0.22)
		end
		if amt > 0 then
			local p = i * 4
			for c = 0, 2 do
				local v = buffer.readu8(pixels, p + c)
				buffer.writeu8(pixels, p + c, math.floor(v + (255 - v) * amt + 0.5))
			end
		end
	end

	local baseApply = applyDelta
	applyDelta = function(buf: buffer)
		local now = os.clock()
		for o = 0, buffer.len(buf) - 5, 5 do
			local i = buffer.readu32(buf, o)
			local to = buffer.readu8(buf, o + 4)
			if i < tileCount and to ~= WATER and to ~= NEUTRAL and flashCount < MAX_FLASH and not flashAt[i] then
				flashAt[i] = now
				flashCount += 1
			end
		end
		baseApply(buf)
	end

	local function markOwner(o: number)
		if o < 0 then
			return
		end
		for i = 0, tileCount - 1 do
			if buffer.readu8(owner, i) == o then
				markDirty(i)
			end
		end
	end

	local function wallRadius(): number
		local g = (CFG.Growths or {}).wall
		return if g and type(g.radius) == "number" then g.radius else 10
	end
	local function refreshWallCover()
		local newCover = buffer.create(tileCount)
		local r = wallRadius()
		for _, g in growthList do
			if g.kind == "wall" and myId and g.owner == myId then
				local cx, cy = g.tile % w, g.tile // w
				for dy = -r, r do
					local y = cy + dy
					if y >= 0 and y < h then
						for dx = -r, r do
							if dx * dx + dy * dy <= r * r then
								buffer.writeu8(newCover, y * w + (cx + dx) % w, 1)
							end
						end
					end
				end
			end
		end
		for i = 0, tileCount - 1 do
			if buffer.readu8(newCover, i) ~= buffer.readu8(wallCover, i) then
				markDirty(i)
			end
		end
		wallCover = newCover
	end
	hookRemote("Growths", function()
		task.defer(refreshWallCover)
	end)
	task.defer(refreshWallCover)

	-- 5. Dashed range circles: around each of your Spore Nets and Hyphal
	-- Nodes, and around the spot under the mouse while placing a wall, net or node.
	local DASHES = 36
	local circles: { { Frame } } = {}
	local function circle(k: number): { Frame }
		local c = circles[k]
		if not c then
			c = {}
			for d = 1, DASHES do
				local f = Instance.new("Frame")
				f.AnchorPoint = Vector2.new(0.5, 0.5)
				f.BorderSizePixel = 0
				f.Active = false
				f.ZIndex = 4
				f.Visible = false
				f.Parent = mapFrame
				c[d] = f
			end
			circles[k] = c
		end
		return c
	end
	local NET_COLOR = Color3.fromRGB(120, 230, 255)
	local NODE_COLOR = Color3.fromRGB(255, 200, 90)
	local function drawCircle(k: number, tile: number, radiusTiles: number, color: Color3)
		local size = imgSize()
		local pxPerTile = size.X / w
		local center = offset + Vector2.new(((tile % w) + 0.5) / w, ((tile // w) + 0.5) / h) * size
		local rpx = radiusTiles * pxPerTile
		local dashLen = 2 * math.pi * rpx / DASHES * 0.55
		for d, f in circle(k) do
			local a = (d - 1) / DASHES * 2 * math.pi
			local p = center + Vector2.new(math.cos(a), math.sin(a)) * rpx
			f.Position = UDim2.fromOffset(math.floor(p.X + 0.5), math.floor(p.Y + 0.5))
			f.Size = UDim2.fromOffset(math.max(2, math.floor(dashLen + 0.5)), 2)
			f.Rotation = math.deg(a) + 90
			f.BackgroundColor3 = color
			f.Visible = rpx >= 6
		end
	end
	local function hideFrom(k: number)
		for j = k, #circles do
			for _, f in circles[j] do
				f.Visible = false
			end
		end
	end
	-- Filled discs: while the mouse is over your own land, every Spore Net's
	-- cover (where it shoots down incoming bombs) is shaded on the map.
	local discs: { Frame } = {}
	local function disc(k: number, tile: number, radiusTiles: number)
		local f = discs[k]
		if not f then
			f = Instance.new("Frame")
			f.Name = "NetCover"
			f.AnchorPoint = Vector2.new(0.5, 0.5)
			f.BorderSizePixel = 0
			f.BackgroundColor3 = NET_COLOR
			f.BackgroundTransparency = 0.84
			f.Active = false
			f.ZIndex = 3
			local c = Instance.new("UICorner")
			c.CornerRadius = UDim.new(0.5, 0)
			c.Parent = f
			f.Parent = mapFrame
			discs[k] = f
		end
		local size = imgSize()
		local center = offset + Vector2.new(((tile % w) + 0.5) / w, ((tile // w) + 0.5) / h) * size
		local d = 2 * radiusTiles * size.X / w
		f.Position = UDim2.fromOffset(center.X, center.Y)
		f.Size = UDim2.fromOffset(d, d)
		f.Visible = true
	end
	RunService.RenderStepped:Connect(function()
		local k = 0
		local netR = ((CFG.Growths or {}).net or {}).radius or 40
		local hoverTile = tileUnderMouse()
		local showCover = myId ~= nil and hoverTile ~= nil and ownerAt(hoverTile) == myId
		local nd = 0
		for _, g in growthList do
			if g.kind == "net" and myId and g.owner == myId then
				k += 1
				drawCircle(k, g.tile, netR, NET_COLOR)
				if showCover then
					nd += 1
					disc(nd, g.tile, netR)
				end
			end
		end
		for j = nd + 1, #discs do
			discs[j].Visible = false
		end
		-- Hyphal Nodes: their link reach shows while placing a node or while
		-- the mouse is over your own land.
		local nodeR = ((CFG.Growths or {}).node or {}).radius or 30
		if showCover or placingKind == "node" then
			for _, g in growthList do
				if g.kind == "node" and myId and g.owner == myId then
					k += 1
					drawCircle(k, g.tile, nodeR, NODE_COLOR)
				end
			end
		end
		if placingKind == "net" or placingKind == "wall" or placingKind == "node" then
			local i = tileUnderMouse()
			if i then
				k += 1
				drawCircle(
					k,
					i,
					if placingKind == "net" then netR elseif placingKind == "node" then nodeR else wallRadius(),
					if placingKind == "node" then NODE_COLOR else ACCENT
				)
			end
		end
		hideFrom(k + 1)
	end)

	-- 6. Buildings under construction: a faded icon with a hammer and a
	-- progress bar that fills until the building is done.
	type Site = { root: Frame, bar: Frame, fill: Frame, tile: number, progress: number, shown: number }
	local sites: { Site } = {}
	local siteRate: { [number]: number } = {} -- tile -> progress per second (estimated)
	local lastSeen: { [number]: { p: number, t: number } } = {}
	local function clearSites()
		for _, st in sites do
			st.root:Destroy()
		end
		table.clear(sites)
	end
	hookRemote("Construction", function(list: any)
		clearSites()
		if type(list) ~= "table" then
			return
		end
		local now = os.clock()
		for _, c in list do
			if type(c) == "table" and type(c.tile) == "number" and type(c.kind) == "string" then
				local root = Instance.new("Frame")
				root.AnchorPoint = Vector2.new(0.5, 0.5)
				root.BackgroundTransparency = 1
				root.Active = false
				root.ZIndex = 3
				root.Parent = overlay
				local shape, stroke = makeShape(c.kind, root, ownerColor(if type(c.owner) == "number" then c.owner else 0))
				shape.BackgroundTransparency = 0.45
				stroke.Transparency = 0.4
				local glyph = shape:FindFirstChild("Glyph") :: ImageLabel?
				if glyph then
					glyph.ImageTransparency = 0.55
				end
				local hammer = (require(Shared:WaitForChild("IconArt")) :: any).glyph(root, "build")
				hammer.AnchorPoint = Vector2.new(1, 0)
				hammer.Position = UDim2.fromScale(1.15, -0.2)
				hammer.Size = UDim2.fromScale(0.6, 0.6)
				hammer.ImageColor3 = GOLD
				hammer.ZIndex = 4
				local bar = Instance.new("Frame")
				bar.AnchorPoint = Vector2.new(0.5, 0)
				bar.Position = UDim2.new(0.5, 0, 1, 2)
				bar.Size = UDim2.new(1, 0, 0, 3)
				bar.BackgroundColor3 = Color3.new(0, 0, 0)
				bar.BackgroundTransparency = 0.3
				bar.BorderSizePixel = 0
				bar.Parent = root
				local fill = Instance.new("Frame")
				fill.BackgroundColor3 = GOLD
				fill.BorderSizePixel = 0
				fill.Size = UDim2.fromScale(0, 1)
				fill.Parent = bar
				local prog = if type(c.progress) == "number" then c.progress else 0
				local seen = lastSeen[c.tile]
				if seen and prog > seen.p and now > seen.t then
					siteRate[c.tile] = (prog - seen.p) / (now - seen.t)
				end
				lastSeen[c.tile] = { p = prog, t = now }
				table.insert(sites, { root = root, bar = bar, fill = fill, tile = c.tile, progress = prog, shown = prog })
			end
		end
	end)
	RunService.RenderStepped:Connect(function(dt: number)
		if #sites == 0 then
			return
		end
		local size = imgSize()
		local cellX = size.X / w
		local px = math.clamp(cellX * 1.3, ICON_MIN, ICON_MAX)
		for _, st in sites do
			-- the bar creeps on between updates at the measured rate
			st.shown = math.min(1, st.shown + (siteRate[st.tile] or 0) * dt)
			local p = offset + Vector2.new(((st.tile % w) + 0.5) / w, ((st.tile // w) + 0.5) / h) * size
			st.root.Position = UDim2.fromOffset(math.floor(p.X + 0.5), math.floor(p.Y + 0.5))
			st.root.Size = UDim2.fromOffset(px, px)
			st.fill.Size = UDim2.fromScale(st.shown, 1)
		end
	end)

	local lastHoverChange = 0
	RunService.RenderStepped:Connect(function()
		-- keep flashing tiles repainting until they settle
		for i in flashAt do
			markDirty(i)
		end
		-- hover glow (at most 4 changes a second: each repaints the colony)
		local now = os.clock()
		if now - lastHoverChange < 0.25 then
			return
		end
		local i = tileUnderMouse()
		local o = if i then buffer.readu8(owner, i) else -1
		if o == WATER or o == NEUTRAL or o == WITHERED then
			o = -1
		end
		if o ~= hovered then
			lastHoverChange = now
			local old = hovered
			hovered = o
			markOwner(old)
			markOwner(o)
		end
	end)
end)()

-- MapBridge: what Extras.client.luau needs from the map (see MapBridge.luau).
;(function()
	local bridge = require(Shared:WaitForChild("MapBridge")) :: any
	bridge.overlay = overlay
	bridge.width, bridge.height = w, h
	bridge.toScreen = function(x: number, y: number): (Vector2, number)
		local size = imgSize()
		return offset + Vector2.new(x / w, y / h) * size, size.X / w
	end
	bridge.tileAt = function(screen: Vector2): number?
		local rel = (screen - offset) / imgSize()
		if rel.X < 0 or rel.X >= 1 or rel.Y < 0 or rel.Y >= 1 then
			return nil
		end
		return math.clamp(math.floor(rel.Y * h), 0, h - 1) * w + math.clamp(math.floor(rel.X * w), 0, w - 1)
	end
	bridge.mouseTile = tileUnderMouse
	bridge.ownerAt = ownerAt
	bridge.myId = function(): number?
		return myId
	end
	bridge.share = function(): number
		return share
	end
	bridge.colorOf = function(id: number): Color3
		local c = colorForId(id)
		return Color3.fromRGB(c[1], c[2], c[3])
	end
	bridge.toast = function(text: string, color: Color3?)
		showToast(text, color or ACCENT)
	end
	bridge.ready = true
end)()

----------------------------------------------------------------------------
-- Layout pass (every frame): keep the bottom and right HUD from overlapping.
-- The dock shrinks to fit the screen width; the weapons panel and the start
-- banner sit above the dock; Roblox's player list is off (the leaderboard
-- replaces it, and its popup covered ours).
;(function()
	pcall(function()
		game:GetService("StarterGui"):SetCoreGuiEnabled(Enum.CoreGuiType.PlayerList, false)
	end)
	local dockScale = dock:FindFirstChildOfClass("UIScale")
	local toastScale = toastHolder:FindFirstChildOfClass("UIScale")
	local weaponPanel = gui:FindFirstChild("Weapons") :: Frame?
	local weaponScale = if weaponPanel then weaponPanel:FindFirstChildOfClass("UIScale") else nil
	RunService.RenderStepped:Connect(function()
		local screen = mapFrame.AbsoluteSize
		if screen.X <= 0 or not dockScale then
			return
		end
		-- 1. Dock: its natural width at the current scale must fit the screen.
		local natural = dock.AbsoluteSize.X / math.max(dockScale.Scale, 0.01)
		local fitScale = math.min(uiScale, (screen.X - 2 * MARGIN) / math.max(natural, 1))
		if math.abs(dockScale.Scale - fitScale) > 0.002 then
			dockScale.Scale = fitScale
			if toastScale then
				toastScale.Scale = fitScale
			end
		end
		local dockTop = dock.AbsolutePosition.Y
		-- 2. Weapons panel: bottom-right, above the dock; shrinks if the
		-- leaderboard leaves too little room.
		if weaponPanel and weaponScale then
			weaponPanel.AnchorPoint = Vector2.new(1, 1)
			weaponPanel.Position = UDim2.new(1, -MARGIN, 0, dockTop - MARGIN)
			local rightBottom = rightCol.AbsolutePosition.Y + rightCol.AbsoluteSize.Y
			local room = dockTop - MARGIN - (rightBottom + MARGIN)
			local h = weaponPanel.AbsoluteSize.Y / math.max(weaponScale.Scale, 0.01)
			local s = math.clamp(room / math.max(h, 1), 0.5, uiScale)
			if math.abs(weaponScale.Scale - s) > 0.002 then
				weaponScale.Scale = s
			end
		end
		-- 3. Start banner: centred above the dock and the toast line.
		startBanner.AnchorPoint = Vector2.new(0.5, 1)
		startBanner.Position = UDim2.new(0.5, 0, 0, dockTop - MARGIN - math.floor(44 * uiScale))
	end)
end)()

----------------------------------------------------------------------------
-- Invasion warning: a yellow border flashes around the screen while anyone
-- is attacking you or a raft is headed for your land (Stats arg 15).
;(function()
	local YELLOW = Color3.fromRGB(255, 214, 40)
	local holder = Instance.new("Frame")
	holder.Name = "InvasionBorder"
	holder.BackgroundTransparency = 1
	holder.Size = UDim2.fromScale(1, 1)
	holder.Active = false
	holder.ZIndex = 50
	holder.Visible = false
	holder.Parent = gui
	-- Four edges, each a solid strip fading toward the screen centre.
	local edges: { Frame } = {}
	type Spec = { pos: UDim2, size: UDim2, rot: number }
	local specs: { Spec } = {
		{ pos = UDim2.fromScale(0, 0), size = UDim2.new(1, 0, 0, 26), rot = 90 }, -- top
		{ pos = UDim2.new(0, 0, 1, -26), size = UDim2.new(1, 0, 0, 26), rot = 270 }, -- bottom
		{ pos = UDim2.fromScale(0, 0), size = UDim2.new(0, 26, 1, 0), rot = 0 }, -- left
		{ pos = UDim2.new(1, -26, 0, 0), size = UDim2.new(0, 26, 1, 0), rot = 180 }, -- right
	}
	for _, sp in specs do
		local f = Instance.new("Frame")
		f.Position = sp.pos
		f.Size = sp.size
		f.BackgroundColor3 = YELLOW
		f.BorderSizePixel = 0
		f.Active = false
		f.ZIndex = 50
		f.Parent = holder
		local g = Instance.new("UIGradient")
		g.Rotation = sp.rot
		g.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0),
			NumberSequenceKeypoint.new(0.35, 0.45),
			NumberSequenceKeypoint.new(1, 1),
		})
		g.Parent = f
		table.insert(edges, f)
	end
	local incoming = 0
	local lastSeen = 0
	StatsEvent.OnClientEvent:Connect(function(...)
		local n = select(15, ...)
		incoming = if type(n) == "number" then n else 0
		if incoming > 0 then
			lastSeen = os.clock()
		end
	end)
	local t = 0
	RunService.RenderStepped:Connect(function(dt)
		-- keep flashing for a moment after the last report, so it doesn't flicker
		local on = os.clock() - lastSeen < 0.6
		holder.Visible = on
		if not on then
			t = 0
			return
		end
		t += dt
		local pulse = 0.5 + 0.5 * math.sin(t * 7)
		for _, f in edges do
			f.BackgroundTransparency = 0.15 + 0.6 * (1 - pulse)
		end
	end)
end)()
