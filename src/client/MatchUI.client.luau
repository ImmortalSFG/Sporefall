--!strict
-- Sporefall match UI (phase 5): the phase banner (germination countdown,
-- match clock, host), Symbiosis pacts (panel on P, request cards, notices)
-- and the win screen. Separate from MapView so the map script stays small;
-- it only listens to the Match / Pacts / Notice remotes and sends
-- Action("pact", colonyId, op).

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local UserInputService = game:GetService("UserInputService")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local CFG: any = Config

local net = ReplicatedStorage:WaitForChild("SporefallNet")
local Action = net:WaitForChild("Action") :: RemoteEvent
local MatchEvent = net:WaitForChild("Match") :: RemoteEvent
local PactsEvent = net:WaitForChild("Pacts") :: RemoteEvent
local NoticeEvent = net:WaitForChild("Notice") :: RemoteEvent
local StatsEvent = net:WaitForChild("Stats") :: RemoteEvent

local FlagArt = require(Shared:WaitForChild("FlagArt"))
local Flags = FlagArt.Flags
FlagArt.listen()
local MarketplaceService = game:GetService("MarketplaceService")

local localPlayer = Players.LocalPlayer
local playerGui = localPlayer:WaitForChild("PlayerGui")

----------------------------------------------------------------------------
-- Theme (same knobs as MapView)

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
local PANEL_T = if type(CFG.UiPanelTransparency) == "number" then CFG.UiPanelTransparency else 0.25

local FONT: Font = (function()
	local ok, f = pcall(Font.fromEnum, Enum.Font.Arcade)
	if ok and f then
		return f
	end
	return Font.fromEnum(Enum.Font.Code)
end)()

local gui = Instance.new("ScreenGui")
gui.Name = "SporefallMatchGui"
gui.IgnoreGuiInset = true
gui.ResetOnSpawn = false
gui.DisplayOrder = 5 -- above the map HUD
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Parent = playerGui

local REF = if type(CFG.UiReferenceSize) == "table" then CFG.UiReferenceSize else { 1600, 900 }
local UI_MIN = if type(CFG.UiScaleMin) == "number" then CFG.UiScaleMin else 0.75
local UI_MAX = if type(CFG.UiScaleMax) == "number" then CFG.UiScaleMax else 1.5
local scales: { UIScale } = {}
local function scaled(f: GuiObject)
	local s = Instance.new("UIScale")
	s.Parent = f
	table.insert(scales, s)
end
local function rescale()
	local cam = workspace.CurrentCamera
	if not cam then
		return
	end
	local v = cam.ViewportSize
	local k = math.clamp(math.min(v.X / REF[1], v.Y / REF[2]), UI_MIN, UI_MAX)
	for _, s in scales do
		s.Scale = k
	end
end

local function corner(f: GuiObject, r: number)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, r)
	c.Parent = f
end
local function stroke(f: GuiObject, color: Color3, t: number)
	local s = Instance.new("UIStroke")
	s.Color = color
	s.Thickness = t
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = f
	return s
end
local function panel(name: string, parent: Instance): Frame
	local f = Instance.new("Frame")
	f.Name = name
	f.BackgroundColor3 = Color3.new(1, 1, 1)
	f.BackgroundTransparency = PANEL_T
	f.BorderSizePixel = 0
	corner(f, 8)
	local g = Instance.new("UIGradient")
	g.Color = ColorSequence.new(PANEL, Color3.fromRGB(28, 10, 52))
	g.Rotation = 90
	g.Parent = f
	local st = stroke(f, ACCENT, 1.5)
	-- Fade in whenever shown.
	f:GetPropertyChangedSignal("Visible"):Connect(function()
		if f.Visible then
			local info = TweenInfo.new(0.18, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
			local base = f:GetAttribute("BaseT") :: number? or PANEL_T
			f.BackgroundTransparency = 1
			st.Transparency = 1
			TweenService:Create(f, info, { BackgroundTransparency = base }):Play()
			TweenService:Create(st, info, { Transparency = 0 }):Play()
		end
	end)
	f.Parent = parent
	return f
end
local function label(name: string, parent: Instance, size: number, color: Color3): TextLabel
	local l = Instance.new("TextLabel")
	l.Name = name
	l.BackgroundTransparency = 1
	l.FontFace = FONT
	l.TextSize = size
	l.TextColor3 = color
	l.TextStrokeColor3 = STROKE
	l.TextStrokeTransparency = 0.4
	l.RichText = true
	l.Text = ""
	l.Parent = parent
	return l
end
local function button(name: string, parent: Instance, text: string, color: Color3): TextButton
	local b = Instance.new("TextButton")
	b.Name = name
	b.BackgroundColor3 = PANEL
	b.BackgroundTransparency = 0.1
	b.BorderSizePixel = 0
	b.AutoButtonColor = true
	b.FontFace = FONT
	b.TextSize = 13
	b.TextColor3 = color
	b.Text = text
	corner(b, 6)
	local st = stroke(b, color, 1)
	-- Hover: grow a little and thicken the outline; press: quick squash.
	local sc = Instance.new("UIScale")
	sc.Parent = b
	local fast = TweenInfo.new(0.12, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	b.MouseEnter:Connect(function()
		TweenService:Create(sc, fast, { Scale = 1.05 }):Play()
		TweenService:Create(st, fast, { Thickness = 2 }):Play()
	end)
	b.MouseLeave:Connect(function()
		TweenService:Create(sc, fast, { Scale = 1 }):Play()
		TweenService:Create(st, fast, { Thickness = 1 }):Play()
	end)
	b.MouseButton1Down:Connect(function()
		TweenService:Create(sc, TweenInfo.new(0.06), { Scale = 0.93 }):Play()
	end)
	b.MouseButton1Up:Connect(function()
		TweenService:Create(sc, TweenInfo.new(0.2, Enum.EasingStyle.Back, Enum.EasingDirection.Out), { Scale = 1.05 }):Play()
	end)
	b.Parent = parent
	return b
end
local function fmtTime(sec: number): string
	sec = math.max(0, math.floor(sec))
	return string.format("%d:%02d", sec // 60, sec % 60)
end

----------------------------------------------------------------------------
-- State from the server

local myId: number? = nil
local matchState: { [string]: any } = { phase = "waiting", timeLeft = 0 }
local matchStamp = os.clock() -- when matchState arrived (timeLeft counts down from it)
local colonies: { { id: number, name: string, tiles: number } } = {}
local names: { [number]: string } = {}
local allies: { [number]: boolean } = {}
local incoming: { number } = {}
local outgoing: { [number]: boolean } = {}
local parasites: { [number]: number } = {}
local moods: { [number]: number } = {} -- wild colony id -> mood toward you (-100..100)
local growthCounts: { [number]: { [string]: number } } = {} -- colony -> growth kind -> count

local function moodWord(m: number): (string, Color3)
	if m >= (CFG.MoodFriendly or 40) then
		return "FRIENDLY", GOOD
	elseif m >= 15 then
		return "WARM", Color3.fromRGB(160, 240, 150)
	elseif m > -15 then
		return "NEUTRAL", MUTED
	elseif m > -(CFG.MoodHostile or 40) then
		return "WARY", GOLD
	end
	return "HOSTILE", DANGER
end

local function nameOf(id: number): string
	return names[id] or ("Colony " .. id)
end

local function colorOf(id: number): Color3
	if myId and id == myId then
		return rgb(CFG.LocalPlayerColor, ACCENT)
	end
	local list = CFG.PlayerColors
	if type(list) ~= "table" or #list == 0 then
		return TEXT
	end
	return rgb(list[((id - 1) % #list) + 1], TEXT)
end

----------------------------------------------------------------------------
-- Phase banner, top-centre under the title / hint

-- Top-centre stack: phase banner, Parasite warning, colony info, notices.
local topStack = Instance.new("Frame")
topStack.Name = "TopStack"
topStack.BackgroundTransparency = 1
topStack.AnchorPoint = Vector2.new(0.5, 0)
topStack.Position = UDim2.new(0.5, 0, 0, 68)
topStack.Size = UDim2.fromOffset(560, 0)
topStack.AutomaticSize = Enum.AutomaticSize.Y
topStack.Parent = gui
scaled(topStack)
do
	local l = Instance.new("UIListLayout")
	l.Padding = UDim.new(0, 6)
	l.HorizontalAlignment = Enum.HorizontalAlignment.Center
	l.SortOrder = Enum.SortOrder.LayoutOrder
	l.Parent = topStack
end

local banner = panel("PhaseBanner", topStack)
banner.Size = UDim2.fromOffset(460, 30)
banner.LayoutOrder = 1
local bannerText = label("Text", banner, 15, TEXT)
bannerText.Size = UDim2.fromScale(1, 1)

local parasiteTag = panel("ParasiteTag", topStack)
parasiteTag.Size = UDim2.fromOffset(460, 24)
parasiteTag.Visible = false
parasiteTag.LayoutOrder = 2
;(parasiteTag:FindFirstChildOfClass("UIStroke") :: UIStroke).Color = DANGER
local parasiteText = label("Text", parasiteTag, 13, DANGER)
parasiteText.Size = UDim2.fromScale(1, 1)

-- Map picker, under the banner before a match (and on the win screen, for
-- the next one): the host steps through Config.Maps; everyone sees the pick.
do
	local maps: { any } = if type(CFG.Maps) == "table" and #CFG.Maps > 0 then CFG.Maps else { { name = "World" } }
	local box = panel("MapPicker", topStack)
	box.Size = UDim2.fromOffset(460, 34)
	box.LayoutOrder = 2
	box.Visible = false
	local prev = button("Prev", box, "<", ACCENT)
	prev.Size = UDim2.fromOffset(34, 26)
	prev.Position = UDim2.fromOffset(6, 4)
	local nxt = button("Next", box, ">", ACCENT)
	nxt.Size = UDim2.fromOffset(34, 26)
	nxt.AnchorPoint = Vector2.new(1, 0)
	nxt.Position = UDim2.new(1, -6, 0, 4)
	local text = label("Text", box, 14, TEXT)
	text.Size = UDim2.new(1, -90, 1, 0)
	text.Position = UDim2.fromOffset(45, 0)
	local function current(): number
		local m = matchState.nextMap or matchState.map
		return if type(m) == "number" and maps[m] then m else 1
	end
	local function step(d: number)
		local k = (current() - 1 + d) % #maps + 1
		Action:FireServer("map", k)
	end
	prev.Activated:Connect(function()
		step(-1)
	end)
	nxt.Activated:Connect(function()
		step(1)
	end)
	local acc = 0
	RunService.RenderStepped:Connect(function(dt: number)
		acc += dt
		if acc < 0.2 then
			return
		end
		acc = 0
		local ph = matchState.phase
		local show = #maps > 1 and (ph == "waiting" or ph == "germination" or ph == "ended")
		box.Visible = show
		if not show then
			return
		end
		local isHost = myId ~= nil and matchState.hostId == myId
		local studio = RunService:IsStudio()
		prev.Visible = isHost or studio
		nxt.Visible = isHost or studio
		local k = current()
		local playing = if type(matchState.map) == "number" and maps[matchState.map] then maps[matchState.map].name else maps[1].name
		local pick = string.upper(maps[k].name)
		text.Text = if ph == "ended" and matchState.nextMap and matchState.nextMap ~= matchState.map
			then string.format('NEXT MAP  <font color="#%s">%s</font>', GOLD:ToHex(), pick)
			elseif isHost or studio then string.format('MAP  <font color="#%s">%s</font>  <font color="#%s">(HOST PICKS)</font>', GOLD:ToHex(), pick, MUTED:ToHex())
			else string.format('MAP  <font color="#%s">%s</font>', GOLD:ToHex(), string.upper(playing))
	end)
end

local function updateBanner()
	local ph = matchState.phase
	local left = math.max(0, (matchState.timeLeft or 0) - (os.clock() - matchStamp))
	local host = matchState.hostName
	local hostBit = if host and matchState.hostOnlySpeed
		then string.format('  <font color="#%s">HOST %s</font>', MUTED:ToHex(), string.upper(host))
		else ""
	if ph == "germination" then
		bannerText.Text = string.format(
			'<font color="#%s">GERMINATION %s</font>  PICK YOUR SPOT%s',
			GOLD:ToHex(),
			fmtTime(math.ceil(left)),
			hostBit
		)
	elseif ph == "playing" then
		local elapsed = (matchState.elapsed or 0) + (os.clock() - matchStamp)
		bannerText.Text = string.format(
			'<font color="#%s">MATCH %d</font>  %s%s',
			ACCENT:ToHex(),
			matchState.match or 1,
			fmtTime(elapsed),
			hostBit
		)
	elseif ph == "ended" then
		bannerText.Text = string.format("NEXT MATCH IN %d", math.ceil(left))
	else
		bannerText.Text = "WAITING FOR PLAYERS"
	end
	local mine = myId and parasites[myId]
	if mine then
		parasiteTag.Visible = true
		parasiteText.Text = string.format("YOU ARE A PARASITE  %s  (YOUR LAND IS CHEAPER TO TAKE)", fmtTime(mine))
	else
		parasiteTag.Visible = false
	end
end

----------------------------------------------------------------------------
-- Notices, under the banner

local noticeHolder = Instance.new("Frame")
noticeHolder.Name = "Notices"
noticeHolder.BackgroundTransparency = 1
noticeHolder.Size = UDim2.fromOffset(460, 0)
noticeHolder.AutomaticSize = Enum.AutomaticSize.Y
noticeHolder.LayoutOrder = 10
noticeHolder.Parent = topStack
do
	local l = Instance.new("UIListLayout")
	l.Padding = UDim.new(0, 6)
	l.HorizontalAlignment = Enum.HorizontalAlignment.Center
	l.SortOrder = Enum.SortOrder.LayoutOrder
	l.Parent = noticeHolder
end
local noticeOrder = 0

local function showNotice(text: string, kind: string?)
	local color = if kind == "good" then GOOD elseif kind == "bad" then DANGER else ACCENT
	local f = panel("Notice", noticeHolder)
	f.Size = UDim2.fromOffset(460, 26)
	;(f:FindFirstChildOfClass("UIStroke") :: UIStroke).Color = color
	noticeOrder += 1
	f.LayoutOrder = noticeOrder
	local l = label("Text", f, 13, color)
	l.Size = UDim2.fromScale(1, 1)
	l.RichText = false
	l.Text = string.upper(text)
	-- Pop in, then fade out.
	local sc = Instance.new("UIScale")
	sc.Scale = 0.6
	sc.Parent = f
	TweenService:Create(sc, TweenInfo.new(0.25, Enum.EasingStyle.Back, Enum.EasingDirection.Out), { Scale = 1 }):Play()
	task.delay(3.6, function()
		local out = TweenInfo.new(0.4)
		TweenService:Create(f, out, { BackgroundTransparency = 1 }):Play()
		TweenService:Create(l, out, { TextTransparency = 1, TextStrokeTransparency = 1 }):Play()
		local st = f:FindFirstChildOfClass("UIStroke")
		if st then
			TweenService:Create(st, out, { Transparency = 1 }):Play()
		end
		task.wait(0.4)
		f:Destroy()
	end)
end

NoticeEvent.OnClientEvent:Connect(function(text: any, kind: any)
	if type(text) == "string" then
		showNotice(text, if type(kind) == "string" then kind else nil)
	end
end)

----------------------------------------------------------------------------
-- Incoming Symbiosis requests: a card each with Accept / Decline

-- Top centre, under the banner / colony info: at most two cards side by
-- side, plus a "+N MORE" note (all of them are in the Symbiosis panel, P).
local requestHolder = Instance.new("Frame")
requestHolder.Name = "Requests"
requestHolder.BackgroundTransparency = 1
requestHolder.Size = UDim2.fromOffset(560, 0)
requestHolder.AutomaticSize = Enum.AutomaticSize.Y
requestHolder.LayoutOrder = 5
requestHolder.Parent = topStack
do
	local l = Instance.new("UIListLayout")
	l.FillDirection = Enum.FillDirection.Horizontal
	l.HorizontalAlignment = Enum.HorizontalAlignment.Center
	l.VerticalAlignment = Enum.VerticalAlignment.Center
	l.Padding = UDim.new(0, 6)
	l.SortOrder = Enum.SortOrder.LayoutOrder
	l.Parent = requestHolder
end
local MAX_REQUEST_CARDS = 2

local function sendPact(id: number, op: number)
	Action:FireServer("pact", id, op)
end

local function rebuildRequests()
	for _, c in requestHolder:GetChildren() do
		if c:IsA("GuiObject") then
			c:Destroy()
		end
	end
	if #incoming > MAX_REQUEST_CARDS then
		local more = label("More", requestHolder, 12, ACCENT)
		more.Size = UDim2.fromOffset(40, 62)
		more.TextWrapped = true
		more.LayoutOrder = 99
		more.Text = string.format("+%d\n(P)", #incoming - MAX_REQUEST_CARDS)
	end
	for k, from in incoming do
		if k > MAX_REQUEST_CARDS then
			break
		end
		local card = panel("Request", requestHolder)
		card.Size = UDim2.fromOffset(250, 62)
		card.LayoutOrder = k
		local t = label("Text", card, 13, TEXT)
		t.Position = UDim2.fromOffset(10, 6)
		t.Size = UDim2.new(1, -20, 0, 20)
		t.TextXAlignment = Enum.TextXAlignment.Left
		t.TextTruncate = Enum.TextTruncate.AtEnd
		t.Text = string.format('<font color="#%s">%s</font> ASKS FOR SYMBIOSIS', colorOf(from):ToHex(), string.upper(nameOf(from)))
		local yes = button("Accept", card, "ACCEPT", GOOD)
		yes.Position = UDim2.fromOffset(10, 30)
		yes.Size = UDim2.fromOffset(110, 24)
		yes.Activated:Connect(function()
			sendPact(from, 1)
		end)
		local no = button("Decline", card, "DECLINE", DANGER)
		no.Position = UDim2.fromOffset(130, 30)
		no.Size = UDim2.fromOffset(110, 24)
		no.Activated:Connect(function()
			sendPact(from, 2)
		end)
	end
end

----------------------------------------------------------------------------
-- Symbiosis panel (P or the button): every colony with its size and a pact button

-- Left buttons, just under the map HUD's colony panel: SYMBIOSIS and FLAG.
local leftBar = Instance.new("Frame")
leftBar.Name = "LeftButtons"
leftBar.BackgroundTransparency = 1
leftBar.Position = UDim2.fromOffset(12, 300)
leftBar.Size = UDim2.fromOffset(330, 28)
leftBar.Parent = gui
scaled(leftBar)
local toggle = button("SymbiosisToggle", leftBar, "SYMBIOSIS [P]", ACCENT)
toggle.Size = UDim2.fromOffset(160, 28)
local flagToggle = button("FlagToggle", leftBar, "FLAG [F]", GOLD)
flagToggle.Position = UDim2.fromOffset(168, 0)
flagToggle.Size = UDim2.fromOffset(110, 28)

local pactPanel = panel("SymbiosisPanel", gui)
pactPanel.Position = UDim2.fromOffset(12, 340)
pactPanel.Size = UDim2.fromOffset(360, 420)
pactPanel.Visible = false
pactPanel.Active = true
scaled(pactPanel)

local pTitle = label("Title", pactPanel, 16, ACCENT)
pTitle.Position = UDim2.fromOffset(12, 8)
pTitle.Size = UDim2.new(1, -24, 0, 20)
pTitle.TextXAlignment = Enum.TextXAlignment.Left
pTitle.Text = "SYMBIOSIS"
local pHelp = label("Help", pactPanel, 11, MUTED)
pHelp.Position = UDim2.fromOffset(12, 28)
pHelp.Size = UDim2.new(1, -24, 0, 28)
pHelp.TextXAlignment = Enum.TextXAlignment.Left
pHelp.TextWrapped = true
pHelp.Text = "ALLIES CANNOT ATTACK EACH OTHER. BETRAY AN ALLY FROM ITS RIGHT-CLICK MENU: YOU BECOME A PARASITE AND YOUR LAND GETS CHEAPER TO TAKE."

local search = Instance.new("TextBox")
search.Name = "Search"
search.Position = UDim2.fromOffset(12, 60)
search.Size = UDim2.new(1, -24, 0, 24)
search.BackgroundColor3 = Color3.new(0, 0, 0)
search.BackgroundTransparency = 0.4
search.BorderSizePixel = 0
search.FontFace = FONT
search.TextSize = 13
search.TextColor3 = TEXT
search.PlaceholderText = "SEARCH COLONIES"
search.PlaceholderColor3 = MUTED
search.Text = ""
search.ClearTextOnFocus = false
search.TextXAlignment = Enum.TextXAlignment.Left
corner(search, 6)
search.Parent = pactPanel

local list = Instance.new("ScrollingFrame")
list.Name = "List"
list.Position = UDim2.fromOffset(12, 92)
list.Size = UDim2.new(1, -24, 1, -104)
list.BackgroundTransparency = 1
list.BorderSizePixel = 0
list.ScrollBarThickness = 4
list.ScrollBarImageColor3 = ACCENT
list.AutomaticCanvasSize = Enum.AutomaticSize.Y
list.CanvasSize = UDim2.new()
list.Parent = pactPanel
do
	local l = Instance.new("UIListLayout")
	l.Padding = UDim.new(0, 4)
	l.SortOrder = Enum.SortOrder.LayoutOrder
	l.Parent = list
end

local MAX_ROWS = 40
local rows: { { frame: Frame, name: TextLabel, tiles: TextLabel, btn: TextButton, id: number } } = {}
for k = 1, MAX_ROWS do
	local f = Instance.new("Frame")
	f.Name = "Row" .. k
	f.BackgroundTransparency = 1
	f.Size = UDim2.new(1, -6, 0, 26)
	f.LayoutOrder = k
	f.Visible = false
	f.Parent = list
	local fl = FlagArt.new(f)
	fl.Size = UDim2.fromOffset(20, 15)
	fl.Position = UDim2.fromOffset(0, 5)
	local n = label("Name", f, 13, TEXT)
	n.Position = UDim2.fromOffset(26, 0)
	n.Size = UDim2.new(1, -196, 1, 0)
	n.TextXAlignment = Enum.TextXAlignment.Left
	n.TextTruncate = Enum.TextTruncate.AtEnd
	local t = label("Tiles", f, 12, MUTED)
	t.Position = UDim2.new(1, -166, 0, 0)
	t.Size = UDim2.fromOffset(60, 26)
	t.TextXAlignment = Enum.TextXAlignment.Right
	local b = button("Pact", f, "", ACCENT)
	b.Position = UDim2.new(1, -96, 0, 2)
	b.Size = UDim2.fromOffset(96, 22)
	b.TextSize = 11
	local row = { frame = f, name = n, tiles = t, btn = b, id = 0 }
	b.Activated:Connect(function()
		local id = row.id
		if id <= 0 or matchState.phase ~= "playing" then
			return
		end
		if not allies[id] and not outgoing[id] then
			sendPact(id, 1)
		end
	end)
	rows[k] = row
end

local incomingSet: { [number]: boolean } = {}

local function rebuildPanel()
	if not pactPanel.Visible then
		return
	end
	local q = string.lower(search.Text)
	local shown = {}
	for _, c in colonies do
		if c.id ~= myId and (q == "" or string.find(string.lower(c.name), q, 1, true)) then
			table.insert(shown, c)
		end
	end
	-- Allies, then requests to you, then everyone by size.
	local function rank(c): number
		if allies[c.id] then
			return 0
		elseif incomingSet[c.id] then
			return 1
		end
		return 2
	end
	table.sort(shown, function(a, b)
		local ra, rb = rank(a), rank(b)
		if ra ~= rb then
			return ra < rb
		end
		if a.tiles ~= b.tiles then
			return a.tiles > b.tiles
		end
		return a.id < b.id
	end)
	local playing = matchState.phase == "playing"
	for k, row in rows do
		local c = shown[k]
		if not c then
			row.frame.Visible = false
			row.id = 0
		else
			row.frame.Visible = true
			row.id = c.id
			FlagArt.apply(row.frame:FindFirstChild("Flag") :: ImageLabel, FlagArt.codeFor(c.id))
			local tag = if parasites[c.id] then string.format(' <font color="#%s">PARASITE</font>', DANGER:ToHex()) else ""
			if moods[c.id] or (c :: any).bot then
				local word, col = moodWord(moods[c.id] or 0)
				tag ..= string.format(' <font color="#%s" size="10">%s</font>', col:ToHex(), word)
			end
			row.name.Text = string.format('<font color="#%s">%s</font>%s', colorOf(c.id):ToHex(), string.upper(c.name), tag)
			row.tiles.Text = tostring(c.tiles)
			local btn = row.btn
			local stroke0 = btn:FindFirstChildOfClass("UIStroke") :: UIStroke
			local color
			if allies[c.id] then
				btn.Text, color = "ALLIED", GOOD
			elseif incomingSet[c.id] then
				btn.Text, color = "ACCEPT", GOOD
			elseif outgoing[c.id] then
				btn.Text, color = "ASKED...", MUTED
			else
				btn.Text, color = "ASK PACT", ACCENT
			end
			btn.TextColor3 = color
			stroke0.Color = color
			btn.Active = playing
			btn.AutoButtonColor = playing
			btn.TextTransparency = if playing then 0 else 0.5
		end
	end
end

local function setPanel(on: boolean)
	pactPanel.Visible = on
	rebuildPanel()
end
toggle.Activated:Connect(function()
	setPanel(not pactPanel.Visible)
end)
search:GetPropertyChangedSignal("Text"):Connect(rebuildPanel)
UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
	if processed or UserInputService:GetFocusedTextBox() then
		return
	end
	if input.KeyCode == Enum.KeyCode.P then
		setPanel(not pactPanel.Visible)
	end
end)

----------------------------------------------------------------------------
-- Win screen

local winScreen = Instance.new("Frame")
winScreen.Name = "WinScreen"
winScreen.Size = UDim2.fromScale(1, 1)
winScreen.BackgroundColor3 = Color3.new(0, 0, 0)
winScreen.BackgroundTransparency = 0.35
winScreen.BorderSizePixel = 0
winScreen.Active = true -- swallow clicks so nobody plays on behind it
winScreen.Visible = false
winScreen.ZIndex = 50
winScreen.Parent = gui

local winBox = panel("Box", winScreen)
winBox.AnchorPoint = Vector2.new(0.5, 0.5)
winBox.Position = UDim2.fromScale(0.5, 0.5)
winBox.Size = UDim2.fromOffset(520, 470)
winBox.ZIndex = 51
scaled(winBox)

local winTitle = label("Title", winBox, 30, GOLD)
winTitle.Position = UDim2.fromOffset(0, 18)
winTitle.Size = UDim2.new(1, 0, 0, 36)
winTitle.ZIndex = 52
local winReason = label("Reason", winBox, 14, MUTED)
winReason.Position = UDim2.fromOffset(0, 58)
winReason.Size = UDim2.new(1, 0, 0, 20)
winReason.ZIndex = 52
local winTable = label("Standings", winBox, 14, TEXT)
winTable.Position = UDim2.fromOffset(30, 92)
winTable.Size = UDim2.new(1, -60, 1, -140)
winTable.TextXAlignment = Enum.TextXAlignment.Left
winTable.TextYAlignment = Enum.TextYAlignment.Top
winTable.TextStrokeTransparency = 1
winTable.ZIndex = 52
local winNext = label("Next", winBox, 14, ACCENT)
winNext.AnchorPoint = Vector2.new(0, 1)
winNext.Position = UDim2.new(0, 0, 1, -14)
winNext.Size = UDim2.new(1, 0, 0, 20)
winNext.ZIndex = 52

local REASONS = {
	land = "COVERED %d%% OF THE WORLD",
	last = "LAST COLONY STANDING",
	alliance = "THE LAST COLONIES ARE ALL IN SYMBIOSIS",
	wiped = "EVERY PLAYER COLONY WAS WIPED OUT",
	time = "BIGGEST COLONY WHEN TIME RAN OUT",
	team = "THEIR TEAM COVERED %d%% OF THE WORLD",
}

local function showResult(res: any)
	if type(res) ~= "table" then
		winScreen.Visible = false
		return
	end
	local winners: { number } = if type(res.winners) == "table" then res.winners else { res.winner }
	local iWon = myId ~= nil and table.find(winners, myId) ~= nil
	if iWon then
		winTitle.Text = if #winners > 1 then "YOUR ALLIANCE WINS!" else "YOUR COLONY WINS!"
		winTitle.TextColor3 = GOOD
	else
		winTitle.Text = string.upper(tostring(res.winnerName or "?")) .. " WINS"
		winTitle.TextColor3 = GOLD
	end
	local fmt = REASONS[res.reason] or ""
	winReason.Text = string.format(fmt, math.floor((CFG.WinLandShare or 0.8) * 100 + 0.5))
	local lines = {}
	local standings = if type(res.standings) == "table" then res.standings else {}
	for k, st in standings do
		if k > 16 then
			break
		end
		local color = colorOf(st.id)
		local you = st.id == myId
		local line = string.format(
			'%s<font color="#%s">%2d. %s</font>  <font color="#%s">%d tiles%s</font>%s',
			if you then "<b>" else "",
			color:ToHex(),
			st.place or k,
			string.upper(tostring(st.name)),
			MUTED:ToHex(),
			st.tiles or 0,
			if st.alive then "" else ", wiped out",
			if you then "  &lt; YOU</b>" else ""
		)
		table.insert(lines, line)
	end
	winTable.Text = table.concat(lines, "\n")
	winScreen.Visible = true
end

----------------------------------------------------------------------------
-- Remotes

MatchEvent.OnClientEvent:Connect(function(msg: any)
	if type(msg) ~= "table" then
		return
	end
	matchState = msg
	matchStamp = os.clock()
	if type(msg.colonies) == "table" then
		colonies = msg.colonies
		for _, c in colonies do
			names[c.id] = c.name
		end
	end
	if msg.phase == "ended" then
		showResult(msg.result)
	else
		winScreen.Visible = false
	end
	if msg.phase ~= "playing" then
		incoming = {}
		incomingSet = {}
		rebuildRequests()
	end
	updateBanner()
	rebuildPanel()
end)

PactsEvent.OnClientEvent:Connect(function(msg: any)
	if type(msg) ~= "table" then
		return
	end
	allies = {}
	for _, id in msg.allies or {} do
		allies[id] = true
	end
	outgoing = {}
	for _, id in msg.outgoing or {} do
		outgoing[id] = true
	end
	incoming = {}
	incomingSet = {}
	for _, id in msg.incoming or {} do
		table.insert(incoming, id)
		incomingSet[id] = true
	end
	moods = {}
	for k, v in msg.moods or {} do
		local id = tonumber(k)
		if id and type(v) == "number" then
			moods[id] = v
		end
	end
	do
		local ids = {}
		for id in allies do
			table.insert(ids, tostring(id))
		end
		localPlayer:SetAttribute("SporefallAllies", table.concat(ids, ","))
	end
	parasites = {}
	for k, v in msg.parasites or {} do
		local id = tonumber(k)
		if id and type(v) == "number" then
			parasites[id] = v
		end
	end
	rebuildRequests()
	rebuildPanel()
end)

StatsEvent.OnClientEvent:Connect(function(_s: any, _c: any, _t: any, _f: any, _sp: any, _a: any, id: any)
	if type(id) == "number" then
		myId = id
	end
end)

local namesRemote = net:FindFirstChild("Names")
if namesRemote and namesRemote:IsA("RemoteEvent") then
	namesRemote.OnClientEvent:Connect(function(map: any)
		if type(map) ~= "table" then
			return
		end
		names = {}
		for k, v in map do
			local id = tonumber(k)
			if id and type(v) == "string" then
				names[id] = v
			end
		end
	end)
end

----------------------------------------------------------------------------
-- Left buttons follow the bottom of the map HUD's colony panel.

-- They live in the map HUD's LeftStack (one column on the left edge, below
-- the colony panel), so they can never overlap it; the Symbiosis panel's
-- height shrinks so the whole column stays above the bottom dock. Pact
-- requests move into the HUD too, between the leaderboard and the weapons.

local hud: ScreenGui? = nil
local function placeLeft()
	if not hud then
		local g = playerGui:FindFirstChild("SporefallGui")
		local stack = g and g:FindFirstChild("LeftStack")
		if not (g and stack) then
			return
		end
		hud = g :: ScreenGui
		-- Each panel keeps its own UIScale; the stack itself is not scaled.
		leftBar.LayoutOrder = 2
		leftBar.Size = UDim2.fromOffset(320, 28)
		leftBar.Parent = stack
		pactPanel.LayoutOrder = 3
		pactPanel.Size = UDim2.fromOffset(320, 420)
		pactPanel.Parent = stack
	end
	local g = hud :: ScreenGui
	local k = if #scales > 0 then scales[1].Scale else 1
	-- Symbiosis panel height: what is left above the dock after the rest of the column.
	local dock = g:FindFirstChild("Dock") :: GuiObject?
	local stack = g:FindFirstChild("LeftStack") :: GuiObject?
	local limit = if dock then dock.AbsolutePosition.Y - 12 else (g.AbsoluteSize.Y - 12)
	if pactPanel.Visible and stack then
		local others = 0
		for _, c in stack:GetChildren() do
			if c:IsA("GuiObject") and c.Visible and c ~= pactPanel then
				others += c.AbsoluteSize.Y + 8
			end
		end
		local room = (limit - stack.AbsolutePosition.Y - others - 8) / k
		pactPanel.Size = UDim2.fromOffset(320, math.clamp(room, 160, 420))
	end
end

----------------------------------------------------------------------------
-- Colony info (top centre): click any colony on the map. Name and flag,
-- land share, spores, nutrients, buildings, mood toward you, pact buttons.

local infoPanel = panel("ColonyInfo", topStack)
infoPanel.Size = UDim2.fromOffset(560, 0)
infoPanel.AutomaticSize = Enum.AutomaticSize.Y
infoPanel.LayoutOrder = 3
infoPanel.Visible = false
infoPanel.Active = true
do
	local pad = Instance.new("UIPadding")
	pad.PaddingLeft = UDim.new(0, 12)
	pad.PaddingRight = UDim.new(0, 12)
	pad.PaddingTop = UDim.new(0, 8)
	pad.PaddingBottom = UDim.new(0, 8)
	pad.Parent = infoPanel
	local l = Instance.new("UIListLayout")
	l.Padding = UDim.new(0, 4)
	l.SortOrder = Enum.SortOrder.LayoutOrder
	l.Parent = infoPanel
end
local infoHead = Instance.new("Frame")
infoHead.BackgroundTransparency = 1
infoHead.Size = UDim2.new(1, 0, 0, 26)
infoHead.LayoutOrder = 1
infoHead.Parent = infoPanel
local infoFlag = FlagArt.new(infoHead)
infoFlag.Size = UDim2.fromOffset(32, 24)
infoFlag.Position = UDim2.fromOffset(0, 1)
local infoName = label("Name", infoHead, 20, TEXT)
infoName.Position = UDim2.fromOffset(40, 0)
infoName.Size = UDim2.new(1, -80, 1, 0)
infoName.TextXAlignment = Enum.TextXAlignment.Left
infoName.TextTruncate = Enum.TextTruncate.AtEnd
local infoClose = button("Close", infoHead, "X", MUTED)
infoClose.AnchorPoint = Vector2.new(1, 0)
infoClose.Position = UDim2.new(1, 0, 0, 1)
infoClose.Size = UDim2.fromOffset(24, 24)
local function infoLine(name: string, order: number): TextLabel
	local l = label(name, infoPanel, 13, TEXT)
	l.Size = UDim2.new(1, 0, 0, 18)
	l.TextXAlignment = Enum.TextXAlignment.Left
	l.LayoutOrder = order
	return l
end
local infoStats = infoLine("Stats", 2)
local infoMood = infoLine("Mood", 3)
local infoBuild = infoLine("Buildings", 4)
local infoButtons = Instance.new("Frame")
infoButtons.BackgroundTransparency = 1
infoButtons.Size = UDim2.new(1, 0, 0, 26)
infoButtons.LayoutOrder = 5
infoButtons.Parent = infoPanel
local infoPact = button("Pact", infoButtons, "ASK PACT", ACCENT)
infoPact.Size = UDim2.fromOffset(150, 24)
local infoDecline = button("Decline", infoButtons, "DECLINE", DANGER)
infoDecline.Position = UDim2.fromOffset(158, 0)
infoDecline.Size = UDim2.fromOffset(110, 24)

local selected = -1
infoClose.Activated:Connect(function()
	selected = -1
	infoPanel.Visible = false
end)

local GROWTH_SHORT: { [string]: string } = { fruiting = "FRUITING", wall = "WALL", dock = "DOCK", pit = "PIT", net = "NET" }

local function fmtK(n: number): string
	if n >= 1e6 then
		return string.format("%.1fM", n / 1e6)
	elseif n >= 1e3 then
		return string.format("%.1fK", n / 1e3)
	end
	return tostring(math.floor(n))
end

local function refreshInfo()
	if selected < 0 then
		infoPanel.Visible = false
		return
	end
	local c: any = nil
	for _, e in colonies do
		if e.id == selected then
			c = e
			break
		end
	end
	if not c then
		infoPanel.Visible = false -- gone (wiped out or left)
		return
	end
	infoPanel.Visible = true
	local me = myId ~= nil and selected == myId
	FlagArt.apply(infoFlag, FlagArt.codeFor(selected))
	local tag = if me then "YOU"
		elseif allies[selected] then "ALLY"
		elseif c.bot then "WILD " .. string.upper(tostring(c.personality or "COLONY"))
		else "PLAYER"
	infoName.Text = string.format(
		'<font color="#%s">%s</font>  <font size="13" color="#%s">%s</font>%s',
		colorOf(selected):ToHex(),
		string.upper(tostring(c.name)),
		(if allies[selected] then GOOD else MUTED):ToHex(),
		tag,
		if parasites[selected] then string.format('  <font size="13" color="#%s">PARASITE</font>', DANGER:ToHex()) else ""
	)
	local land = matchState.landTiles or 1
	infoStats.Text = string.format(
		'LAND <font color="#%s">%.2f%%</font>   SPORES <font color="#%s">%s</font>   NUTRIENTS <font color="#%s">%s</font>   TILES %s',
		ACCENT:ToHex(),
		(c.tiles or 0) / math.max(1, land) * 100,
		ACCENT:ToHex(),
		fmtK(c.spores or 0),
		GOLD:ToHex(),
		fmtK(c.nutrients or 0),
		fmtK(c.tiles or 0)
	)
	if c.bot and not me then
		local m = moods[selected] or 0
		local word, col = moodWord(m)
		infoMood.Text = string.format(
			'MOOD TOWARD YOU <font color="#%s">%s (%+d)</font>  <font color="#%s" size="11">attacking it angers it, pacts and peace warm it up</font>',
			col:ToHex(),
			word,
			math.floor(m + 0.5),
			MUTED:ToHex()
		)
		infoMood.Visible = true
	else
		infoMood.Visible = false
	end
	local counts = growthCounts[selected]
	local parts = {}
	for _, kind in (CFG.GrowthOrder or {}) do
		local n = counts and counts[kind] or 0
		if n > 0 then
			table.insert(parts, string.format("%s %d", GROWTH_SHORT[kind] or string.upper(kind), n))
		end
	end
	infoBuild.Text = "BUILDINGS  " .. (if #parts > 0 then table.concat(parts, "   ") else "NONE")
	-- Pact buttons (not on yourself)
	local playing = matchState.phase == "playing"
	infoButtons.Visible = not me and playing
	local text, col
	if allies[selected] then
		text, col = "ALLIED", GOOD
	elseif incomingSet[selected] then
		text, col = "ACCEPT PACT", GOOD
	elseif outgoing[selected] then
		text, col = "PACT ASKED...", MUTED
	else
		text, col = "ASK FOR PACT", ACCENT
	end
	infoPact.Text = text
	infoPact.TextColor3 = col
	;(infoPact:FindFirstChildOfClass("UIStroke") :: UIStroke).Color = col
	infoDecline.Visible = incomingSet[selected] == true
end

infoPact.Activated:Connect(function()
	if selected < 0 or matchState.phase ~= "playing" then
		return
	end
	if not allies[selected] and not outgoing[selected] then
		sendPact(selected, 1)
	end
end)
infoDecline.Activated:Connect(function()
	if selected >= 0 then
		sendPact(selected, 2)
	end
end)

local function onSelect()
	local id = localPlayer:GetAttribute("SporefallSelected")
	if type(id) == "number" then
		selected = id
		refreshInfo()
	end
end
localPlayer:GetAttributeChangedSignal("SporefallSelectedAt"):Connect(onSelect)

-- Buildings per colony, from the Growths remote ({ {tile, kind, level, owner} }).
local growthsRemote = net:FindFirstChild("Growths")
if growthsRemote and growthsRemote:IsA("RemoteEvent") then
	growthsRemote.OnClientEvent:Connect(function(list: any)
		if type(list) ~= "table" then
			return
		end
		growthCounts = {}
		for _, g in list do
			if type(g) == "table" and type(g.owner) == "number" and type(g.kind) == "string" then
				local t = growthCounts[g.owner] or {}
				growthCounts[g.owner] = t
				t[g.kind] = (t[g.kind] or 0) + 1
			end
		end
	end)
end

----------------------------------------------------------------------------
-- Flag picker (F or the FLAG button). Free Sporefall flags for everyone;
-- country flags with the World Flags pass (cosmetic only).

local flagPanel = panel("FlagPicker", gui)
flagPanel.AnchorPoint = Vector2.new(0.5, 0.5)
flagPanel.Position = UDim2.fromScale(0.5, 0.5)
flagPanel.Size = UDim2.fromOffset(560, 460)
flagPanel.Visible = false
flagPanel.Active = true
flagPanel.ZIndex = 40
scaled(flagPanel)
local fTitle = label("Title", flagPanel, 18, GOLD)
fTitle.Position = UDim2.fromOffset(14, 8)
fTitle.Size = UDim2.new(1, -60, 0, 24)
fTitle.TextXAlignment = Enum.TextXAlignment.Left
fTitle.Text = "CHOOSE YOUR FLAG"
local fClose = button("Close", flagPanel, "X", MUTED)
fClose.AnchorPoint = Vector2.new(1, 0)
fClose.Position = UDim2.new(1, -10, 0, 8)
fClose.Size = UDim2.fromOffset(24, 24)
local fPass = button("Pass", flagPanel, "", GOLD)
fPass.Position = UDim2.fromOffset(14, 38)
fPass.Size = UDim2.new(1, -28, 0, 28)
local fSearch = search:Clone()
fSearch.Text = ""
fSearch.PlaceholderText = "SEARCH FLAGS"
fSearch.Position = UDim2.fromOffset(14, 74)
fSearch.Size = UDim2.new(1, -28, 0, 24)
fSearch.Parent = flagPanel
local fGrid = Instance.new("ScrollingFrame")
fGrid.Position = UDim2.fromOffset(14, 106)
fGrid.Size = UDim2.new(1, -28, 1, -118)
fGrid.BackgroundTransparency = 1
fGrid.BorderSizePixel = 0
fGrid.ScrollBarThickness = 4
fGrid.ScrollBarImageColor3 = GOLD
fGrid.AutomaticCanvasSize = Enum.AutomaticSize.Y
fGrid.CanvasSize = UDim2.new()
fGrid.Parent = flagPanel
do
	local g = Instance.new("UIGridLayout")
	g.CellSize = UDim2.fromOffset(122, 40)
	g.CellPadding = UDim2.fromOffset(6, 6)
	g.SortOrder = Enum.SortOrder.LayoutOrder
	g.Parent = fGrid
end

local function hasPass(): boolean
	return localPlayer:GetAttribute("SporefallFlagPass") == true
end
local function passId(): number
	return if type(CFG.FlagPassId) == "number" then CFG.FlagPassId else 0
end

local flagCells: { { code: string, frame: TextButton, lock: TextLabel } } = {}
local function buildFlagGrid()
	if #flagCells > 0 then
		return
	end
	for k, code in Flags.Order do
		local b = Instance.new("TextButton")
		b.Name = "Flag_" .. code
		b.LayoutOrder = k
		b.Text = ""
		b.AutoButtonColor = true
		b.BackgroundColor3 = PANEL
		b.BackgroundTransparency = 0.2
		b.BorderSizePixel = 0
		corner(b, 6)
		local st = stroke(b, MUTED, 1)
		st.Transparency = 0.5
		local img = FlagArt.new(b)
		img.Size = UDim2.fromOffset(32, 24)
		img.Position = UDim2.fromOffset(6, 8)
		FlagArt.apply(img, code)
		local n = label("Name", b, 11, TEXT)
		n.RichText = false
		n.Position = UDim2.fromOffset(44, 2)
		n.Size = UDim2.new(1, -48, 1, -4)
		n.TextXAlignment = Enum.TextXAlignment.Left
		n.TextWrapped = true
		n.TextStrokeTransparency = 1
		n.Text = string.upper(Flags.Names[code] or code)
		local lock = label("Lock", b, 10, GOLD)
		lock.RichText = false
		lock.AnchorPoint = Vector2.new(1, 1)
		lock.Position = UDim2.new(1, -4, 1, -2)
		lock.Size = UDim2.fromOffset(40, 12)
		lock.TextXAlignment = Enum.TextXAlignment.Right
		lock.Text = "PASS"
		b.Parent = fGrid
		b.Activated:Connect(function()
			if Flags.isFree(code) or hasPass() then
				Action:FireServer("flag", k, 0)
			elseif passId() > 0 then
				MarketplaceService:PromptGamePassPurchase(localPlayer, passId())
			else
				showNotice("The World Flags pass is not set up yet", "bad")
			end
		end)
		table.insert(flagCells, { code = code, frame = b, lock = lock })
	end
end

local function refreshFlagGrid()
	local q = string.lower(fSearch.Text)
	local owned = hasPass()
	local mine = if myId then FlagArt.codeFor(myId) else nil
	for _, c in flagCells do
		local nm = string.lower(Flags.Names[c.code] or c.code)
		c.frame.Visible = q == "" or string.find(nm, q, 1, true) ~= nil
		c.lock.Visible = not owned and not Flags.isFree(c.code)
		local st = c.frame:FindFirstChildOfClass("UIStroke") :: UIStroke
		st.Color = if c.code == mine then GOLD else MUTED
		st.Transparency = if c.code == mine then 0 else 0.5
		st.Thickness = if c.code == mine then 2 else 1
	end
	fPass.Text = if owned
		then "WORLD FLAGS PASS: OWNED - EVERY FLAG UNLOCKED"
		else "WORLD FLAGS PASS: UNLOCK EVERY COUNTRY FLAG (COSMETIC ONLY)"
end
fPass.Activated:Connect(function()
	if hasPass() then
		return
	end
	if passId() > 0 then
		MarketplaceService:PromptGamePassPurchase(localPlayer, passId())
	else
		showNotice("The World Flags pass is not set up yet", "bad")
	end
end)

local function setFlagPanel(on: boolean)
	if on then
		buildFlagGrid()
		refreshFlagGrid()
	end
	flagPanel.Visible = on
end
flagToggle.Activated:Connect(function()
	setFlagPanel(not flagPanel.Visible)
end)
fClose.Activated:Connect(function()
	setFlagPanel(false)
end)
fSearch:GetPropertyChangedSignal("Text"):Connect(refreshFlagGrid)
FlagArt.Changed:Connect(function()
	if flagPanel.Visible then
		refreshFlagGrid()
	end
end)
localPlayer:GetAttributeChangedSignal("SporefallFlagPass"):Connect(function()
	if flagPanel.Visible then
		refreshFlagGrid()
	end
end)
UserInputService.InputBegan:Connect(function(input: InputObject, processed: boolean)
	if processed or UserInputService:GetFocusedTextBox() then
		return
	end
	if input.KeyCode == Enum.KeyCode.F then
		setFlagPanel(not flagPanel.Visible)
	end
end)

-- Parasite timers count down between updates; the banner clock ticks.
local acc = 0
RunService.RenderStepped:Connect(function(dt: number)
	acc += dt
	if acc < 0.25 then
		return
	end
	for id, left in parasites do
		parasites[id] = math.max(0, left - acc)
		if parasites[id] <= 0 then
			parasites[id] = nil
		end
	end
	acc = 0
	updateBanner()
	placeLeft()
	refreshInfo()
	if winScreen.Visible then
		local left = math.max(0, (matchState.timeLeft or 0) - (os.clock() - matchStamp))
		winNext.Text = string.format("NEXT MATCH IN %d", math.ceil(left))
	end
end)

----------------------------------------------------------------------------
-- Right-click action menu (radial): MapView sets SporefallRadial* attributes
-- on a right click (not a drag) over a colony. Left click attacks; pacts,
-- accepting and betrayal live here. Betrayal needs a second click to confirm.

do
	local radial = Instance.new("Frame")
	radial.Name = "Radial"
	radial.BackgroundTransparency = 1
	radial.AnchorPoint = Vector2.new(0.5, 0.5)
	radial.Size = UDim2.fromOffset(240, 240)
	radial.Visible = false
	radial.ZIndex = 20
	radial.Parent = gui
	local pop = Instance.new("UIScale")
	pop.Parent = radial
	local uiScale = Instance.new("UIScale") -- the screen scale, applied on open
	uiScale.Parent = radial
	local ring = Instance.new("Frame")
	ring.Name = "Ring"
	ring.AnchorPoint = Vector2.new(0.5, 0.5)
	ring.Position = UDim2.fromScale(0.5, 0.5)
	ring.Size = UDim2.fromOffset(176, 176)
	ring.BackgroundColor3 = PANEL
	ring.BackgroundTransparency = 0.45
	ring.ZIndex = 20
	ring.Parent = radial
	corner(ring, 88)
	local ringStroke = stroke(ring, ACCENT, 2)
	ringStroke.Transparency = 0.3
	local center = label("Name", radial, 12, TEXT)
	center.AnchorPoint = Vector2.new(0.5, 0.5)
	center.Position = UDim2.fromScale(0.5, 0.5)
	center.Size = UDim2.fromOffset(84, 40)
	center.TextWrapped = true
	center.ZIndex = 22

	local target = -1
	local openedAt = 0
	local function close()
		if radial.Visible then
			TweenService:Create(pop, TweenInfo.new(0.1), { Scale = 0.4 }):Play()
			task.delay(0.1, function()
				if os.clock() - openedAt > 0.1 then
					radial.Visible = false
				end
			end)
		end
	end

	type Option = { text: string, color: Color3, run: (b: TextButton) -> boolean? }
	local function options(t: number): { Option }
		local list: { Option } = {}
		if t ~= 0 then table.insert(list, {
			text = "INFO",
			color = ACCENT,
			run = function()
				localPlayer:SetAttribute("SporefallSelected", t)
				localPlayer:SetAttribute("SporefallSelectedAt", os.clock())
				return true
			end,
		}) end
		if myId == nil or t == myId then
			return list
		end
		local playing = matchState.phase == "playing"
		-- Naval invasion: always offered on a rival colony (the map finds its
		-- nearest coast), and on coastal wilderness.
		if not allies[t] and (t ~= 0 or localPlayer:GetAttribute("SporefallRadialCoastal") == true) then
			table.insert(list, {
				text = "NAVAL\nINVASION",
				color = ACCENT,
				run = function()
					if not playing then
						return false
					end
					localPlayer:SetAttribute("SporefallNavalTile", localPlayer:GetAttribute("SporefallRadialTile"))
					localPlayer:SetAttribute("SporefallNavalAt", os.clock())
					return true
				end,
			})
		end
		if t == 0 then
			table.insert(list, { text = "CLOSE", color = MUTED, run = function()
				return true
			end })
			return list
		end
		if allies[t] then
			table.insert(list, {
				text = "BETRAY",
				color = DANGER,
				run = function(b: TextButton)
					if not playing then
						return false
					end
					if b:GetAttribute("Armed") then
						sendPact(t, 3)
						return true
					end
					b:SetAttribute("Armed", true)
					b.Text = "SURE?\nCLICK AGAIN"
					return false
				end,
			})
		elseif incomingSet[t] then
			table.insert(list, {
				text = "ACCEPT\nPACT",
				color = GOOD,
				run = function()
					sendPact(t, 1)
					return true
				end,
			})
			table.insert(list, {
				text = "DECLINE",
				color = GOLD,
				run = function()
					sendPact(t, 2)
					return true
				end,
			})
		elseif outgoing[t] then
			table.insert(list, { text = "PACT\nASKED", color = MUTED, run = function()
				return false
			end })
		else
			table.insert(list, {
				text = "ASK\nPACT",
				color = GOOD,
				run = function()
					if playing then
						sendPact(t, 1)
					end
					return true
				end,
			})
		end
		-- Extras: help allies, call back attacks, mark a target for allies.
		local share = function(): number
			local ok, v = pcall(function()
				return (require(Shared:WaitForChild("MapBridge")) :: any).share()
			end)
			return if ok and type(v) == "number" then v else (CFG.DefaultSend or 0.25)
		end
		if playing and allies[t] then
			table.insert(list, { text = "SEND\nSPORES", color = GOOD, run = function()
				Action:FireServer("aid", t, 1, share())
				return true
			end })
			table.insert(list, { text = "SEND\nNUTRIENTS", color = GOLD, run = function()
				Action:FireServer("aid", t, 2, share())
				return true
			end })
		elseif playing then
			table.insert(list, { text = "RECALL\nATTACK", color = GOLD, run = function()
				Action:FireServer("recall", t)
				return true
			end })
			table.insert(list, { text = "MARK\nTARGET", color = DANGER, run = function()
				Action:FireServer("chat", 2, t) -- "Attack X!" to your allies
				return true
			end })
		end
		table.insert(list, {
			text = "CLOSE",
			color = MUTED,
			run = function()
				return true
			end,
		})
		return list
	end

	local function open()
		local t = localPlayer:GetAttribute("SporefallRadial")
		local x = localPlayer:GetAttribute("SporefallRadialX")
		local y = localPlayer:GetAttribute("SporefallRadialY")
		if type(t) ~= "number" or type(x) ~= "number" or type(y) ~= "number" then
			return
		end
		target = t
		openedAt = os.clock()
		for _, c in radial:GetChildren() do
			if c:IsA("TextButton") then
				c:Destroy()
			end
		end
		uiScale.Scale = if #scales > 0 then scales[1].Scale else 1
		radial.Position = UDim2.fromOffset(x, y)
		center.Text = if t == 0
			then string.format('<font color="#%s">WILDERNESS</font>', MUTED:ToHex())
			else string.format('<font color="#%s">%s</font>', colorOf(t):ToHex(), string.upper(nameOf(t)))
		local list = options(t)
		local n = #list
		for k, opt in list do
			local ang = math.rad(-90 + (k - 1) * 360 / n)
			local b = button("Option", radial, opt.text, opt.color)
			b.AnchorPoint = Vector2.new(0.5, 0.5)
			b.Size = UDim2.fromOffset(64, 64)
			b.Position = UDim2.new(0.5, 0, 0.5, 0)
			b.TextSize = 11
			b.TextWrapped = true
			b.ZIndex = 23
			corner(b, 32)
			b.BackgroundTransparency = 0.05
			-- Fly out from the centre.
			TweenService:Create(b, TweenInfo.new(0.22, Enum.EasingStyle.Back, Enum.EasingDirection.Out), {
				Position = UDim2.new(0.5, math.cos(ang) * 80, 0.5, math.sin(ang) * 80),
			}):Play()
			b.Activated:Connect(function()
				if opt.run(b) then
					close()
				end
			end)
		end
		pop.Scale = 0.4
		radial.Visible = true
		TweenService:Create(pop, TweenInfo.new(0.2, Enum.EasingStyle.Back, Enum.EasingDirection.Out), { Scale = 1 }):Play()
	end
	localPlayer:GetAttributeChangedSignal("SporefallRadialAt"):Connect(open)

	-- Clicks outside the menu, or Escape, close it.
	UserInputService.InputBegan:Connect(function(input: InputObject)
		if not radial.Visible or os.clock() - openedAt < 0.05 then
			return
		end
		if input.KeyCode == Enum.KeyCode.Escape then
			close()
		elseif input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.MouseButton2 then
			local m = UserInputService:GetMouseLocation()
			local c = radial.AbsolutePosition + radial.AbsoluteSize / 2
			if (m - c).Magnitude > radial.AbsoluteSize.X / 2 then
				close()
			end
		end
	end)
	-- The menu stays put while the map pans; close it if the target is gone.
	RunService.Heartbeat:Connect(function()
		if radial.Visible and os.clock() - openedAt > 20 then
			close()
		end
	end)
	local _ = target
end

----------------------------------------------------------------------------
-- Wiped out: a card with RESTART (random spot), or click open land to
-- replant there (MapView sends Action("respawn", tile, 0)).

do
	local card = panel("Restart", gui)
	card.AnchorPoint = Vector2.new(0.5, 0.5)
	card.Position = UDim2.fromScale(0.5, 0.42)
	card.Size = UDim2.fromOffset(420, 140)
	card.Visible = false
	card.Active = true
	card.ZIndex = 15
	scaled(card)
	;(card:FindFirstChildOfClass("UIStroke") :: UIStroke).Color = DANGER
	local t = label("Title", card, 22, DANGER)
	t.Position = UDim2.fromOffset(0, 14)
	t.Size = UDim2.new(1, 0, 0, 26)
	t.Text = "YOUR COLONY WAS WIPED OUT"
	local h = label("Hint", card, 12, MUTED)
	h.Position = UDim2.fromOffset(20, 44)
	h.Size = UDim2.new(1, -40, 0, 30)
	h.TextWrapped = true
	h.Text = "THE MATCH GOES ON UNTIL SOMEONE HOLDS 80% OF THE LAND. CLICK OPEN LAND TO REPLANT THERE, OR:"
	local b = button("Restart", card, "RESTART", GOOD)
	b.AnchorPoint = Vector2.new(0.5, 0)
	b.Position = UDim2.new(0.5, 0, 0, 84)
	b.Size = UDim2.fromOffset(180, 38)
	b.TextSize = 18
	b.Activated:Connect(function()
		Action:FireServer("respawn", -1, 0)
	end)
	-- A soft pulse on the button so it reads as the way forward.
	local pulse = TweenService:Create(
		b:FindFirstChildOfClass("UIStroke") :: UIStroke,
		TweenInfo.new(0.8, Enum.EasingStyle.Sine, Enum.EasingDirection.InOut, -1, true),
		{ Thickness = 3 }
	)
	local wiped = false
	StatsEvent.OnClientEvent:Connect(function(_s: any, _c: any, _t: any, _f: any, sp: any, alive: any)
		local now = sp == true and alive == false and matchState.phase == "playing"
		if now ~= wiped then
			wiped = now
			card.Visible = now
			if now then
				pulse:Play()
			else
				pulse:Cancel()
			end
		end
	end)
end

local cam = workspace.CurrentCamera
if cam then
	cam:GetPropertyChangedSignal("ViewportSize"):Connect(rescale)
end
rescale()
updateBanner()
