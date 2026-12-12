--!strict
-- Sporefall world events on screen: the Antifungal Rain warning banner and
-- falling-rain overlay, the Hivefall button, confirm dialog and countdown,
-- and the Frost Season warning, icy band on the map (via MapBridge) and
-- frozen-land HUD note. Listens to the WorldEvent remote (see GameServer) and sends the
-- Hivefall remote. Kept apart from MapView / MatchUI on purpose.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local TweenService = game:GetService("TweenService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local CFG = require(Shared:WaitForChild("Config")) :: any
local net = ReplicatedStorage:WaitForChild("SporefallNet")
local WorldEventRemote = net:WaitForChild("WorldEvent") :: RemoteEvent
local HivefallRemote = net:WaitForChild("Hivefall") :: RemoteEvent
local playerGui = Players.LocalPlayer:WaitForChild("PlayerGui")

local function rgb(t: any, fallback: Color3): Color3
	return if type(t) == "table" then Color3.fromRGB(t[1], t[2], t[3]) else fallback
end
local PANEL = rgb(CFG.UiPanelColor, Color3.fromRGB(6, 10, 32))
local ACCENT = rgb(CFG.UiAccentColor, Color3.fromRGB(0, 240, 255))
local TEXT = rgb(CFG.UiTextColor, Color3.fromRGB(220, 250, 255))
local DANGER = rgb(CFG.UiDangerColor, Color3.fromRGB(255, 70, 130))
local WARN = rgb(CFG.UiWarnColor, Color3.fromRGB(255, 170, 40))
local MUTED = rgb(CFG.UiMutedColor, Color3.fromRGB(120, 160, 215))
local RAIN = Color3.fromRGB(150, 230, 255) -- antifungal: cold blue-white
local HIVE = Color3.fromRGB(255, 90, 40) -- hivefall: ember orange
local FROST = Color3.fromRGB(190, 235, 255) -- frost season: pale ice

local FONT = (function()
	local ok, f = pcall(Font.fromEnum, Enum.Font.Arcade)
	return if ok then f else Font.fromEnum(Enum.Font.Code)
end)()

local function noInput(g: GuiObject)
	g.Active = false
	pcall(function()
		(g :: any).Interactable = false
	end)
end

local function screen(name: string, order: number): ScreenGui
	local s = Instance.new("ScreenGui")
	s.Name = name
	s.IgnoreGuiInset = true
	s.ResetOnSpawn = false
	s.DisplayOrder = order
	s.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
	s.Parent = playerGui
	return s
end

local function text(parent: Instance, size: number, color: Color3): TextLabel
	local l = Instance.new("TextLabel")
	l.BackgroundTransparency = 1
	l.FontFace = FONT
	l.TextSize = size
	l.TextColor3 = color
	l.TextStrokeTransparency = 0.4
	l.Size = UDim2.fromScale(1, 1)
	l.Parent = parent
	return l
end

local function box(parent: Instance, color: Color3): Frame
	local f = Instance.new("Frame")
	f.BackgroundColor3 = PANEL
	f.BackgroundTransparency = CFG.UiPanelTransparency or 0.25
	f.BorderSizePixel = 0
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, 6)
	c.Parent = f
	local s = Instance.new("UIStroke")
	s.Color = color
	s.Thickness = 2
	s.Parent = f
	f.Parent = parent
	return f
end

----------------------------------------------------------------------------
-- Rain overlay (above the map, below the HUD; never takes clicks)

local rainGui = screen("SporefallRain", 4)
local rainRoot = Instance.new("Frame")
rainRoot.BackgroundColor3 = Color3.fromRGB(40, 110, 160)
rainRoot.BackgroundTransparency = 1
rainRoot.BorderSizePixel = 0
rainRoot.Size = UDim2.fromScale(1, 1)
rainRoot.Visible = false
noInput(rainRoot)
rainRoot.Parent = rainGui

local DROPS = 160
local drops: { { f: Frame, x: number, y: number, v: number } } = {}
for k = 1, DROPS do
	local f = Instance.new("Frame")
	f.BorderSizePixel = 0
	f.BackgroundColor3 = RAIN
	f.BackgroundTransparency = 0.35 + math.random() * 0.4
	f.AnchorPoint = Vector2.new(0.5, 0)
	f.Rotation = 12
	f.Size = UDim2.fromOffset(2, 14 + math.random(0, 18))
	noInput(f)
	f.Parent = rainRoot
	drops[k] = { f = f, x = math.random(), y = math.random(), v = 0.9 + math.random() * 0.8 }
end

local rainLevel = 0 -- 0..1, eased toward the target (fade in / out)
local rainTarget = 0

----------------------------------------------------------------------------
-- Banner (warnings and countdowns), top centre under the match banner

local bannerGui = screen("SporefallWorldEvents", 6)
local banner = box(bannerGui, WARN)
banner.AnchorPoint = Vector2.new(0.5, 0)
banner.Position = UDim2.new(0.5, 0, 0, 118)
banner.Size = UDim2.fromOffset(560, 46)
banner.Visible = false
noInput(banner)
local bannerTitle = text(banner, 18, WARN)
bannerTitle.Size = UDim2.new(1, -16, 0, 24)
bannerTitle.Position = UDim2.fromOffset(8, 3)
local bannerSub = text(banner, 12, MUTED)
bannerSub.Size = UDim2.new(1, -16, 0, 14)
bannerSub.Position = UDim2.fromOffset(8, 28)
local bannerStroke = banner:FindFirstChildOfClass("UIStroke") :: UIStroke

-- Impact flash for the Hivefall
local flash = Instance.new("Frame")
flash.BackgroundColor3 = HIVE
flash.BackgroundTransparency = 1
flash.BorderSizePixel = 0
flash.Size = UDim2.fromScale(1, 1)
noInput(flash)
flash.Parent = rainGui

----------------------------------------------------------------------------
-- Hivefall button (right edge) and confirm dialog

-- Our own mark: one seed pod splitting into a ring of smaller pods.
local function hiveIcon(parent: Instance, size: number, color: Color3)
	local holder = Instance.new("Frame")
	holder.BackgroundTransparency = 1
	holder.Size = UDim2.fromOffset(size, size)
	holder.Parent = parent
	local function pod(cx: number, cy: number, r: number, alpha: number)
		local p = Instance.new("Frame")
		p.AnchorPoint = Vector2.new(0.5, 0.5)
		p.Position = UDim2.fromScale(cx, cy)
		p.Size = UDim2.fromScale(r, r)
		p.BackgroundColor3 = color
		p.BackgroundTransparency = alpha
		p.BorderSizePixel = 0
		local c = Instance.new("UICorner")
		c.CornerRadius = UDim.new(0.5, 0)
		c.Parent = p
		p.Parent = holder
	end
	pod(0.5, 0.5, 0.36, 0)
	for k = 0, 5 do
		local a = k / 6 * math.pi * 2
		pod(0.5 + math.cos(a) * 0.36, 0.5 + math.sin(a) * 0.36, 0.18, 0.15)
	end
	return holder
end

local button = Instance.new("TextButton")
button.Name = "Hivefall"
button.Text = ""
button.AutoButtonColor = false
button.BackgroundColor3 = PANEL
button.BackgroundTransparency = CFG.UiPanelTransparency or 0.25
button.AnchorPoint = Vector2.new(1, 0.5)
button.Position = UDim2.new(1, -12, 0.5, 0)
button.Size = UDim2.fromOffset(104, 92)
button.Visible = false
button.Parent = bannerGui
do
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, 8)
	c.Parent = button
	local s = Instance.new("UIStroke")
	s.Color = HIVE
	s.Thickness = 2
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = button
	local icon = hiveIcon(button, 44, HIVE)
	icon.AnchorPoint = Vector2.new(0.5, 0)
	icon.Position = UDim2.new(0.5, 0, 0, 8)
end
local buttonText = text(button, 13, HIVE)
buttonText.Size = UDim2.new(1, 0, 0, 16)
buttonText.Position = UDim2.new(0, 0, 0, 56)
buttonText.Text = "HIVEFALL"
local buttonSub = text(button, 10, MUTED)
buttonSub.Size = UDim2.new(1, 0, 0, 14)
buttonSub.Position = UDim2.new(0, 0, 0, 72)
buttonSub.Text = "ROBUX"

-- Layout: the warning banner joins the match UI's top-centre stack (under
-- the phase banner and colony info, above pact requests) and the Hivefall
-- button gets its own row in the map HUD's right column (under the
-- leaderboard), so neither overlaps other panels.
task.spawn(function()
	local mg = playerGui:WaitForChild("SporefallMatchGui", 30)
	local stack = mg and mg:WaitForChild("TopStack", 30)
	if stack then
		banner.LayoutOrder = 4
		banner.Parent = stack
	end
end)
task.spawn(function()
	local hud = playerGui:WaitForChild("SporefallGui", 30)
	local col = hud and hud:WaitForChild("RightColumn", 30)
	if col then
		local row = Instance.new("Frame")
		row.Name = "HivefallRow"
		row.BackgroundTransparency = 1
		row.Size = UDim2.new(1, 0, 0, 92)
		row.LayoutOrder = 3
		row.Visible = button.Visible
		row.Parent = col
		button.AnchorPoint = Vector2.new(1, 0)
		button.Position = UDim2.fromScale(1, 0)
		button.Parent = row
		button:GetPropertyChangedSignal("Visible"):Connect(function()
			row.Visible = button.Visible
		end)
	end
end)

local dialog = box(bannerGui, HIVE)
dialog.AnchorPoint = Vector2.new(0.5, 0.5)
dialog.Position = UDim2.fromScale(0.5, 0.5)
dialog.Size = UDim2.fromOffset(440, 210)
dialog.Visible = false
dialog.Active = true
do
	local t = text(dialog, 22, HIVE)
	t.Size = UDim2.new(1, 0, 0, 30)
	t.Position = UDim2.fromOffset(0, 12)
	t.Text = "HIVEFALL"
	local body = text(dialog, 13, TEXT)
	body.TextWrapped = true
	body.Size = UDim2.new(1, -32, 0, 100)
	body.Position = UDim2.fromOffset(16, 46)
	local h = CFG.Hivefall or {}
	body.Text = string.format(
		"A swarm of seed pods falls on EVERY colony at once, YOURS TOO.\nEveryone loses %d%% of their spores and %d%% of their land.\nThe whole server sees your name and a %ds countdown.\nOnce per match.",
		math.floor((h.SporeLoss or 0.5) * 100 + 0.5),
		math.floor((h.LandLoss or 0.25) * 100 + 0.5),
		h.WarnSeconds or 10
	)
end
local function dialogButton(label: string, x: number, color: Color3): TextButton
	local b = Instance.new("TextButton")
	b.Text = label
	b.FontFace = FONT
	b.TextSize = 16
	b.TextColor3 = color
	b.BackgroundColor3 = PANEL
	b.Size = UDim2.fromOffset(150, 34)
	b.AnchorPoint = Vector2.new(0.5, 1)
	b.Position = UDim2.new(x, 0, 1, -14)
	local s = Instance.new("UIStroke")
	s.Color = color
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = b
	b.Parent = dialog
	return b
end
local confirmBtn = dialogButton("LAUNCH", 0.3, HIVE)
local cancelBtn = dialogButton("CANCEL", 0.7, ACCENT)

local credits = 0
button.MouseButton1Click:Connect(function()
	dialog.Visible = not dialog.Visible
	confirmBtn.Text = if credits > 0 then "LAUNCH (SAVED)" else "BUY & LAUNCH"
end)
cancelBtn.MouseButton1Click:Connect(function()
	dialog.Visible = false
end)
confirmBtn.MouseButton1Click:Connect(function()
	dialog.Visible = false
	HivefallRemote:FireServer()
end)

----------------------------------------------------------------------------
-- State from the server

type State = {
	rain: string?,
	rainLeft: number,
	mySeverity: number,
	hivefall: boolean,
	hivefallLeft: number,
	hivefallBuyer: string?,
	hivefallUsed: number,
	hivefallMax: number,
	playing: boolean,
	credits: number,
	-- Frost Season (real seconds)
	frost: string?,
	frostLeft: number?,
	frostDir: string?,
	frostWidth: number?,
	frostFrom: number?,
	frostTo: number?,
	frostDuration: number?,
	frostElapsed: number?,
	myFrozen: number?,
}
local state: State? = nil
local stateAt = 0
local wasFalling = false

WorldEventRemote.OnClientEvent:Connect(function(st: any)
	if type(st) ~= "table" then
		return
	end
	state = st
	stateAt = os.clock()
	credits = if type(st.credits) == "number" then st.credits else 0
	if wasFalling and not st.hivefall then
		flash.BackgroundTransparency = 0.35
		TweenService:Create(flash, TweenInfo.new(1.2), { BackgroundTransparency = 1 }):Play()
	end
	wasFalling = st.hivefall == true
end)

local function pct(f: number): string
	return string.format("%d%%", math.floor(f * 100 + 0.5))
end

RunService.RenderStepped:Connect(function(dt: number)
	local st = state
	local since = os.clock() - stateAt
	local show = false
	rainTarget = 0
	if st and st.playing then
		if st.hivefall then
			show = true
			local left = math.max(0, math.ceil(st.hivefallLeft - since))
			bannerTitle.Text = string.format("HIVEFALL FROM %s IN %ds", string.upper(st.hivefallBuyer or "?"), left)
			bannerTitle.TextColor3 = HIVE
			bannerStroke.Color = HIVE
			bannerSub.Text = "EVERY COLONY WILL BE HIT BY THE SAME SHARE"
		elseif st.rain == "warn" or st.rain == "rain" then
			show = true
			local left = math.max(0, math.ceil(st.rainLeft - since))
			local mine = if st.mySeverity > 0 then "YOUR COLONY: -" .. pct(st.mySeverity) .. " SPORES" else "YOUR COLONY IS SMALL ENOUGH TO BE SHELTERED"
			if st.rain == "warn" then
				bannerTitle.Text = string.format("ANTIFUNGAL RAIN IN %ds", left)
				bannerSub.Text = "BIGGEST COLONIES SUFFER MOST.  " .. mine
			else
				bannerTitle.Text = string.format("ANTIFUNGAL RAIN  %ds", left)
				bannerSub.Text = mine
				rainTarget = 1
			end
			bannerTitle.TextColor3 = RAIN
			bannerStroke.Color = RAIN
		elseif st.rain == "soak" then
			rainTarget = 0.25 -- a light drizzle while the soil is soaked
		elseif st.frost == "warn" then
			show = true
			local left = math.max(0, math.ceil((st.frostLeft or 0) - since))
			local where = if st.frostDir == "east"
				then "SWEEPS WEST TO EAST ACROSS THE MAP"
				elseif st.frostDir == "north" then "SWEEPS FROM THE SOUTH POLE TO THE EQUATOR"
				else "SWEEPS FROM THE NORTH POLE TO THE EQUATOR"
			bannerTitle.Text = string.format("FROST SEASON IN %ds", left)
			bannerSub.Text = string.format(
				"A COLD BAND %s.  NO REGROWTH, SPREADING COSTS x%s",
				where,
				tostring((CFG.Frost or {}).CostMul or 2)
			)
			bannerTitle.TextColor3 = FROST
			bannerStroke.Color = FROST
		end
		button.Visible = true
		local spent = st.hivefallUsed >= st.hivefallMax
		buttonSub.Text = if credits > 0 then "SAVED x" .. credits elseif spent then "USED" else "ROBUX"
		button.BackgroundTransparency = if spent or st.hivefall then 0.6 else (CFG.UiPanelTransparency or 0.25)
	else
		button.Visible = false
		dialog.Visible = false
	end
	banner.Visible = show

	-- Rain: fade toward the target and move the drops.
	rainLevel += (rainTarget - rainLevel) * math.min(1, dt * 2)
	if rainLevel < 0.01 then
		rainRoot.Visible = false
		return
	end
	rainRoot.Visible = true
	rainRoot.BackgroundTransparency = 1 - 0.18 * rainLevel
	local shown = math.floor(DROPS * rainLevel)
	for k, d in drops do
		if k > shown then
			d.f.Visible = false
		else
			d.f.Visible = true
			d.y += dt * d.v
			d.x += dt * d.v * 0.2
			if d.y > 1.05 then
				d.y -= 1.1
				d.x = math.random()
			end
			d.f.Position = UDim2.fromScale(d.x % 1, d.y)
		end
	end
end)

----------------------------------------------------------------------------
-- Frost Season on the map: during the warning a faint preview of where the
-- band will sweep, then a translucent icy band moving across the map with
-- twinkling frost sparkles; plus a HUD note of how much of YOUR land is
-- frozen. Drawn in MapView's overlay through MapBridge (follows pan / zoom).

task.spawn(function()
	local bridge = require(Shared:WaitForChild("MapBridge")) :: any
	local t0 = os.clock()
	while not bridge.ready do
		if os.clock() - t0 > 60 then
			return
		end
		task.wait(0.2)
	end
	local overlay: Frame = bridge.overlay
	local W, H = bridge.width, bridge.height

	local layer = Instance.new("Frame")
	layer.Name = "Frost"
	layer.BackgroundTransparency = 1
	layer.Size = UDim2.fromScale(1, 1)
	layer.ZIndex = 3
	noInput(layer)
	layer.Parent = overlay

	-- Band pieces (an east band can wrap the date line: two pieces).
	local function bandFrame(): Frame
		local f = Instance.new("Frame")
		f.BorderSizePixel = 0
		f.BackgroundColor3 = FROST
		f.BackgroundTransparency = 0.6
		f.Visible = false
		f.ZIndex = 3
		noInput(f)
		local g = Instance.new("UIGradient")
		g.Transparency = NumberSequence.new({
			NumberSequenceKeypoint.new(0, 0.85),
			NumberSequenceKeypoint.new(0.2, 0.2),
			NumberSequenceKeypoint.new(0.8, 0.2),
			NumberSequenceKeypoint.new(1, 0.85),
		})
		g.Parent = f
		local s = Instance.new("UIStroke")
		s.Color = Color3.new(1, 1, 1)
		s.Transparency = 0.6
		s.Thickness = 1
		s.Parent = f
		f.Parent = layer
		return f
	end
	local pieces = { bandFrame(), bandFrame() }
	local arrow = text(layer, 16, FROST)
	arrow.Size = UDim2.fromOffset(160, 20)
	arrow.AnchorPoint = Vector2.new(0.5, 0.5)
	arrow.ZIndex = 3
	arrow.Visible = false
	noInput(arrow)

	local SPARKS = 60
	local sparks: { { f: Frame, u: number, v: number, phase: number } } = {}
	for k = 1, SPARKS do
		local f = Instance.new("Frame")
		f.BorderSizePixel = 0
		f.BackgroundColor3 = Color3.new(1, 1, 1)
		f.AnchorPoint = Vector2.new(0.5, 0.5)
		f.Rotation = 45
		f.Visible = false
		f.ZIndex = 3
		noInput(f)
		f.Parent = layer
		sparks[k] = { f = f, u = math.random(), v = math.random(), phase = math.random() * math.pi * 2 }
	end

	-- HUD note: a row in the map HUD's right column (under the Hivefall row).
	local note = box(bannerGui, FROST)
	note.Name = "FrostNote"
	note.AnchorPoint = Vector2.new(1, 0)
	note.Position = UDim2.new(1, -12, 0.5, 100)
	note.Size = UDim2.fromOffset(200, 40)
	note.Visible = false
	noInput(note)
	local noteTitle = text(note, 13, FROST)
	noteTitle.Size = UDim2.new(1, -12, 0, 16)
	noteTitle.Position = UDim2.fromOffset(6, 3)
	local noteSub = text(note, 11, MUTED)
	noteSub.Size = UDim2.new(1, -12, 0, 14)
	noteSub.Position = UDim2.fromOffset(6, 21)
	task.spawn(function()
		local hud = playerGui:WaitForChild("SporefallGui", 30)
		local col = hud and hud:WaitForChild("RightColumn", 30)
		if col then
			note.AnchorPoint = Vector2.new(0, 0)
			note.Position = UDim2.fromScale(0, 0)
			note.Size = UDim2.new(1, 0, 0, 40)
			note.LayoutOrder = 5
			note.Parent = col
		end
	end)

	-- Lay piece `f` over tiles [a, b] x [c, d] (tile coordinates).
	-- `across` = 0 fades the edges left / right (east band), 90 top / bottom.
	local function place(f: Frame, a: number, c: number, b: number, d: number, transparency: number, across: number)
		local p = bridge.toScreen(a, c)
		local q = bridge.toScreen(b, d)
		f.Position = UDim2.fromOffset(p.X, p.Y)
		f.Size = UDim2.fromOffset(math.max(1, q.X - p.X), math.max(1, q.Y - p.Y))
		f.BackgroundTransparency = transparency
		local g = f:FindFirstChildOfClass("UIGradient")
		if g then
			g.Rotation = across
		end
		f.Visible = true
	end

	local clock = 0
	RunService.RenderStepped:Connect(function(dt: number)
		clock += dt
		local st = state
		local phase = if st and st.playing then st.frost else nil
		for _, pc in pieces do
			pc.Visible = false
		end
		arrow.Visible = false
		note.Visible = false
		if not st or not phase then
			for _, sp in sparks do
				sp.f.Visible = false
			end
			return
		end
		local since = os.clock() - stateAt
		local width = st.frostWidth or 60
		local half = width / 2
		local from, to = st.frostFrom or 0, st.frostTo or 0
		local east = st.frostDir == "east"
		local dur = math.max(0.01, st.frostDuration or 1)
		local t = if phase == "frost" then math.clamp(((st.frostElapsed or 0) + since) / dur, 0, 1) else 0
		local c = from + (to - from) * t
		-- Band extent along its axis this frame: [lo, hi] (columns or rows).
		local lo, hi = c - half, c + half
		local alpha = 0.55 + 0.05 * math.sin(clock * 2)
		if phase == "warn" then
			-- Preview where it will sweep, pulsing faintly.
			alpha = 0.82 + 0.06 * math.sin(clock * 4)
			if not east then
				lo, hi = math.min(from, to) - half, math.max(from, to) + half
			end
		end
		local shown = 0
		if east then
			local a = lo % W
			local b = a + (hi - lo)
			place(pieces[1], a, 0, math.min(b, W), H, alpha, 0)
			shown = 1
			if b > W then
				place(pieces[2], 0, 0, b - W, H, alpha, 0)
				shown = 2
			end
		else
			local a, b = math.max(0, lo), math.min(H, hi)
			if b > a then
				place(pieces[1], 0, a, W, b, alpha, 90)
				shown = 1
			end
		end
		if phase == "warn" then
			local p = if east
				then bridge.toScreen((c % W), H * 0.5)
				else bridge.toScreen(W * 0.5, if (st.frostDir == "north") then math.min(H, from - half) else math.max(0, from + half))
			arrow.Position = UDim2.fromOffset(p.X, p.Y)
			arrow.Text = if east then "FROST >>>" elseif st.frostDir == "north" then "^ FROST ^" else "v FROST v"
			arrow.Visible = true
		end

		-- Sparkles inside the moving band (not during the warning).
		local active = phase == "frost" and shown > 0
		local _, cell = bridge.toScreen(0, 0)
		for _, sp in sparks do
			if not active then
				sp.f.Visible = false
			else
				local tw = 0.5 + 0.5 * math.sin(clock * 5 + sp.phase)
				sp.v += dt * 0.03 -- drift slowly
				if sp.v > 1 then
					sp.v -= 1
					sp.u = math.random()
				end
				local x, y
				if east then
					x, y = (lo + sp.u * width) % W, sp.v * H
				else
					x, y = sp.v * W, math.clamp(lo + sp.u * width, 0, H)
				end
				local p = bridge.toScreen(x, y)
				local size = math.clamp(cell * 1.6, 2, 7) * (0.5 + tw)
				sp.f.Position = UDim2.fromOffset(p.X, p.Y)
				sp.f.Size = UDim2.fromOffset(size, size)
				sp.f.BackgroundTransparency = 0.15 + 0.7 * (1 - tw)
				sp.f.Visible = true
			end
		end

		-- HUD note
		note.Visible = true
		if phase == "frost" then
			local left = math.max(0, math.ceil(dur * (1 - t)))
			local mine = st.myFrozen or 0
			noteTitle.Text = string.format("FROST  %ds", left)
			noteSub.Text = if mine > 0
				then string.format("%d%% OF YOUR LAND FROZEN", math.floor(mine * 100 + 0.5))
				else "YOUR LAND IS CLEAR"
			noteSub.TextColor3 = if mine > 0 then FROST else MUTED
		else
			noteTitle.Text = string.format("FROST IN %ds", math.max(0, math.ceil((st.frostLeft or 0) - since)))
			noteSub.Text = "WATCH THE SWEEP PATH"
			noteSub.TextColor3 = MUTED
		end
	end)
end)
