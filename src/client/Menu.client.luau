--!strict
-- Sporefall main menu (phase 7): Single player with difficulty sliders,
-- Multiplayer matchmaking, parties with friends, and an in-match MENU
-- button. Listens to the Menu remote (state from src/server/MenuServer.luau)
-- and sends ("solo", settings) / ("queue") / ("cancel") / ("invite", userId)
-- / ("accept", leader) / ("decline", leader) / ("leave") / ("kick", userId)
-- / ("menu").

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local Lobby = require(Shared:WaitForChild("Lobby"))
local CFG: any = Config
local L: any = CFG.Lobby or {}

local net = ReplicatedStorage:WaitForChild("SporefallNet")
local MenuRemote = net:WaitForChild("Menu") :: RemoteEvent

local localPlayer = Players.LocalPlayer
local playerGui = localPlayer:WaitForChild("PlayerGui")

----------------------------------------------------------------------------
-- Theme (same knobs as MapView / MatchUI)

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
local SPORE = Color3.fromRGB(190, 120, 255)

local FONT: Font = (function()
	local ok, f = pcall(Font.fromEnum, Enum.Font.Arcade)
	if ok and f then
		return f
	end
	return Font.fromEnum(Enum.Font.Code)
end)()

local FAST = TweenInfo.new(0.12, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
local SMOOTH = TweenInfo.new(0.3, Enum.EasingStyle.Quint, Enum.EasingDirection.Out)

local function corner(f: GuiObject, r: number)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, r)
	c.Parent = f
end
local function stroke(f: GuiObject, color: Color3, t: number): UIStroke
	local s = Instance.new("UIStroke")
	s.Color = color
	s.Thickness = t
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = f
	return s
end
local function pad(f: GuiObject, n: number)
	local p = Instance.new("UIPadding")
	p.PaddingTop = UDim.new(0, n)
	p.PaddingBottom = UDim.new(0, n)
	p.PaddingLeft = UDim.new(0, n)
	p.PaddingRight = UDim.new(0, n)
	p.Parent = f
end
local function list(f: GuiObject, gap: number, horizontal: boolean?): UIListLayout
	local l = Instance.new("UIListLayout")
	l.Padding = UDim.new(0, gap)
	l.SortOrder = Enum.SortOrder.LayoutOrder
	l.FillDirection = if horizontal then Enum.FillDirection.Horizontal else Enum.FillDirection.Vertical
	l.HorizontalAlignment = Enum.HorizontalAlignment.Center
	l.VerticalAlignment = Enum.VerticalAlignment.Center
	l.Parent = f
	return l
end
local function panel(name: string, parent: Instance): Frame
	local f = Instance.new("Frame")
	f.Name = name
	f.BackgroundColor3 = Color3.new(1, 1, 1)
	f.BackgroundTransparency = 0.15
	f.BorderSizePixel = 0
	corner(f, 10)
	local g = Instance.new("UIGradient")
	g.Color = ColorSequence.new(PANEL, Color3.fromRGB(28, 10, 52))
	g.Rotation = 90
	g.Parent = f
	stroke(f, ACCENT, 1.5)
	f.Parent = parent
	return f
end
local function label(parent: Instance, text: string, size: number, color: Color3, h: number?): TextLabel
	local l = Instance.new("TextLabel")
	l.BackgroundTransparency = 1
	l.FontFace = FONT
	l.TextSize = size
	l.TextColor3 = color
	l.TextStrokeColor3 = STROKE
	l.TextStrokeTransparency = 0.4
	l.RichText = true
	l.TextWrapped = true
	l.Text = text
	l.Size = UDim2.new(1, 0, 0, h or (size + 6))
	l.Parent = parent
	return l
end
local function button(parent: Instance, text: string, color: Color3, w: number, h: number, size: number?): TextButton
	local b = Instance.new("TextButton")
	b.BackgroundColor3 = PANEL
	b.BackgroundTransparency = 0.05
	b.BorderSizePixel = 0
	b.AutoButtonColor = true
	b.FontFace = FONT
	b.TextSize = size or 16
	b.TextColor3 = color
	b.Text = text
	b.Size = if w > 0 then UDim2.fromOffset(w, h) else UDim2.new(1, 0, 0, h)
	corner(b, 8)
	local st = stroke(b, color, 1.5)
	local sc = Instance.new("UIScale")
	sc.Parent = b
	b.MouseEnter:Connect(function()
		TweenService:Create(sc, FAST, { Scale = 1.04 }):Play()
		TweenService:Create(st, FAST, { Thickness = 2.5 }):Play()
	end)
	b.MouseLeave:Connect(function()
		TweenService:Create(sc, FAST, { Scale = 1 }):Play()
		TweenService:Create(st, FAST, { Thickness = 1.5 }):Play()
	end)
	b.MouseButton1Down:Connect(function()
		TweenService:Create(sc, TweenInfo.new(0.06), { Scale = 0.94 }):Play()
	end)
	b.MouseButton1Up:Connect(function()
		TweenService:Create(sc, TweenInfo.new(0.2, Enum.EasingStyle.Back, Enum.EasingDirection.Out), { Scale = 1.04 }):Play()
	end)
	b.Parent = parent
	return b
end
local function fmtTime(sec: number): string
	sec = math.max(0, math.floor(sec))
	return string.format("%d:%02d", sec // 60, sec % 60)
end
local function send(op: string, a: any?)
	MenuRemote:FireServer(op, a)
end

----------------------------------------------------------------------------
-- Screen

local gui = Instance.new("ScreenGui")
gui.Name = "SporefallMenuGui"
gui.IgnoreGuiInset = true
gui.ResetOnSpawn = false
gui.DisplayOrder = 40 -- above every HUD
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Enabled = false
gui.Parent = playerGui

local backdrop = Instance.new("Frame")
backdrop.Name = "Backdrop"
backdrop.Size = UDim2.fromScale(1, 1)
backdrop.BackgroundColor3 = Color3.fromRGB(2, 4, 14)
backdrop.BackgroundTransparency = 0.25
backdrop.BorderSizePixel = 0
backdrop.Active = true -- swallow clicks so the map underneath stays still
backdrop.Parent = gui
local bg = Instance.new("UIGradient")
bg.Color = ColorSequence.new(Color3.fromRGB(10, 20, 60), Color3.fromRGB(40, 8, 60))
bg.Rotation = 35
bg.Parent = backdrop

-- Drifting spores in the background (pure decoration).
local motes: { { f: Frame, vx: number, vy: number } } = {}
for k = 1, 28 do
	local m = Instance.new("Frame")
	local s = 3 + (k % 4) * 2
	m.Size = UDim2.fromOffset(s, s)
	m.Position = UDim2.fromScale(((k * 37) % 100) / 100, ((k * 61) % 100) / 100)
	m.BackgroundColor3 = if k % 3 == 0 then SPORE elseif k % 3 == 1 then ACCENT else GOOD
	m.BackgroundTransparency = 0.55
	m.BorderSizePixel = 0
	corner(m, s)
	m.Parent = backdrop
	table.insert(motes, { f = m, vx = ((k % 5) - 2) * 0.004, vy = -0.006 - (k % 4) * 0.003 })
end

local root = Instance.new("Frame")
root.Name = "Root"
root.AnchorPoint = Vector2.new(0.5, 0.5)
root.Position = UDim2.fromScale(0.5, 0.5)
root.Size = UDim2.fromOffset(1000, 620)
root.BackgroundTransparency = 1
root.Parent = backdrop
local rootScale = Instance.new("UIScale")
rootScale.Parent = root
local function rescale()
	local cam = workspace.CurrentCamera
	if cam then
		local v = cam.ViewportSize
		rootScale.Scale = math.clamp(math.min(v.X / 1060, v.Y / 680), 0.55, 1.4)
	end
end
rescale()
if workspace.CurrentCamera then
	workspace.CurrentCamera:GetPropertyChangedSignal("ViewportSize"):Connect(rescale)
end

-- Title
local title = label(root, "SPOREFALL", 72, ACCENT, 80)
title.Position = UDim2.fromOffset(0, 0)
title.TextStrokeTransparency = 0
local titleGrad = Instance.new("UIGradient")
titleGrad.Color = ColorSequence.new({
	ColorSequenceKeypoint.new(0, ACCENT),
	ColorSequenceKeypoint.new(0.5, SPORE),
	ColorSequenceKeypoint.new(1, GOOD),
})
titleGrad.Parent = title
local tagline = label(root, "SPREAD  .  CONSUME  .  SURVIVE", 16, MUTED, 22)
tagline.Position = UDim2.fromOffset(0, 80)
local hint = label(root, "", 13, GOLD, 20)
hint.Position = UDim2.fromOffset(0, 104)

-- Left: the page area (main buttons / single player / multiplayer)
local pageArea = Instance.new("Frame")
pageArea.Name = "Pages"
pageArea.BackgroundTransparency = 1
pageArea.Position = UDim2.fromOffset(0, 140)
pageArea.Size = UDim2.fromOffset(600, 470)
pageArea.ClipsDescendants = true
pageArea.Parent = root

-- Right: the party panel
local partyPanel = panel("Party", root)
partyPanel.Position = UDim2.fromOffset(630, 140)
partyPanel.Size = UDim2.fromOffset(370, 470)
pad(partyPanel, 14)

local pages: { [string]: Frame } = {}
local currentPage = "main"
local function newPage(name: string): Frame
	local f = Instance.new("Frame")
	f.Name = name
	f.BackgroundTransparency = 1
	f.Size = UDim2.fromScale(1, 1)
	f.Visible = name == "main"
	f.Parent = pageArea
	pages[name] = f
	return f
end
local function showPage(name: string)
	if name == currentPage then
		return
	end
	local old = pages[currentPage]
	local new = pages[name]
	currentPage = name
	old.Visible = false
	new.Position = UDim2.fromOffset(40, 0)
	new.Visible = true
	TweenService:Create(new, SMOOTH, { Position = UDim2.fromOffset(0, 0) }):Play()
end

----------------------------------------------------------------------------
-- State

local state: any = { role = "local", open = false, party = {}, invites = {}, others = {}, leader = localPlayer.UserId }
local function isLeader(): boolean
	return state.leader == localPlayer.UserId
end

----------------------------------------------------------------------------
-- Main page

local mainPage = newPage("main")
list(mainPage, 16)
local function bigButton(parent: Instance, text: string, sub: string, color: Color3, order: number): TextButton
	local b = button(parent, "", color, 460, 96)
	b.LayoutOrder = order
	local t = label(b, text, 30, color, 36)
	t.Position = UDim2.fromOffset(0, 16)
	local s = label(b, sub, 13, MUTED, 18)
	s.Position = UDim2.fromOffset(0, 58)
	return b
end
local soloBtn = bigButton(mainPage, "SINGLE PLAYER", "You (and your party) against bots. Pick the difficulty.", ACCENT, 1)
local multiBtn = bigButton(mainPage, "MULTIPLAYER", "Find a match. Bots fill the slots nobody takes.", SPORE, 2)
local mainNote = label(mainPage, "", 12, MUTED, 34)
mainNote.LayoutOrder = 3
mainNote.Size = UDim2.fromOffset(460, 34)

----------------------------------------------------------------------------
-- Single player page: sliders

local soloPage = newPage("solo")
local soloPanel = panel("SoloPanel", soloPage)
soloPanel.Size = UDim2.fromScale(1, 1)
pad(soloPanel, 18)
list(soloPanel, 10)
local soloTitle = label(soloPanel, "SINGLE PLAYER", 24, ACCENT, 30)
soloTitle.LayoutOrder = 0

local defaults = L.SoloDefaults or {}
local values: { [string]: number } = {
	difficulty = defaults.difficulty or CFG.BotDefaultDifficulty or 2,
	wild = defaults.wild or CFG.BotCount or 40,
	rivals = defaults.rivals or 3,
	speed = defaults.speed or 1,
}
local diffNames = CFG.BotDifficultyOrder or { "Easy", "Normal", "Hard", "Brutal" }
local diffColors = { GOOD, ACCENT, GOLD, DANGER }
local speeds = CFG.SpeedOptions or { 1 }
local LABELS = {
	difficulty = { "BOT DIFFICULTY", "How smart and how armed the bots are" },
	wild = { "WILD COLONIES", "Country colonies on the map" },
	rivals = { "RIVAL BOTS", "Extra bots that play like players, spawned anywhere" },
	speed = { "GAME SPEED", "How fast the match runs" },
}
local function valueText(key: string, v: number): (string, Color3)
	if key == "difficulty" then
		return string.upper(diffNames[v] or "?"), diffColors[v] or ACCENT
	elseif key == "speed" then
		return tostring(speeds[v] or 1) .. "x", ACCENT
	end
	return tostring(v), ACCENT
end

local sliderSetters: { [string]: (number) -> () } = {}
for k, spec in Lobby.sliders(Config) do
	local key = spec.key
	local row = Instance.new("Frame")
	row.BackgroundTransparency = 1
	row.Size = UDim2.new(1, 0, 0, 66)
	row.LayoutOrder = k
	row.Parent = soloPanel
	local name = label(row, LABELS[key][1], 16, TEXT, 20)
	name.TextXAlignment = Enum.TextXAlignment.Left
	local desc = label(row, LABELS[key][2], 11, MUTED, 14)
	desc.TextXAlignment = Enum.TextXAlignment.Left
	desc.Position = UDim2.fromOffset(0, 21)
	local valueL = label(row, "", 18, ACCENT, 22)
	valueL.TextXAlignment = Enum.TextXAlignment.Right
	valueL.Size = UDim2.new(0, 160, 0, 22)
	valueL.AnchorPoint = Vector2.new(1, 0)
	valueL.Position = UDim2.new(1, 0, 0, 0)

	local track = Instance.new("TextButton")
	track.Text = ""
	track.AutoButtonColor = false
	track.BackgroundColor3 = Color3.fromRGB(20, 30, 70)
	track.BorderSizePixel = 0
	track.Position = UDim2.fromOffset(8, 44)
	track.Size = UDim2.new(1, -16, 0, 10)
	corner(track, 5)
	stroke(track, STROKE, 1)
	track.Parent = row
	local fill = Instance.new("Frame")
	fill.BackgroundColor3 = ACCENT
	fill.BorderSizePixel = 0
	fill.Size = UDim2.fromScale(0, 1)
	corner(fill, 5)
	fill.Parent = track
	-- tick marks for short ranges
	local steps = math.floor((spec.max - spec.min) / spec.step + 0.5)
	if steps <= 12 then
		for s = 0, steps do
			local t = Instance.new("Frame")
			t.BackgroundColor3 = MUTED
			t.BackgroundTransparency = 0.4
			t.BorderSizePixel = 0
			t.AnchorPoint = Vector2.new(0.5, 0.5)
			t.Position = UDim2.fromScale(if steps > 0 then s / steps else 0, 0.5)
			t.Size = UDim2.fromOffset(2, 14)
			t.Parent = track
		end
	end
	local knob = Instance.new("Frame")
	knob.AnchorPoint = Vector2.new(0.5, 0.5)
	knob.Size = UDim2.fromOffset(22, 22)
	knob.BackgroundColor3 = TEXT
	knob.BorderSizePixel = 0
	knob.ZIndex = 3
	corner(knob, 11)
	local knobStroke = stroke(knob, ACCENT, 2)
	knob.Parent = track

	local function set(v: number, animate: boolean?)
		v = math.clamp(spec.min + math.floor((v - spec.min) / spec.step + 0.5) * spec.step, spec.min, spec.max)
		values[key] = v
		local a = if spec.max > spec.min then (v - spec.min) / (spec.max - spec.min) else 0
		local text, color = valueText(key, v)
		valueL.Text = text
		valueL.TextColor3 = color
		knobStroke.Color = color
		if animate then
			TweenService:Create(knob, FAST, { Position = UDim2.fromScale(a, 0.5) }):Play()
			TweenService:Create(fill, FAST, { Size = UDim2.fromScale(a, 1), BackgroundColor3 = color }):Play()
		else
			knob.Position = UDim2.fromScale(a, 0.5)
			fill.Size = UDim2.fromScale(a, 1)
			fill.BackgroundColor3 = color
		end
	end
	sliderSetters[key] = set
	set(values[key])

	local dragging = false
	local function fromX(x: number)
		local a = math.clamp((x - track.AbsolutePosition.X) / math.max(1, track.AbsoluteSize.X), 0, 1)
		local before = values[key]
		set(spec.min + a * (spec.max - spec.min), true)
		if values[key] ~= before then
			-- a click per notch feels nice; Sound.client listens for this attribute
			gui:SetAttribute("SliderTick", os.clock())
		end
	end
	track.InputBegan:Connect(function(input: InputObject)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = true
			fromX(input.Position.X)
		end
	end)
	UserInputService.InputChanged:Connect(function(input: InputObject)
		if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
			fromX(input.Position.X)
		end
	end)
	UserInputService.InputEnded:Connect(function(input: InputObject)
		if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
			dragging = false
		end
	end)
end

local soloButtons = Instance.new("Frame")
soloButtons.BackgroundTransparency = 1
soloButtons.Size = UDim2.new(1, 0, 0, 50)
soloButtons.LayoutOrder = 20
soloButtons.Parent = soloPanel
list(soloButtons, 14, true)
local soloBack = button(soloButtons, "BACK", MUTED, 140, 44)
local soloStart = button(soloButtons, "START", GOOD, 240, 44, 22)
local soloNote = label(soloPanel, "", 11, MUTED, 16)
soloNote.LayoutOrder = 21

----------------------------------------------------------------------------
-- Multiplayer page: queue

local multiPage = newPage("multi")
local multiPanel = panel("MultiPanel", multiPage)
multiPanel.Size = UDim2.fromScale(1, 1)
pad(multiPanel, 18)
list(multiPanel, 12)
local multiTitle = label(multiPanel, "MULTIPLAYER", 24, SPORE, 30)
multiTitle.LayoutOrder = 0
local multiInfo = label(
	multiPanel,
	string.format(
		"Matches hold %d players. If nobody else turns up within %d seconds, bots take the empty slots so you never wait long.",
		L.Slots or 8,
		L.FillSeconds or 45
	),
	13,
	MUTED,
	40
)
multiInfo.LayoutOrder = 1

-- Searching animation: a ring of dots that pulse.
local searchBox = Instance.new("Frame")
searchBox.BackgroundTransparency = 1
searchBox.Size = UDim2.new(1, 0, 0, 200)
searchBox.LayoutOrder = 2
searchBox.Parent = multiPanel
local ring = Instance.new("Frame")
ring.BackgroundTransparency = 1
ring.AnchorPoint = Vector2.new(0.5, 0.5)
ring.Position = UDim2.fromScale(0.5, 0.42)
ring.Size = UDim2.fromOffset(120, 120)
ring.Parent = searchBox
local dots: { Frame } = {}
for k = 1, 8 do
	local d = Instance.new("Frame")
	d.AnchorPoint = Vector2.new(0.5, 0.5)
	local a = (k - 1) / 8 * math.pi * 2
	d.Position = UDim2.fromScale(0.5 + 0.45 * math.cos(a), 0.5 + 0.45 * math.sin(a))
	d.Size = UDim2.fromOffset(16, 16)
	d.BackgroundColor3 = MUTED
	d.BorderSizePixel = 0
	corner(d, 8)
	d.Parent = ring
	dots[k] = d
end
local foundL = label(ring, "", 26, TEXT, 30)
foundL.AnchorPoint = Vector2.new(0.5, 0.5)
foundL.Position = UDim2.fromScale(0.5, 0.5)
foundL.Size = UDim2.fromOffset(110, 30)
local statusL = label(searchBox, "", 15, TEXT, 20)
statusL.Position = UDim2.new(0, 0, 1, -40)
local fillL = label(searchBox, "", 12, GOLD, 16)
fillL.Position = UDim2.new(0, 0, 1, -18)

local multiButtons = Instance.new("Frame")
multiButtons.BackgroundTransparency = 1
multiButtons.Size = UDim2.new(1, 0, 0, 50)
multiButtons.LayoutOrder = 3
multiButtons.Parent = multiPanel
list(multiButtons, 14, true)
local multiBack = button(multiButtons, "BACK", MUTED, 140, 44)
local findBtn = button(multiButtons, "FIND MATCH", GOOD, 240, 44, 20)
local multiNote = label(multiPanel, "", 11, MUTED, 16)
multiNote.LayoutOrder = 4

----------------------------------------------------------------------------
-- Party panel

local partyTitle = label(partyPanel, "PARTY", 22, GOLD, 26)
partyTitle.TextXAlignment = Enum.TextXAlignment.Left
local partySize = label(partyPanel, "", 12, MUTED, 16)
partySize.TextXAlignment = Enum.TextXAlignment.Right
partySize.Position = UDim2.fromOffset(0, 6)

local membersBox = Instance.new("Frame")
membersBox.BackgroundTransparency = 1
membersBox.Position = UDim2.fromOffset(0, 32)
membersBox.Size = UDim2.new(1, 0, 0, 132)
membersBox.Parent = partyPanel
local membersList = list(membersBox, 4)
membersList.VerticalAlignment = Enum.VerticalAlignment.Top

local leaveBtn = button(partyPanel, "LEAVE PARTY", DANGER, 0, 26, 12)
leaveBtn.Position = UDim2.fromOffset(0, 168)

local invitesTitle = label(partyPanel, "INVITES", 13, GOLD, 16)
invitesTitle.TextXAlignment = Enum.TextXAlignment.Left
invitesTitle.Position = UDim2.fromOffset(0, 202)
local invitesBox = Instance.new("Frame")
invitesBox.BackgroundTransparency = 1
invitesBox.Position = UDim2.fromOffset(0, 220)
invitesBox.Size = UDim2.new(1, 0, 0, 60)
invitesBox.Parent = partyPanel
local invList = list(invitesBox, 4)
invList.VerticalAlignment = Enum.VerticalAlignment.Top

local othersTitle = label(partyPanel, "IN THIS SERVER", 13, ACCENT, 16)
othersTitle.TextXAlignment = Enum.TextXAlignment.Left
othersTitle.Position = UDim2.fromOffset(0, 286)
local othersBox = Instance.new("ScrollingFrame")
othersBox.BackgroundTransparency = 1
othersBox.BorderSizePixel = 0
othersBox.Position = UDim2.fromOffset(0, 304)
othersBox.Size = UDim2.new(1, 0, 0, 100)
othersBox.ScrollBarThickness = 4
othersBox.ScrollBarImageColor3 = ACCENT
othersBox.AutomaticCanvasSize = Enum.AutomaticSize.Y
othersBox.CanvasSize = UDim2.new()
othersBox.Parent = partyPanel
local othersList = list(othersBox, 4)
othersList.VerticalAlignment = Enum.VerticalAlignment.Top

local friendsBtn = button(partyPanel, "INVITE FRIENDS TO THIS SERVER", GOOD, 0, 30, 12)
friendsBtn.AnchorPoint = Vector2.new(0, 1)
friendsBtn.Position = UDim2.new(0, 0, 1, 0)

-- Friend checks are web calls: cache them.
local friendCache: { [number]: boolean } = {}
local function isFriend(userId: number): boolean
	local v = friendCache[userId]
	if v == nil then
		friendCache[userId] = false
		task.spawn(function()
			local ok, res = pcall(function()
				return localPlayer:IsFriendsWithAsync(userId)
			end)
			friendCache[userId] = ok and res == true
		end)
		return false
	end
	return v
end

local function clear(f: Instance)
	for _, c in f:GetChildren() do
		if c:IsA("GuiObject") then
			c:Destroy()
		end
	end
end

local function row(parent: Instance, h: number): Frame
	local r = Instance.new("Frame")
	r.BackgroundColor3 = Color3.fromRGB(14, 20, 50)
	r.BackgroundTransparency = 0.3
	r.BorderSizePixel = 0
	r.Size = UDim2.new(1, -6, 0, h)
	corner(r, 6)
	r.Parent = parent
	return r
end

local function rowText(r: Frame, text: string, color: Color3): TextLabel
	local l = label(r, text, 13, color, r.Size.Y.Offset)
	l.TextXAlignment = Enum.TextXAlignment.Left
	l.Position = UDim2.fromOffset(8, 0)
	l.Size = UDim2.new(1, -90, 1, 0)
	return l
end

local function rowButton(r: Frame, text: string, color: Color3, w: number, offset: number): TextButton
	local b = button(r, text, color, w, r.Size.Y.Offset - 6, 11)
	b.AnchorPoint = Vector2.new(1, 0.5)
	b.Position = UDim2.new(1, -4 - offset, 0.5, 0)
	return b
end

local function drawParty()
	clear(membersBox)
	local members = state.party or {}
	partySize.Text = string.format("%d / %d", #members, state.maxParty or 4)
	for k, m in members do
		local r = row(membersBox, 28)
		r.LayoutOrder = k
		local lead = m.id == state.leader
		local you = m.id == localPlayer.UserId
		rowText(r, (if lead then "<font color=\"#ffd246\">LEADER</font>  " else "") .. m.name .. (if you then "  (you)" else ""), if you then ACCENT else TEXT)
		if isLeader() and not you then
			rowButton(r, "KICK", DANGER, 50, 0).Activated:Connect(function()
				send("kick", m.id)
			end)
		end
	end
	leaveBtn.Visible = #members > 1

	clear(invitesBox)
	local invites = state.invites or {}
	invitesTitle.Visible = #invites > 0
	for k, inv in invites do
		local r = row(invitesBox, 28)
		r.LayoutOrder = k
		rowText(r, inv.name .. " invited you", GOLD)
		rowButton(r, "JOIN", GOOD, 46, 46).Activated:Connect(function()
			send("accept", inv.leader)
		end)
		rowButton(r, "NO", DANGER, 40, 0).Activated:Connect(function()
			send("decline", inv.leader)
		end)
	end

	clear(othersBox)
	local others = table.clone(state.others or {})
	table.sort(others, function(a: any, b: any): boolean
		local fa, fb = isFriend(a.id), isFriend(b.id)
		if fa ~= fb then
			return fa
		end
		return a.name:lower() < b.name:lower()
	end)
	othersTitle.Visible = #others > 0
	for k, o in others do
		local r = row(othersBox, 28)
		r.LayoutOrder = k
		local friend = isFriend(o.id)
		rowText(r, o.name .. (if friend then "  <font color=\"#50ff82\">FRIEND</font>" else ""), TEXT)
		rowButton(r, "INVITE", ACCENT, 60, 0).Activated:Connect(function()
			send("invite", o.id)
		end)
	end
end

----------------------------------------------------------------------------
-- Teleport / busy overlay

local busyFrame = Instance.new("Frame")
busyFrame.BackgroundColor3 = Color3.fromRGB(2, 4, 14)
busyFrame.BackgroundTransparency = 0.1
busyFrame.Size = UDim2.fromScale(1, 1)
busyFrame.Visible = false
busyFrame.ZIndex = 20
busyFrame.Active = true
busyFrame.Parent = gui
local busyL = label(busyFrame, "", 30, ACCENT, 40)
busyL.AnchorPoint = Vector2.new(0.5, 0.5)
busyL.Position = UDim2.fromScale(0.5, 0.5)
busyL.ZIndex = 21

----------------------------------------------------------------------------
-- In-match MENU button (next to SOUND in the HUD's right column)

local menuBtn: TextButton? = nil
local confirmUntil = 0
task.spawn(function()
	local hud = playerGui:WaitForChild("SporefallGui", 60)
	local col = hud and hud:WaitForChild("RightColumn", 60)
	local soundRow = col and col:WaitForChild("SoundRow", 60)
	if not soundRow then
		return
	end
	local b = Instance.new("TextButton")
	b.Name = "MenuButton"
	b.AutoButtonColor = true
	b.FontFace = FONT
	b.TextSize = 12
	b.TextColor3 = TEXT
	b.Text = "MENU"
	b.BackgroundColor3 = PANEL
	b.BackgroundTransparency = 0.15
	b.BorderSizePixel = 0
	b.AnchorPoint = Vector2.new(1, 0)
	b.Position = UDim2.new(1, -92, 0, 2)
	b.Size = UDim2.fromOffset(96, 24)
	corner(b, 6)
	local st = stroke(b, ACCENT, 1.2)
	st.Transparency = 0.3
	b.Parent = soundRow
	b.Activated:Connect(function()
		-- two clicks: leaving a match should never be an accident
		if os.clock() < confirmUntil then
			confirmUntil = 0
			b.Text = "MENU"
			send("menu")
		else
			confirmUntil = os.clock() + 3
			b.Text = if state.role == "local" then "END MATCH?" else "LEAVE?"
			b.TextColor3 = DANGER
			task.delay(3, function()
				if os.clock() >= confirmUntil then
					b.Text = "MENU"
					b.TextColor3 = TEXT
				end
			end)
		end
	end)
	menuBtn = b
end)

----------------------------------------------------------------------------
-- Draw everything from the state

local function hintText(): string
	if state.role == "local" then
		if state.studio then
			return "STUDIO TEST: matches run inside this server (no teleports)"
		end
		return "PRIVATE SERVER: everyone here plays together"
	end
	return ""
end

local function draw()
	local wasOpen = gui.Enabled
	gui.Enabled = state.open == true or state.busy ~= nil
	if gui.Enabled and not wasOpen then
		backdrop.BackgroundTransparency = 1
		TweenService:Create(backdrop, SMOOTH, { BackgroundTransparency = 0.25 }):Play()
		root.Position = UDim2.new(0.5, 0, 0.5, 30)
		TweenService:Create(root, SMOOTH, { Position = UDim2.fromScale(0.5, 0.5) }):Play()
		if not state.queue then
			showPage("main")
		end
	end
	hint.Text = hintText()
	busyFrame.Visible = state.busy ~= nil
	busyL.Text = if state.busy == "teleporting" then "TELEPORTING..." else ""

	local leader = isLeader()
	local partyN = #(state.party or {})
	mainNote.Text = if not leader
		then "Your party leader picks the match. Sit tight!"
		elseif partyN > 1 then string.format("Your party of %d plays together in either mode.", partyN)
		else "Invite friends on the right to play as a party."
	soloStart.Visible = leader
	soloNote.Text = if leader
		then (if state.role == "hub" then "Opens a private server for you" .. (if partyN > 1 then " and your party." else ".") else "Starts right here.")
		else "Only your party leader can start."

	local q = state.queue
	if q then
		if currentPage ~= "multi" then
			showPage("multi")
		end
		findBtn.Text = "CANCEL"
		findBtn.TextColor3 = DANGER
		foundL.Text = string.format("%d/%d", q.found, q.slots)
		statusL.Text = "SEARCHING  " .. fmtTime(q.since)
		fillL.Text = if q.fillIn > 0
			then string.format("Bots fill the empty slots in %s", fmtTime(q.fillIn))
			else "Filling with bots..."
	else
		findBtn.Text = "FIND MATCH"
		findBtn.TextColor3 = GOOD
		foundL.Text = ""
		statusL.Text = if leader then "Ready when you are" else "Waiting for your party leader"
		fillL.Text = ""
	end
	findBtn.Visible = leader
	multiNote.Text = if partyN > 1 then string.format("Your party of %d queues together.", partyN) else ""

	drawParty()

	if menuBtn then
		menuBtn.Visible = state.role ~= "hub"
	end
end

----------------------------------------------------------------------------
-- Wiring

soloBtn.Activated:Connect(function()
	showPage("solo")
end)
multiBtn.Activated:Connect(function()
	showPage("multi")
end)
soloBack.Activated:Connect(function()
	showPage("main")
end)
multiBack.Activated:Connect(function()
	if state.queue then
		send("cancel")
	end
	showPage("main")
end)
soloStart.Activated:Connect(function()
	send("solo", {
		difficulty = values.difficulty,
		wild = values.wild,
		rivals = values.rivals,
		speed = values.speed,
	})
end)
findBtn.Activated:Connect(function()
	send(if state.queue then "cancel" else "queue")
end)
leaveBtn.Activated:Connect(function()
	send("leave")
end)
friendsBtn.Activated:Connect(function()
	local SocialService = game:GetService("SocialService")
	task.spawn(function()
		local ok, can = pcall(function()
			return SocialService:CanSendGameInviteAsync(localPlayer)
		end)
		if ok and can then
			pcall(function()
				SocialService:PromptGameInvite(localPlayer)
			end)
		else
			friendsBtn.Text = "INVITES NOT AVAILABLE HERE"
			task.delay(2.5, function()
				friendsBtn.Text = "INVITE FRIENDS TO THIS SERVER"
			end)
		end
	end)
end)

MenuRemote.OnClientEvent:Connect(function(s: any)
	if type(s) == "table" then
		state = s
		draw()
	end
end)

-- Animation: drifting motes, pulsing search ring, title shimmer.
RunService.RenderStepped:Connect(function(dt: number)
	if not gui.Enabled then
		return
	end
	local t = os.clock()
	titleGrad.Offset = Vector2.new(math.sin(t * 0.6) * 0.3, 0)
	for _, m in motes do
		local p = m.f.Position
		local x, y = p.X.Scale + m.vx * dt, p.Y.Scale + m.vy * dt
		if y < -0.02 then
			y = 1.02
		end
		if x < -0.02 then
			x = 1.02
		elseif x > 1.02 then
			x = -0.02
		end
		m.f.Position = UDim2.fromScale(x, y)
	end
	if state.queue then
		local found = state.queue.found or 0
		local slots = math.max(1, state.queue.slots or 8)
		for k, d in dots do
			local lit = (k - 1) / #dots < found / slots
			local pulse = 0.5 + 0.5 * math.sin(t * 5 - k * 0.8)
			d.BackgroundColor3 = if lit then GOOD else MUTED:Lerp(SPORE, pulse)
			d.Size = UDim2.fromOffset(12 + pulse * 6, 12 + pulse * 6)
		end
		ring.Rotation = (t * 25) % 360
		foundL.Rotation = -ring.Rotation
	else
		ring.Rotation = 0
		foundL.Rotation = 0
		for _, d in dots do
			d.BackgroundColor3 = MUTED
			d.Size = UDim2.fromOffset(14, 14)
		end
	end
end)

-- Party list refresh while open (friend checks finish later).
task.spawn(function()
	while true do
		task.wait(2)
		if gui.Enabled then
			drawParty()
		end
	end
end)
