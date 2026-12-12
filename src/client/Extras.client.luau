--!strict
-- Sporefall extras (client): Sporeships, hyphae, incoming-weapon warnings,
-- emotes and quick chat, recall, help for allies, the spawn shield and the
-- team-mode picker. Separate from MapView; it draws into MapView's overlay
-- through MapBridge and talks to the server through the Ships / Shots /
-- Hyphae / Alert / Emote / Mode remotes (see src/server/ExtrasServer.luau).
--
-- Controls: the ACTIONS panel on the left edge. G opens emotes and quick
-- chat. B grows a Sporeship. Click one of your ships, then click water to
-- send it there (Esc or right click lets go of it).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local CFG: any = Config
local bridge = require(Shared:WaitForChild("MapBridge")) :: any
local IconArt = require(Shared:WaitForChild("IconArt")) :: any

local net = ReplicatedStorage:WaitForChild("SporefallNet")
local Action = net:WaitForChild("Action") :: RemoteEvent

local localPlayer = Players.LocalPlayer
local playerGui = localPlayer:WaitForChild("PlayerGui")

while not bridge.ready do
	task.wait(0.1)
end

local WATER = 255

----------------------------------------------------------------------------
-- Theme (same knobs as MapView)

local function rgb(c: any, fallback: Color3): Color3
	if type(c) == "table" and #c >= 3 then
		return Color3.fromRGB(c[1], c[2], c[3])
	end
	return fallback
end
local T = {
	panel = rgb(CFG.UiPanelColor, Color3.fromRGB(6, 10, 32)),
	accent = rgb(CFG.UiAccentColor, Color3.fromRGB(0, 240, 255)),
	text = rgb(CFG.UiTextColor, Color3.fromRGB(220, 250, 255)),
	stroke = rgb(CFG.UiTextStrokeColor, Color3.fromRGB(0, 60, 160)),
	danger = rgb(CFG.UiDangerColor, Color3.fromRGB(255, 70, 130)),
	good = rgb(CFG.UiGoodColor, Color3.fromRGB(80, 255, 130)),
	gold = rgb(CFG.UiGoldColor, Color3.fromRGB(255, 210, 70)),
	muted = rgb(CFG.UiMutedColor, Color3.fromRGB(120, 160, 215)),
	panelT = if type(CFG.UiPanelTransparency) == "number" then CFG.UiPanelTransparency else 0.25,
	font = (function(): Font
		local ok, f = pcall(Font.fromEnum, Enum.Font.Arcade)
		return if ok and f then f else Font.fromEnum(Enum.Font.Code)
	end)(),
}

local function stroke(parent: Instance, color: Color3, thick: number): UIStroke
	local s = Instance.new("UIStroke")
	s.Color = color
	s.Thickness = thick
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = parent
	return s
end

local function corner(parent: Instance, r: number)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, r)
	c.Parent = parent
end

local function label(parent: Instance, text: string, size: number, color: Color3?): TextLabel
	local l = Instance.new("TextLabel")
	l.BackgroundTransparency = 1
	l.FontFace = T.font
	l.TextSize = size
	l.TextColor3 = color or T.text
	l.TextStrokeColor3 = T.stroke
	l.TextStrokeTransparency = 0.4
	l.Text = text
	l.Size = UDim2.new(1, 0, 0, size + 4)
	l.Parent = parent
	return l
end

local function button(parent: Instance, text: string, h: number?): TextButton
	local b = Instance.new("TextButton")
	b.AutoButtonColor = true
	b.BackgroundColor3 = T.panel
	b.BackgroundTransparency = 0.1
	b.FontFace = T.font
	b.TextSize = 13
	b.TextColor3 = T.text
	b.TextWrapped = true
	b.Text = text
	b.Size = UDim2.new(1, 0, 0, h or 30)
	corner(b, 6)
	stroke(b, T.accent, 1.5)
	b.Parent = parent
	return b
end

local function colonyColor(id: number): Color3
	local ok, c = pcall(bridge.colorOf, id)
	return if ok and typeof(c) == "Color3" then c else T.text
end

----------------------------------------------------------------------------
-- State from the server

local S = {
	names = {} :: { [string]: string },
	allies = {} :: { [number]: boolean },
	labels = {} :: { [number]: { x: number, y: number } },
	phase = "waiting",
	hostId = nil :: number?,
	mode = 1,
	difficulty = CFG.BotDefaultDifficulty or 2, -- phase 6: wild colony difficulty (index)
	teams = {} :: { [string]: number },
	shields = {} :: { [string]: number },
	shipCost = 0,
	ships = 0,
	maxShips = 0,
	selectedColony = nil :: number?,
	selectedShip = nil :: number?,
	nutrients = 0,
}

local function nameOf(id: number?): string
	if not id then
		return "?"
	end
	return S.names[tostring(id)] or ("Colony " .. tostring(id))
end

local function hook(name: string, fn: (...any) -> ())
	task.spawn(function()
		local r = net:WaitForChild(name, 60)
		if r and r:IsA("RemoteEvent") then
			(r :: RemoteEvent).OnClientEvent:Connect(fn)
		else
			warn("[Sporefall] remote " .. name .. " not found; extras partly off")
		end
	end)
end

hook("Names", function(map: any)
	if type(map) == "table" then
		S.names = map
	end
end)
hook("Pacts", function(msg: any)
	S.allies = {}
	if type(msg) == "table" and type(msg.allies) == "table" then
		for _, id in msg.allies do
			if type(id) == "number" then
				S.allies[id] = true
			end
		end
	end
end)
hook("Labels", function(list: any)
	S.labels = {}
	if type(list) == "table" then
		for _, l in list do
			if type(l) == "table" and type(l.id) == "number" and type(l.x) == "number" and type(l.y) == "number" then
				S.labels[l.id] = { x = l.x, y = l.y }
			end
		end
	end
end)
hook("Stats", function(_spores: any, _cap: any, _tiles: any, _fly: any, _sp: any, _alive: any, _id: any, nutrients: any)
	if type(nutrients) == "number" then
		S.nutrients = nutrients
	end
end)

----------------------------------------------------------------------------
-- Map drawing: lines, rings, ships, pulses, emote bubbles

local overlay: Frame = bridge.overlay
local W = bridge.width

local layer = Instance.new("Frame")
layer.Name = "Extras"
layer.BackgroundTransparency = 1
layer.Size = UDim2.fromScale(1, 1)
layer.ZIndex = 4
layer.Parent = overlay

-- A pool of thin frames used as line segments.
local Lines: any = { pool = {} :: { Frame }, used = {} :: { Frame } }
function Lines.begin()
	for _, f in Lines.used do
		f.Visible = false
		table.insert(Lines.pool, f)
	end
	table.clear(Lines.used)
end
function Lines.draw(a: Vector2, b: Vector2, thick: number, color: Color3, transparency: number)
	local f: Frame
	local pooled = table.remove(Lines.pool)
	if pooled then
		f = pooled
	else
		f = Instance.new("Frame")
		f.BorderSizePixel = 0
		f.AnchorPoint = Vector2.new(0.5, 0.5)
		f.Active = false
		f.ZIndex = 4
		f.Parent = layer
	end
	local d = b - a
	f.Position = UDim2.fromOffset((a.X + b.X) / 2, (a.Y + b.Y) / 2)
	f.Size = UDim2.fromOffset(d.Magnitude, thick)
	f.Rotation = math.deg(math.atan2(d.Y, d.X))
	f.BackgroundColor3 = color
	f.BackgroundTransparency = transparency
	f.Visible = true
	table.insert(Lines.used, f)
end

-- Tile-coordinate segment from (ax, ay) to (bx, by), the short way round the date line.
local function segment(ax: number, ay: number, bx: number, by: number): (Vector2, Vector2, number)
	local dx = bx - ax
	if dx > W / 2 then
		dx -= W
	elseif dx < -W / 2 then
		dx += W
	end
	local p, cell = bridge.toScreen(ax, ay)
	local q = bridge.toScreen(ax + dx, by)
	return p, q, cell
end

-- Hyphae: links and pulses
local Hy = { links = {} :: { any }, pulses = {} :: { [number]: { x: number, y: number, dx: number, dy: number, owner: number } }, dots = {} :: { [number]: Frame } }
hook("Hyphae", function(msg: any)
	if type(msg) ~= "table" then
		return
	end
	if type(msg.links) == "table" then
		Hy.links = msg.links
	end
	if type(msg.pulses) == "table" then
		local seen = {}
		for _, p in msg.pulses do
			if type(p) == "table" and type(p.id) == "number" then
				seen[p.id] = true
				local e = Hy.pulses[p.id]
				if e then
					if math.abs(p.x - e.dx) > W / 2 then
						e.dx = p.x
					end
					e.x, e.y = p.x, p.y
				else
					Hy.pulses[p.id] = { x = p.x, y = p.y, dx = p.x, dy = p.y, owner = p.owner }
					local f = Instance.new("Frame")
					f.AnchorPoint = Vector2.new(0.5, 0.5)
					f.BackgroundColor3 = T.gold
					f.BorderSizePixel = 0
					f.ZIndex = 5
					corner(f, 99)
					stroke(f, colonyColor(p.owner), 1)
					f.Parent = layer
					Hy.dots[p.id] = f
				end
			end
		end
		for id in Hy.pulses do
			if not seen[id] then
				Hy.pulses[id] = nil
				if Hy.dots[id] then
					Hy.dots[id]:Destroy()
					Hy.dots[id] = nil
				end
			end
		end
	end
end)

-- Shots: tracers that fade out.
local Shots = { list = {} :: { { sx: number, sy: number, tx: number, ty: number, kind: string, t: number } } }
hook("Shots", function(list: any)
	if type(list) ~= "table" then
		return
	end
	local now = os.clock()
	for _, s in list do
		if type(s) == "table" and type(s.sx) == "number" and #Shots.list < 200 then
			table.insert(Shots.list, { sx = s.sx, sy = s.sy, tx = s.tx, ty = s.ty, kind = tostring(s.kind), t = now })
		end
	end
end)

-- Pings (alerts) and target marks: expanding rings.
local Rings = { list = {} :: { { x: number, y: number, color: Color3, t: number, life: number, frame: Frame } } }
function Rings.add(x: number, y: number, color: Color3, life: number)
	local f = Instance.new("Frame")
	f.AnchorPoint = Vector2.new(0.5, 0.5)
	f.BackgroundTransparency = 1
	f.ZIndex = 6
	corner(f, 999)
	stroke(f, color, 3)
	f.Parent = layer
	table.insert(Rings.list, { x = x, y = y, color = color, t = os.clock(), life = life, frame = f })
end

-- Ships
type ShipView = {
	root: TextButton,
	glyph: ImageLabel,
	bar: Frame,
	fill: Frame,
	ring: UIStroke,
	x: number,
	y: number,
	dx: number,
	dy: number,
	owner: number,
	hp: number,
	maxHp: number,
	gen: number,
}
local Ships = { views = {} :: { [number]: ShipView }, gen = 0 }

local function selectShip(id: number?)
	S.selectedShip = id
	for sid, v in Ships.views do
		v.ring.Color = if sid == id then Color3.new(1, 1, 1) else colonyColor(v.owner)
		v.ring.Thickness = if sid == id then 3 else 1.5
	end
	if id then
		bridge.toast("SPORESHIP SELECTED: CLICK WATER TO SEND IT (ESC TO LET GO)", T.accent)
	end
end

local function makeShipView(id: number, owner: number): ShipView
	local root = Instance.new("TextButton")
	root.Name = "Ship"
	root.Text = ""
	root.AutoButtonColor = false
	root.AnchorPoint = Vector2.new(0.5, 0.5)
	root.BackgroundColor3 = T.panel
	root.BackgroundTransparency = 0.15
	root.ZIndex = 7
	root.Active = owner == bridge.myId()
	corner(root, 99)
	local ring = stroke(root, colonyColor(owner), 1.5) -- white and thicker while selected
	local glyph = IconArt.glyph(root, "ship")
	glyph.ImageColor3 = colonyColor(owner)
	glyph.ZIndex = 8
	local bar = Instance.new("Frame")
	bar.AnchorPoint = Vector2.new(0.5, 0)
	bar.Position = UDim2.new(0.5, 0, 1, 2)
	bar.Size = UDim2.new(1.1, 0, 0, 3)
	bar.BackgroundColor3 = Color3.fromRGB(40, 0, 20)
	bar.BorderSizePixel = 0
	bar.ZIndex = 8
	bar.Parent = root
	local fill = Instance.new("Frame")
	fill.Size = UDim2.fromScale(1, 1)
	fill.BackgroundColor3 = T.good
	fill.BorderSizePixel = 0
	fill.ZIndex = 9
	fill.Parent = bar
	root.Parent = layer
	root.MouseButton1Click:Connect(function()
		if owner == bridge.myId() then
			selectShip(if S.selectedShip == id then nil else id)
		end
	end)
	return {
		root = root,
		glyph = glyph,
		bar = bar,
		fill = fill,
		ring = ring,
		x = 0,
		y = 0,
		dx = 0,
		dy = 0,
		owner = owner,
		hp = 1,
		maxHp = 1,
		gen = 0,
	}
end

hook("Ships", function(list: any)
	Ships.gen += 1
	if type(list) == "table" then
		for _, s in list do
			if type(s) == "table" and type(s.id) == "number" and type(s.x) == "number" and type(s.y) == "number" then
				local v = Ships.views[s.id]
				if not v then
					v = makeShipView(s.id, if type(s.owner) == "number" then s.owner else 0)
					v.dx, v.dy = s.x, s.y
					Ships.views[s.id] = v
				end
				local cur = v :: ShipView
				if math.abs(s.x - cur.dx) > W / 2 then
					cur.dx = s.x
				end
				cur.x, cur.y = s.x, s.y
				cur.hp = if type(s.hp) == "number" then s.hp else cur.hp
				cur.maxHp = if type(s.maxHp) == "number" then s.maxHp else cur.maxHp
				cur.gen = Ships.gen
			end
		end
	end
	for id, v in Ships.views do
		if v.gen ~= Ships.gen then
			v.root:Destroy()
			Ships.views[id] = nil
			if S.selectedShip == id then
				S.selectedShip = nil
			end
		end
	end
end)

-- Emote bubbles over colonies
local Bubbles = { list = {} :: { { id: number, frame: TextLabel, t: number } } }
function Bubbles.add(id: number, text: string, color: Color3)
	local l = Instance.new("TextLabel")
	l.AnchorPoint = Vector2.new(0.5, 1)
	l.AutomaticSize = Enum.AutomaticSize.X
	l.Size = UDim2.fromOffset(0, 30)
	l.BackgroundColor3 = T.panel
	l.BackgroundTransparency = 0.1
	l.Font = Enum.Font.GothamBold
	l.TextSize = 20
	l.TextColor3 = T.text
	l.Text = " " .. text .. " "
	l.ZIndex = 9
	corner(l, 10)
	stroke(l, color, 2)
	l.Parent = layer
	-- one bubble per colony at a time
	for k = #Bubbles.list, 1, -1 do
		if Bubbles.list[k].id == id then
			Bubbles.list[k].frame:Destroy()
			table.remove(Bubbles.list, k)
		end
	end
	table.insert(Bubbles.list, { id = id, frame = l, t = os.clock() })
end

local Marks: { [number]: number } = {} -- target colony -> os.clock() the mark ends

RunService.RenderStepped:Connect(function(dt: number)
	Lines.begin()
	local now = os.clock()
	local alpha = 1 - math.exp(-dt * 12)
	-- hyphae links
	for _, l in Hy.links do
		if type(l) == "table" and type(l.a) == "number" and type(l.b) == "number" then
			local p, q, cell = segment(l.a % W + 0.5, l.a // W + 0.5, l.b % W + 0.5, l.b // W + 0.5)
			Lines.draw(p, q, math.clamp(cell * 0.25, 1, 3), colonyColor(l.owner or 0):Lerp(T.gold, 0.35), 0.35)
		end
	end
	-- pulses
	for id, e in Hy.pulses do
		e.dx += (e.x - e.dx) * alpha
		e.dy += (e.y - e.dy) * alpha
		local p, cell = bridge.toScreen(e.dx, e.dy)
		local f = Hy.dots[id]
		if f then
			local px = math.clamp(cell * 0.8, 4, 10)
			f.Position = UDim2.fromOffset(p.X, p.Y)
			f.Size = UDim2.fromOffset(px, px)
		end
	end
	-- shots
	for k = #Shots.list, 1, -1 do
		local s = Shots.list[k]
		local age = now - s.t
		if age > 0.35 then
			table.remove(Shots.list, k)
		else
			local p, q, cell = segment(s.sx, s.sy, s.tx, s.ty)
			local color = if s.kind == "dock" then T.accent else Color3.fromRGB(255, 120, 60)
			Lines.draw(p, q, math.clamp(cell * 0.3, 1.5, 4), color, age / 0.35)
		end
	end
	-- ships
	for _, v in Ships.views do
		v.dx += (v.x - v.dx) * alpha
		v.dy += (v.y - v.dy) * alpha
		local p, cell = bridge.toScreen(v.dx, v.dy)
		local px = math.clamp(cell * 2.2, 12, 30)
		v.root.Position = UDim2.fromOffset(p.X, p.Y)
		v.root.Size = UDim2.fromOffset(px, px)
		local f = math.clamp(v.hp / math.max(1, v.maxHp), 0, 1)
		v.fill.Size = UDim2.fromScale(f, 1)
		v.fill.BackgroundColor3 = if f > 0.6 then T.good elseif f > 0.35 then T.gold else T.danger
	end
	-- rings (alerts, marks)
	for k = #Rings.list, 1, -1 do
		local r = Rings.list[k]
		local age = (now - r.t) / r.life
		if age >= 1 then
			r.frame:Destroy()
			table.remove(Rings.list, k)
		else
			local p, cell = bridge.toScreen(r.x, r.y)
			local size = math.max(24, cell * 6) * (0.4 + (age * 3) % 1)
			r.frame.Position = UDim2.fromOffset(p.X, p.Y)
			r.frame.Size = UDim2.fromOffset(size, size)
			local st = r.frame:FindFirstChildOfClass("UIStroke")
			if st then
				st.Transparency = (age * 3) % 1
			end
		end
	end
	-- target marks: a red crosshair over the colony's label
	for id, untilT in Marks do
		local l = S.labels[id]
		if now > untilT or not l then
			if now > untilT then
				Marks[id] = nil
			end
		else
			local p, cell = bridge.toScreen(l.x, l.y)
			local r = math.max(16, cell * 4)
			Lines.draw(p - Vector2.new(r, 0), p + Vector2.new(r, 0), 2, T.danger, 0.1)
			Lines.draw(p - Vector2.new(0, r), p + Vector2.new(0, r), 2, T.danger, 0.1)
		end
	end
	-- emote bubbles
	for k = #Bubbles.list, 1, -1 do
		local b = Bubbles.list[k]
		local l = S.labels[b.id]
		if now - b.t > 3.5 or not l then
			b.frame:Destroy()
			table.remove(Bubbles.list, k)
		else
			local p = bridge.toScreen(l.x, l.y)
			b.frame.Position = UDim2.fromOffset(p.X, p.Y - 26 - (now - b.t) * 6)
			b.frame.TextTransparency = math.max(0, (now - b.t - 2.8) / 0.7)
		end
	end
end)

----------------------------------------------------------------------------
-- Alerts (incoming weapons, rafts, ships, aid) and emotes / quick chat

hook("Alert", function(a: any)
	if type(a) ~= "table" then
		return
	end
	local color = if a.tone == "good" then T.good else T.danger
	if type(a.text) == "string" and a.text ~= "" then
		bridge.toast(string.upper(a.text), color)
	end
	if type(a.tile) == "number" and a.tile >= 0 then
		Rings.add(a.tile % W + 0.5, a.tile // W + 0.5, color, if a.kind == "bomb" then 5 else 3)
	end
end)

local Feed: any = {}

hook("Emote", function(m: any)
	if type(m) ~= "table" or type(m.from) ~= "number" then
		return
	end
	if type(m.emote) == "number" and CFG.Emotes[m.emote] then
		Bubbles.add(m.from, CFG.Emotes[m.emote], colonyColor(m.from))
	elseif type(m.chat) == "number" and CFG.QuickChat[m.chat] then
		local line = CFG.QuickChat[m.chat]
		if string.find(line, "%s", 1, true) then
			line = string.format(line, nameOf(m.target))
		end
		Bubbles.add(m.from, line, colonyColor(m.from))
		if Feed.holder then
			local l = label(Feed.holder, nameOf(m.from) .. ": " .. line, 13, colonyColor(m.from))
			l.TextXAlignment = Enum.TextXAlignment.Left
			l.TextWrapped = true
			task.delay(8, function()
				l:Destroy()
			end)
		end
		if (CFG.QuickChatTargeted or {})[m.chat] and type(m.target) == "number" then
			Marks[m.target] = os.clock() + (CFG.TargetMarkSeconds or 20)
		end
	end
end)

----------------------------------------------------------------------------
-- ACTIONS panel (left edge)

local gui = Instance.new("ScreenGui")
gui.Name = "SporefallExtrasGui"
gui.ResetOnSpawn = false
gui.IgnoreGuiInset = true
gui.DisplayOrder = 5
gui.Parent = playerGui

local UI = {} :: any

do
	local scale = Instance.new("UIScale")
	local function rescale()
		local cam = workspace.CurrentCamera
		local v = if cam then cam.ViewportSize else Vector2.new(1600, 900)
		local ref = CFG.UiReferenceSize or { 1600, 900 }
		scale.Scale = math.clamp(math.min(v.X / ref[1], v.Y / ref[2]), CFG.UiScaleMin or 0.75, CFG.UiScaleMax or 1.5)
	end
	rescale()
	if workspace.CurrentCamera then
		workspace.CurrentCamera:GetPropertyChangedSignal("ViewportSize"):Connect(rescale)
	end

	-- One scaled holder on the left edge, under the colony panel and its
	-- SYMBIOSIS / FLAG buttons and above the Studio debug panel (the right
	-- side holds the leaderboard, pact requests and weapons). The ACTIONS
	-- panel sits at its left; the chat picker and feed open beside it.
	local holder = Instance.new("Frame")
	holder.Name = "ExtrasHolder"
	holder.BackgroundTransparency = 1
	holder.Position = UDim2.new(0, 12, 0.47, 0)
	holder.Size = UDim2.fromOffset(460, 10)
	holder.Parent = gui
	-- Join MapView's LeftStack (below the colony panel, the SYMBIOSIS / FLAG
	-- buttons and the Symbiosis panel) so nothing on the left overlaps.
	task.spawn(function()
		local mapGui = playerGui:WaitForChild("SporefallGui", 30)
		local stack = mapGui and mapGui:WaitForChild("LeftStack", 30)
		if stack then
			holder.Size = UDim2.fromOffset(460, 0)
			holder.AutomaticSize = Enum.AutomaticSize.Y
			holder.LayoutOrder = 4
			holder.Parent = stack
		end
	end)
	local panel = Instance.new("Frame")
	panel.Name = "Actions"
	panel.Position = UDim2.fromOffset(0, 0)
	panel.Size = UDim2.fromOffset(170, 0)
	panel.AutomaticSize = Enum.AutomaticSize.Y
	panel.BackgroundColor3 = T.panel
	panel.BackgroundTransparency = T.panelT
	corner(panel, 8)
	stroke(panel, T.accent, 1.5)
	scale.Parent = holder
	local pad = Instance.new("UIPadding")
	for _, k in { "PaddingTop", "PaddingBottom", "PaddingLeft", "PaddingRight" } do
		(pad :: any)[k] = UDim.new(0, 8)
	end
	pad.Parent = panel
	local list = Instance.new("UIListLayout")
	list.Padding = UDim.new(0, 6)
	list.SortOrder = Enum.SortOrder.LayoutOrder
	list.Parent = panel
	panel.Parent = holder
	UI.panel = panel

	local title = label(panel, "ACTIONS", 16, T.accent)
	title.LayoutOrder = 1
	UI.team = label(panel, "", 13, T.text)
	UI.team.LayoutOrder = 2
	UI.shield = label(panel, "", 13, T.good)
	UI.shield.LayoutOrder = 3

	UI.ship = button(panel, "SPORESHIP (B)", 40)
	UI.ship.LayoutOrder = 10
	UI.ship.MouseButton1Click:Connect(function()
		Action:FireServer("ship", -1)
	end)
	UI.recall = button(panel, "RECALL ALL ATTACKS")
	UI.recall.LayoutOrder = 11
	UI.recall.MouseButton1Click:Connect(function()
		Action:FireServer("recall", -1)
	end)
	UI.chat = button(panel, "EMOTES / CHAT (G)")
	UI.chat.LayoutOrder = 12

	-- Selected colony: help an ally, or call back the attack on an enemy.
	UI.sel = Instance.new("Frame")
	UI.sel.BackgroundTransparency = 1
	UI.sel.Size = UDim2.new(1, 0, 0, 0)
	UI.sel.AutomaticSize = Enum.AutomaticSize.Y
	UI.sel.LayoutOrder = 20
	local sl = Instance.new("UIListLayout")
	sl.Padding = UDim.new(0, 4)
	sl.SortOrder = Enum.SortOrder.LayoutOrder
	sl.Parent = UI.sel
	UI.sel.Parent = panel
	UI.selName = label(UI.sel, "", 13, T.accent)
	UI.selName.TextWrapped = true
	UI.selName.LayoutOrder = 1
	UI.sendSpores = button(UI.sel, "SEND SPORES")
	UI.sendSpores.LayoutOrder = 2
	UI.sendNutrients = button(UI.sel, "SEND NUTRIENTS")
	UI.sendNutrients.LayoutOrder = 3
	UI.recallOne = button(UI.sel, "RECALL ATTACK")
	UI.recallOne.LayoutOrder = 4
	UI.sendSpores.MouseButton1Click:Connect(function()
		if S.selectedColony then
			Action:FireServer("aid", S.selectedColony, 1, bridge.share())
		end
	end)
	UI.sendNutrients.MouseButton1Click:Connect(function()
		if S.selectedColony then
			Action:FireServer("aid", S.selectedColony, 2, bridge.share())
		end
	end)
	UI.recallOne.MouseButton1Click:Connect(function()
		if S.selectedColony then
			Action:FireServer("recall", S.selectedColony)
		end
	end)

	-- Game mode (host, before the match)
	UI.mode = button(panel, "MODE: FREE FOR ALL")
	UI.mode.LayoutOrder = 30
	UI.mode.MouseButton1Click:Connect(function()
		local modes = CFG.GameModes or { "Free for all" }
		Action:FireServer("mode", S.mode % #modes + 1)
	end)
	-- Phase 6: wild colony difficulty (everyone sees it, the host changes it)
	UI.difficulty = button(panel, "WILD COLONIES: NORMAL")
	UI.difficulty.LayoutOrder = 31
	UI.difficulty.MouseButton1Click:Connect(function()
		local order = CFG.BotDifficultyOrder or { "Normal" }
		if S.hostId == nil or S.hostId == bridge.myId() or RunService:IsStudio() then
			Action:FireServer("difficulty", S.difficulty % #order + 1)
		end
	end)

	-- Quick chat feed
	local feed = Instance.new("Frame")
	feed.Name = "ChatFeed"
	feed.Position = UDim2.fromOffset(180, 0) -- beside the panel (the picker covers it while open)
	feed.Size = UDim2.fromOffset(260, 160)
	feed.BackgroundTransparency = 1
	local fl = Instance.new("UIListLayout")
	fl.VerticalAlignment = Enum.VerticalAlignment.Top
	fl.SortOrder = Enum.SortOrder.LayoutOrder
	fl.Parent = feed
	feed.Parent = holder
	Feed.holder = feed

	-- Emote / chat picker
	local pick = Instance.new("Frame")
	pick.Name = "ChatPicker"
	pick.Position = UDim2.fromOffset(180, 0)
	pick.Size = UDim2.fromOffset(240, 0)
	pick.AutomaticSize = Enum.AutomaticSize.Y
	pick.BackgroundColor3 = T.panel
	pick.BackgroundTransparency = 0.1
	pick.Visible = false
	corner(pick, 8)
	stroke(pick, T.accent, 1.5)
	local pp = Instance.new("UIPadding")
	for _, k in { "PaddingTop", "PaddingBottom", "PaddingLeft", "PaddingRight" } do
		(pp :: any)[k] = UDim.new(0, 8)
	end
	pp.Parent = pick
	local pl = Instance.new("UIListLayout")
	pl.Padding = UDim.new(0, 6)
	pl.SortOrder = Enum.SortOrder.LayoutOrder
	pl.Parent = pick
	pick.Parent = holder
	UI.pick = pick
	label(pick, "EMOTES (OVER YOUR COLONY)", 12, T.muted).LayoutOrder = 1
	local grid = Instance.new("Frame")
	grid.BackgroundTransparency = 1
	grid.Size = UDim2.new(1, 0, 0, 0)
	grid.AutomaticSize = Enum.AutomaticSize.Y
	grid.LayoutOrder = 2
	local gl = Instance.new("UIGridLayout")
	gl.CellSize = UDim2.fromOffset(40, 36)
	gl.CellPadding = UDim2.fromOffset(4, 4)
	gl.Parent = grid
	grid.Parent = pick
	for k, e in CFG.Emotes or {} do
		local b = button(grid, e)
		b.Font = Enum.Font.GothamBold
		b.TextSize = 20
		b.MouseButton1Click:Connect(function()
			Action:FireServer("emote", k, 0)
			pick.Visible = false
		end)
	end
	UI.chatTitle = label(pick, "QUICK CHAT (TO ALLIES)", 12, T.muted)
	UI.chatTitle.LayoutOrder = 3
	for k, line in CFG.QuickChat or {} do
		local targeted = string.find(line, "%s", 1, true) ~= nil
		local b = button(pick, "", 26)
		b.LayoutOrder = 3 + k
		b.TextXAlignment = Enum.TextXAlignment.Left
		local function refresh()
			b.Text = "  " .. if targeted then string.format(line, if S.selectedColony then nameOf(S.selectedColony) else "(click a colony)") else line
		end
		refresh()
		pick:GetPropertyChangedSignal("Visible"):Connect(refresh)
		b.MouseButton1Click:Connect(function()
			if targeted and not S.selectedColony then
				bridge.toast("CLICK A COLONY FIRST, THEN PICK THIS", T.danger)
				return
			end
			Action:FireServer("chat", k, S.selectedColony or 0)
			pick.Visible = false
		end)
	end
	UI.chat.MouseButton1Click:Connect(function()
		pick.Visible = not pick.Visible
	end)
end

local function refreshPanel()
	local me = bridge.myId()
	-- team
	local team = if me then S.teams[tostring(me)] else nil
	if team then
		UI.team.Text = "TEAM: " .. string.upper((CFG.TeamNames or {})[team] or tostring(team))
		UI.team.TextColor3 = rgb((CFG.TeamColors or {})[team], T.text)
		UI.team.Visible = true
	else
		UI.team.Visible = false
	end
	-- shield
	local sh = if me then S.shields[tostring(me)] else nil
	UI.shield.Visible = sh ~= nil and S.phase == "playing"
	UI.shield.Text = string.format("SHIELD UP: %ds", sh or 0)
	-- ships
	local playing = S.phase == "playing"
	UI.ship.Text = string.format("SPORESHIP (B)\n%d NUTRIENTS  %d/%d", S.shipCost, S.ships, S.maxShips)
	local canShip = playing and S.maxShips > S.ships and S.nutrients >= S.shipCost
	UI.ship.TextColor3 = if canShip then T.text else T.muted
	UI.recall.Visible = playing
	-- selected colony
	local sel = S.selectedColony
	local ally = sel ~= nil and S.allies[sel] == true
	UI.sel.Visible = playing and sel ~= nil and sel ~= me
	UI.selName.Text = if sel then string.upper(nameOf(sel)) else ""
	UI.sendSpores.Visible = ally
	UI.sendNutrients.Visible = ally
	UI.recallOne.Visible = not ally
	-- mode (host, before play)
	local before = S.phase == "waiting" or S.phase == "germination"
	local modes = CFG.GameModes or { "Free for all" }
	UI.mode.Visible = before and (S.hostId == nil or S.hostId == me or RunService:IsStudio())
	UI.mode.Text = "MODE: " .. string.upper(modes[S.mode] or "?") .. "\n(HOST: CLICK TO CHANGE)"
	UI.mode.Size = UDim2.new(1, 0, 0, 40)
	local order = CFG.BotDifficultyOrder or { "Normal" }
	local canPick = S.hostId == nil or S.hostId == me or RunService:IsStudio()
	UI.difficulty.Visible = before
	UI.difficulty.Active = canPick
	UI.difficulty.AutoButtonColor = canPick
	UI.difficulty.Text = "WILD COLONIES: "
		.. string.upper(order[S.difficulty] or "?")
		.. (if canPick then "\n(HOST: CLICK TO CHANGE)" else "\n(PICKED BY THE HOST)")
	UI.difficulty.Size = UDim2.new(1, 0, 0, 40)
end

hook("Mode", function(m: any)
	if type(m) ~= "table" then
		return
	end
	S.mode = if type(m.mode) == "number" then m.mode else 1
	S.difficulty = if type(m.difficulty) == "number" then m.difficulty else S.difficulty
	S.teams = if type(m.teams) == "table" then m.teams else {}
	S.shields = if type(m.shields) == "table" then m.shields else {}
	S.shipCost = if type(m.shipCost) == "number" then m.shipCost else 0
	S.ships = if type(m.ships) == "number" then m.ships else 0
	S.maxShips = if type(m.maxShips) == "number" then m.maxShips else 0
	refreshPanel()
end)
hook("Match", function(m: any)
	if type(m) == "table" then
		S.phase = if type(m.phase) == "string" then m.phase else S.phase
		S.hostId = if type(m.hostId) == "number" then m.hostId else nil
		refreshPanel()
	end
end)

localPlayer:GetAttributeChangedSignal("SporefallSelectedAt"):Connect(function()
	local id = localPlayer:GetAttribute("SporefallSelected")
	S.selectedColony = if type(id) == "number" then id else nil
	refreshPanel()
end)

----------------------------------------------------------------------------
-- Input: B grows a ship, G opens chat, ship orders on water clicks

UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
	if input.KeyCode == Enum.KeyCode.Escape then
		if S.selectedShip then
			selectShip(nil)
		end
		UI.pick.Visible = false
		return
	end
	if processed then
		return
	end
	if input.UserInputType == Enum.UserInputType.Keyboard then
		if input.KeyCode == Enum.KeyCode.B then
			Action:FireServer("ship", bridge.mouseTile() or -1)
		elseif input.KeyCode == Enum.KeyCode.G then
			UI.pick.Visible = not UI.pick.Visible
		end
	elseif input.UserInputType == Enum.UserInputType.MouseButton1 and S.selectedShip then
		local i = bridge.mouseTile()
		if i and bridge.ownerAt(i) == WATER then
			Action:FireServer("fleet", i, S.selectedShip)
			Rings.add(i % W + 0.5, i // W + 0.5, T.accent, 1.2)
		end
	elseif input.UserInputType == Enum.UserInputType.MouseButton2 and S.selectedShip then
		selectShip(nil)
	end
end)

task.spawn(function()
	while true do
		task.wait(1)
		refreshPanel()
	end
end)
refreshPanel()
