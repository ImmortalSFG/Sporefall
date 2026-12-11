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

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config"))
local CFG: any = Config

local net = ReplicatedStorage:WaitForChild("SporefallNet")
local Action = net:WaitForChild("Action") :: RemoteEvent
local MatchEvent = net:WaitForChild("Match") :: RemoteEvent
local PactsEvent = net:WaitForChild("Pacts") :: RemoteEvent
local NoticeEvent = net:WaitForChild("Notice") :: RemoteEvent
local StatsEvent = net:WaitForChild("Stats") :: RemoteEvent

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
	f.BackgroundColor3 = PANEL
	f.BackgroundTransparency = PANEL_T
	f.BorderSizePixel = 0
	corner(f, 8)
	stroke(f, ACCENT, 1.5)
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
	stroke(b, color, 1)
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

local banner = panel("PhaseBanner", gui)
banner.AnchorPoint = Vector2.new(0.5, 0)
banner.Position = UDim2.new(0.5, 0, 0, 68)
banner.Size = UDim2.fromOffset(460, 30)
scaled(banner)
local bannerText = label("Text", banner, 15, TEXT)
bannerText.Size = UDim2.fromScale(1, 1)

local parasiteTag = panel("ParasiteTag", gui)
parasiteTag.AnchorPoint = Vector2.new(0.5, 0)
parasiteTag.Position = UDim2.new(0.5, 0, 0, 104)
parasiteTag.Size = UDim2.fromOffset(460, 24)
parasiteTag.Visible = false
;(parasiteTag:FindFirstChildOfClass("UIStroke") :: UIStroke).Color = DANGER
scaled(parasiteTag)
local parasiteText = label("Text", parasiteTag, 13, DANGER)
parasiteText.Size = UDim2.fromScale(1, 1)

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
noticeHolder.AnchorPoint = Vector2.new(0.5, 0)
noticeHolder.Position = UDim2.new(0.5, 0, 0, 134)
noticeHolder.Size = UDim2.fromOffset(460, 300)
noticeHolder.Parent = gui
scaled(noticeHolder)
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
	task.delay(4, function()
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

local requestHolder = Instance.new("Frame")
requestHolder.Name = "Requests"
requestHolder.BackgroundTransparency = 1
requestHolder.AnchorPoint = Vector2.new(1, 0.5)
requestHolder.Position = UDim2.new(1, -12, 0.55, 0)
requestHolder.Size = UDim2.fromOffset(260, 300)
requestHolder.Parent = gui
scaled(requestHolder)
do
	local l = Instance.new("UIListLayout")
	l.Padding = UDim.new(0, 6)
	l.VerticalAlignment = Enum.VerticalAlignment.Bottom
	l.SortOrder = Enum.SortOrder.LayoutOrder
	l.Parent = requestHolder
end

local function sendPact(id: number, op: number)
	Action:FireServer("pact", id, op)
end

local function rebuildRequests()
	for _, c in requestHolder:GetChildren() do
		if c:IsA("Frame") then
			c:Destroy()
		end
	end
	for k, from in incoming do
		if k > 4 then
			break
		end
		local card = panel("Request", requestHolder)
		card.Size = UDim2.fromOffset(260, 62)
		card.LayoutOrder = k
		local t = label("Text", card, 13, TEXT)
		t.Position = UDim2.fromOffset(10, 6)
		t.Size = UDim2.new(1, -20, 0, 20)
		t.TextXAlignment = Enum.TextXAlignment.Left
		t.TextTruncate = Enum.TextTruncate.AtEnd
		t.Text = string.format('<font color="#%s">%s</font> ASKS FOR SYMBIOSIS', colorOf(from):ToHex(), string.upper(nameOf(from)))
		local yes = button("Accept", card, "ACCEPT", GOOD)
		yes.Position = UDim2.fromOffset(10, 30)
		yes.Size = UDim2.fromOffset(115, 24)
		yes.Activated:Connect(function()
			sendPact(from, 1)
		end)
		local no = button("Decline", card, "DECLINE", DANGER)
		no.Position = UDim2.fromOffset(135, 30)
		no.Size = UDim2.fromOffset(115, 24)
		no.Activated:Connect(function()
			sendPact(from, 2)
		end)
	end
end

----------------------------------------------------------------------------
-- Symbiosis panel (P or the button): every colony with its size and a pact button

local toggle = button("SymbiosisToggle", gui, "SYMBIOSIS [P]", ACCENT)
toggle.AnchorPoint = Vector2.new(0, 0.5)
toggle.Position = UDim2.new(0, 12, 0.5, 0)
toggle.Size = UDim2.fromOffset(150, 28)
scaled(toggle)

local pactPanel = panel("SymbiosisPanel", gui)
pactPanel.AnchorPoint = Vector2.new(0, 0.5)
pactPanel.Position = UDim2.new(0, 170, 0.5, 0)
pactPanel.Size = UDim2.fromOffset(340, 420)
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
pHelp.Text = "ALLIES CANNOT ATTACK EACH OTHER. BREAKING A PACT MAKES YOU A PARASITE: YOUR LAND GETS CHEAPER TO TAKE."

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
	local n = label("Name", f, 13, TEXT)
	n.Size = UDim2.new(1, -170, 1, 0)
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
		if allies[id] then
			sendPact(id, 3)
		elseif not outgoing[id] then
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
			local tag = if parasites[c.id] then string.format(' <font color="#%s">PARASITE</font>', DANGER:ToHex()) else ""
			row.name.Text = string.format('<font color="#%s">%s</font>%s', colorOf(c.id):ToHex(), string.upper(c.name), tag)
			row.tiles.Text = tostring(c.tiles)
			local btn = row.btn
			local stroke0 = btn:FindFirstChildOfClass("UIStroke") :: UIStroke
			local color
			if allies[c.id] then
				btn.Text, color = "BREAK PACT", DANGER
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
	if winScreen.Visible then
		local left = math.max(0, (matchState.timeLeft or 0) - (os.clock() - matchStamp))
		winNext.Text = string.format("NEXT MATCH IN %d", math.ceil(left))
	end
end)

local cam = workspace.CurrentCamera
if cam then
	cam:GetPropertyChangedSignal("ViewportSize"):Connect(rescale)
end
rescale()
updateBanner()
