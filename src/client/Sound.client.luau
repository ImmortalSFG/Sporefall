--!strict
-- Sporefall client, phase 6: sound and UI juice.
--
-- Sound effects for the HUD (hover / click), your colony (plant, attack,
-- captures, growths), weapons and ships, warnings, Symbiosis, the match flow
-- (germination countdown, GO, win / lose stingers) and a quiet ambient loop
-- per match phase. Everything listens to remotes / attributes the game already
-- sends; the only hook is MapBridge.emit("plant") from MapView's click handler.
-- Every sound id is in Config.Sounds; pure helpers are in SoundLogic.luau.
--
-- Settings: a small SOUND button in the HUD's right column (SFX and music
-- volume, mute). Kept as attributes on the LocalPlayer
-- (SporefallSfxVolume, SporefallMusicVolume, SporefallMuted), so they survive
-- respawns and other scripts can read them.
--
-- UI juice: a slow shimmer on the panels' neon outlines (plus a subtle stroke /
-- gradient on panels that have none), hover / press tweens on HUD buttons that
-- lack them, and an animated SPOREFALL title with drifting spores while
-- waiting / germinating.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local SoundService = game:GetService("SoundService")
local TweenService = game:GetService("TweenService")
local RunService = game:GetService("RunService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config")) :: any
local SoundLogic = require(Shared:WaitForChild("SoundLogic"))
local Bridge = require(Shared:WaitForChild("MapBridge")) :: any

local CFG: any = Config.Sounds or {}
local net = ReplicatedStorage:WaitForChild("SporefallNet")
local localPlayer = Players.LocalPlayer
local playerGui = localPlayer:WaitForChild("PlayerGui")

local function rgb(t: any, fallback: Color3): Color3
	if type(t) == "table" and #t >= 3 then
		return Color3.fromRGB(t[1], t[2], t[3])
	end
	return fallback
end
local ACCENT = rgb(Config.UiAccentColor, Color3.fromRGB(0, 230, 255))
local TEXT = rgb(Config.UiTextColor, Color3.new(1, 1, 1))
local MUTED = rgb(Config.UiMutedColor, Color3.fromRGB(120, 160, 215))
local PANEL = rgb(Config.UiPanelColor, Color3.fromRGB(10, 16, 48))
local SPORE_A = Color3.fromRGB(150, 255, 170)
local SPORE_B = Color3.fromRGB(210, 140, 255)

----------------------------------------------------------------------------
-- Settings (LocalPlayer attributes)

local ATTR_SFX, ATTR_MUSIC, ATTR_MUTE = "SporefallSfxVolume", "SporefallMusicVolume", "SporefallMuted"
if localPlayer:GetAttribute(ATTR_SFX) == nil then
	localPlayer:SetAttribute(ATTR_SFX, SoundLogic.clamp01(CFG.DefaultSfxVolume, 0.7))
end
if localPlayer:GetAttribute(ATTR_MUSIC) == nil then
	localPlayer:SetAttribute(ATTR_MUSIC, SoundLogic.clamp01(CFG.DefaultMusicVolume, 0.35))
end
if localPlayer:GetAttribute(ATTR_MUTE) == nil then
	localPlayer:SetAttribute(ATTR_MUTE, false)
end
local function sfxVolume(): number
	return SoundLogic.clamp01(localPlayer:GetAttribute(ATTR_SFX), 0.7)
end
local function musicVolume(): number
	return SoundLogic.clamp01(localPlayer:GetAttribute(ATTR_MUSIC), 0.35)
end
local function muted(): boolean
	return localPlayer:GetAttribute(ATTR_MUTE) == true
end

----------------------------------------------------------------------------
-- Sound groups and playback

local function soundGroup(name: string): SoundGroup
	local g = SoundService:FindFirstChild(name)
	if g and g:IsA("SoundGroup") then
		return g
	end
	local ng = Instance.new("SoundGroup")
	ng.Name = name
	ng.Parent = SoundService
	return ng
end
local sfxGroup = soundGroup("SFX")
local musicGroup = soundGroup("Music")
local holder = Instance.new("Folder")
holder.Name = "SporefallSounds"
holder.Parent = SoundService

local function applyVolumes()
	sfxGroup.Volume = SoundLogic.volumeFor(1, sfxVolume(), muted())
	musicGroup.Volume = SoundLogic.volumeFor(1, musicVolume(), muted())
end
applyVolumes()
for _, a in { ATTR_SFX, ATTR_MUSIC, ATTR_MUTE } do
	localPlayer:GetAttributeChangedSignal(a):Connect(applyVolumes)
end

local throttle = SoundLogic.newThrottle()
local MAX_ACTIVE = 24
local active = 0
local lastEventAt = -math.huge -- last game-event sound (notices stay quiet right after one)

local function spawnSound(id: string, volume: number, pitch: number)
	if active >= MAX_ACTIVE then
		return
	end
	local s = Instance.new("Sound")
	s.SoundId = id
	s.Volume = volume
	s.PlaybackSpeed = pitch
	s.SoundGroup = sfxGroup
	s.Parent = holder
	active += 1
	local gone = false
	local function done()
		if not gone then
			gone = true
			active -= 1
			s:Destroy()
		end
	end
	s.Ended:Once(done)
	task.delay(8, done)
	s:Play()
end

-- Play a Config.Sounds entry by name. volMul scales it (far-away blasts).
local function play(name: string, volMul: number?)
	local entry = CFG[name]
	if type(entry) ~= "table" or muted() then
		return
	end
	if not SoundLogic.allow(throttle, name, os.clock(), tonumber(entry.gap) or 0.05) then
		return
	end
	if name ~= "Hover" and name ~= "Click" then
		lastEventAt = os.clock()
	end
	local r = math.random() -- one spread per play keeps arpeggio intervals intact
	for _, l in SoundLogic.layers(entry) do
		local vol = l.volume * (volMul or 1)
		local pitch = SoundLogic.pitchFor(l.pitch, l.vary, r)
		if l.delay > 0 then
			task.delay(l.delay, spawnSound, l.id, vol, pitch)
		else
			spawnSound(l.id, vol, pitch)
		end
	end
end

----------------------------------------------------------------------------
-- Ambient loop per match phase (cross-faded)

local ambient: { [string]: Sound } = {}
local ambientPhase: string? = nil
local function setAmbient(phase: string?)
	if phase == ambientPhase then
		return
	end
	ambientPhase = phase
	local fade = TweenInfo.new(tonumber(CFG.AmbientFade) or 2.5, Enum.EasingStyle.Sine)
	for k, s in ambient do
		if k ~= phase then
			TweenService:Create(s, fade, { Volume = 0 }):Play()
		end
	end
	local def = phase and (CFG.Ambient or {})[phase]
	local layer = SoundLogic.layers(def)[1]
	if not (phase and layer) then
		return
	end
	local s = ambient[phase]
	if not s then
		local ns = Instance.new("Sound")
		ns.Name = "Ambient_" .. phase
		ns.SoundId = layer.id
		ns.Looped = true
		ns.Volume = 0
		ns.PlaybackSpeed = layer.pitch
		ns.SoundGroup = musicGroup
		ns.Parent = holder
		ns:Play()
		ambient[phase] = ns
		s = ns
	end
	TweenService:Create(s :: Sound, fade, { Volume = layer.volume }):Play()
end

----------------------------------------------------------------------------
-- Game events

local function onRemote(name: string, fn: (...any) -> ())
	task.spawn(function()
		local r = net:WaitForChild(name, 60)
		if r and r:IsA("RemoteEvent") then
			r.OnClientEvent:Connect(fn)
		end
	end)
end

local myId: number? = nil
local spawned, alive = false, false
local lastTiles: number? = nil
local lastAttacks: any = nil
local lastPlantClick = -math.huge

-- Your colony: Stats (spores, cap, tiles, inFlight, spawned, alive, id, ..., started 13, attacks 14)
onRemote("Stats", function(...)
	local a = table.pack(...)
	local tiles, isSpawned, isAlive, id, isStarted, attacks = a[3], a[5], a[6], a[7], a[13], a[14]
	if type(id) == "number" then
		myId = id
	end
	if type(tiles) ~= "number" then
		return
	end
	local first = lastTiles == nil
	if not first then
		if isSpawned == true and not spawned and os.clock() - lastPlantClick > 1 then
			play("Plant")
		end
		if spawned and alive and isSpawned == true and isAlive == false then
			play("Eliminated")
		end
		if isStarted == true and isAlive == true then
			if SoundLogic.attackSent(lastAttacks, attacks) then
				play("AttackSend")
			end
			local vsEnemy = false
			if type(attacks) == "table" then
				for _, at in attacks do
					if type(at) == "table" and at.target ~= 0 then
						vsEnemy = true
					end
				end
			end
			if vsEnemy and tiles > (lastTiles :: number) then
				play("Capture")
			elseif tiles <= (lastTiles :: number) - 3 then
				play("LostGround")
			end
		end
	end
	lastTiles = tiles
	lastAttacks = attacks
	spawned = isSpawned == true
	alive = isAlive == true
end)

Bridge.on(function(name: string)
	if name == "plant" then
		lastPlantClick = os.clock()
		play("Plant")
	end
end)

-- Growths: { tile, kind, level, owner } for every growth.
local growthsKnown: { [number]: { owner: number, level: number } }? = nil
onRemote("Growths", function(list: any)
	if type(list) ~= "table" then
		return
	end
	local known = growthsKnown
	local nextKnown: { [number]: { owner: number, level: number } } = {}
	for _, g in list do
		if type(g) == "table" and type(g.tile) == "number" then
			nextKnown[g.tile] = { owner = g.owner, level = tonumber(g.level) or 1 }
			local prev = if known then known[g.tile] else nil
			if known and myId and g.owner == myId then
				if prev and prev.owner ~= myId then
					play("CaptureBuilding")
				elseif not prev or (tonumber(g.level) or 1) > prev.level then
					play("Grown")
				end
			end
		end
	end
	growthsKnown = nextKnown
end)

-- Construction: a new site of yours = a growth placed.
local sitesSeen: { [any]: boolean }? = nil
onRemote("Construction", function(list: any)
	local fresh, seen = SoundLogic.newIds(sitesSeen or {}, list, "tile")
	if sitesSeen then
		for _, c in fresh do
			if c.owner == myId then
				play("Build")
				break
			end
		end
	end
	sitesSeen = seen
end)

-- Bombs / rafts / ships in flight: a new one of yours = you launched it.
local function launches(remoteName: string, sound: string, mine: (any) -> boolean)
	local seen: { [any]: boolean }? = nil
	onRemote(remoteName, function(list: any)
		local fresh, nextSeen = SoundLogic.newIds(seen or {}, list)
		if seen then
			for _, item in fresh do
				if mine(item) then
					play(sound)
					break
				end
			end
		end
		seen = nextSeen
	end)
end
launches("Bombs", "WeaponLaunch", function(b)
	return b.owner == myId
end)
launches("Rafts", "RaftLaunch", function(r)
	return r.owner == myId and r.kind == "raft"
end)
launches("Ships", "ShipLaunch", function(s)
	return s.owner == myId
end)

-- Your ships losing hp.
do
	local hp: { [any]: number } = {}
	onRemote("Ships", function(list: any)
		if type(list) ~= "table" then
			return
		end
		local nextHp: { [any]: number } = {}
		local hit = false
		for _, s in list do
			if type(s) == "table" and s.id ~= nil and type(s.hp) == "number" then
				nextHp[s.id] = s.hp
				if s.owner == myId and hp[s.id] and s.hp < hp[s.id] then
					hit = true
				end
			end
		end
		hp = nextHp
		if hit then
			play("ShipHit")
		end
	end)
end

-- Blasts: { x, y, radius, kind, intercepted }. Quieter away from your land.
onRemote("Blasts", function(ev: any)
	if type(ev) ~= "table" then
		return
	end
	local mul = 0.6
	if Bridge.ready and myId and type(ev.x) == "number" and type(ev.y) == "number" then
		local w, h = Bridge.width, Bridge.height
		local x, y = math.floor(ev.x) % w, math.clamp(math.floor(ev.y), 0, h - 1)
		local ok, owner = pcall(Bridge.ownerAt, y * w + x)
		if ok and owner == myId then
			mul = 1
		end
	end
	if ev.intercepted then
		play("Intercept", mul)
	elseif ev.kind == "hivefall" then
		play("HivefallImpact")
	else
		play("Explosion", mul)
	end
end)

-- Alerts (Extras): weapon / raft / ship aimed at you, or an ally's help.
onRemote("Alert", function(msg: any)
	if type(msg) ~= "table" then
		return
	end
	if msg.kind == "aid" then
		play("AidIn")
	else
		play("Incoming")
	end
end)

-- Notices: a soft chime / buzz, unless another event made a sound around it.
-- (Checked a moment later: a notice can arrive just before its event's remote.)
onRemote("Notice", function(_text: any, kind: any)
	task.delay(0.15, function()
		if os.clock() - lastEventAt < 0.45 then
			return
		end
		if kind == "good" then
			play("NoticeGood")
		elseif kind == "bad" then
			play("NoticeBad")
		end
	end)
end)

-- Symbiosis
do
	local prev: any = nil
	onRemote("Pacts", function(msg: any)
		if type(msg) ~= "table" then
			return
		end
		if prev then
			local d = SoundLogic.pactDiff(prev, msg)
			if d.lost > 0 then
				play("Betrayal")
			elseif d.accepted > 0 then
				play("PactAccept")
			elseif d.requests > 0 then
				play("PactRequest")
			end
		end
		prev = msg
	end)
end

-- World events: Antifungal Rain and Hivefall warnings.
do
	local rain: any, hive: any = nil, nil
	local first = true
	onRemote("WorldEvent", function(st: any)
		if type(st) ~= "table" then
			return
		end
		if not first then
			if st.rain ~= rain then
				if st.rain == "warn" then
					play("RainWarn")
				elseif st.rain == "rain" then
					play("RainStart")
				end
			end
			if st.hivefall and not hive then
				play("HivefallWarn")
			end
		end
		first = false
		rain, hive = st.rain, st.hivefall
	end)
end

-- Match flow: ambient per phase, germination countdown ticks, GO, win / lose.
local phase: string? = nil
local deadline: number? = nil
local shownSecond: number? = nil
local titleTarget = 0 -- 1 while the SPOREFALL title should show

onRemote("Match", function(msg: any)
	if type(msg) ~= "table" or type(msg.phase) ~= "string" then
		return
	end
	local was = phase
	phase = msg.phase
	deadline = os.clock() + (tonumber(msg.timeLeft) or 0)
	setAmbient(msg.phase)
	titleTarget = if msg.phase == "germination" or msg.phase == "waiting" then 1 else 0
	if was and was ~= msg.phase then
		if msg.phase == "playing" then
			play("Go")
		elseif msg.phase == "ended" and spawned then
			local r = SoundLogic.resultFor(msg.result, myId)
			if r == "win" then
				play("Win")
			elseif r == "lose" then
				play("Lose")
			end
		end
	end
end)

local countdownFrom = tonumber(CFG.CountdownFrom) or 5
RunService.Heartbeat:Connect(function()
	if phase == "germination" and deadline then
		local shown, tick = SoundLogic.countdown(shownSecond, (deadline :: number) - os.clock(), countdownFrom)
		shownSecond = shown
		if tick then
			play(if shown == 1 then "TickFinal" else "Tick")
		end
	else
		shownSecond = nil
	end
end)

----------------------------------------------------------------------------
-- UI juice: our own screen (title + spores), DisplayOrder above the map,
-- below the match / extras HUD.

local gui = Instance.new("ScreenGui")
gui.Name = "SporefallSoundGui"
gui.IgnoreGuiInset = true
gui.ResetOnSpawn = false
gui.DisplayOrder = 1
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
gui.Parent = playerGui

local FONT = (function(): Font
	local ok, f = pcall(function()
		return Font.new("rbxasset://fonts/families/Michroma.json", Enum.FontWeight.Bold)
	end)
	if ok and f then
		return f
	end
	return Font.fromEnum(Enum.Font.GothamBold)
end)()

local function corner(f: GuiObject, r: UDim)
	local c = Instance.new("UICorner")
	c.CornerRadius = r
	c.Parent = f
end

-- Animated SPOREFALL title with drifting spores (waiting / germination).
local titleAlpha = 0
local titleLayer = Instance.new("Frame")
titleLayer.Name = "TitleLayer"
titleLayer.BackgroundTransparency = 1
titleLayer.Size = UDim2.fromScale(1, 1)
titleLayer.Visible = false
titleLayer.Parent = gui

local spores: { { f: Frame, x: number, y: number, vy: number, amp: number, ph: number, base: number } } = {}
for k = 1, 36 do
	local f = Instance.new("Frame")
	f.Name = "Spore"
	f.BorderSizePixel = 0
	local d = math.random(3, 8)
	f.Size = UDim2.fromOffset(d, d)
	f.AnchorPoint = Vector2.new(0.5, 0.5)
	f.BackgroundColor3 = SPORE_A:Lerp(SPORE_B, math.random())
	corner(f, UDim.new(1, 0))
	f.Parent = titleLayer
	spores[k] = {
		f = f,
		x = math.random(),
		y = math.random(),
		vy = 0.008 + math.random() * 0.025,
		amp = 0.004 + math.random() * 0.012,
		ph = math.random() * math.pi * 2,
		base = 0.35 + math.random() * 0.4,
	}
end

local WORD = "SPOREFALL"
local wordFrame = Instance.new("Frame")
wordFrame.Name = "Title"
wordFrame.BackgroundTransparency = 1
wordFrame.AnchorPoint = Vector2.new(0.5, 0.5)
wordFrame.Position = UDim2.fromScale(0.5, 0.24)
wordFrame.Size = UDim2.fromOffset(#WORD * 46, 80)
wordFrame.Parent = titleLayer
do
	local sc = Instance.new("UIScale")
	sc.Parent = wordFrame
	local function rescale()
		local cam = workspace.CurrentCamera
		if cam then
			local v = cam.ViewportSize
			sc.Scale = math.clamp(math.min(v.X / 1600, v.Y / 900), 0.6, 1.4)
		end
	end
	rescale()
	if workspace.CurrentCamera then
		workspace.CurrentCamera:GetPropertyChangedSignal("ViewportSize"):Connect(rescale)
	end
end
local letters: { { l: TextLabel, st: UIStroke } } = {}
for k = 1, #WORD do
	local l = Instance.new("TextLabel")
	l.BackgroundTransparency = 1
	l.FontFace = FONT
	l.TextSize = 56
	l.Text = string.sub(WORD, k, k)
	l.TextColor3 = TEXT
	l.Size = UDim2.fromOffset(46, 70)
	l.AnchorPoint = Vector2.new(0.5, 0.5)
	l.Position = UDim2.fromOffset((k - 0.5) * 46, 40)
	l.Parent = wordFrame
	local st = Instance.new("UIStroke")
	st.Color = ACCENT
	st.Thickness = 2.5
	st.Parent = l
	letters[k] = { l = l, st = st }
end
local tagline = Instance.new("TextLabel")
tagline.BackgroundTransparency = 1
tagline.FontFace = FONT
tagline.TextSize = 14
tagline.TextColor3 = MUTED
tagline.Text = "SPREAD  .  CONSUME  .  SURVIVE"
tagline.AnchorPoint = Vector2.new(0.5, 0)
tagline.Position = UDim2.new(0.5, 0, 1, 2)
tagline.Size = UDim2.new(1, 0, 0, 20)
tagline.Parent = wordFrame

local function drawTitle(dt: number, t: number)
	titleAlpha += (titleTarget - titleAlpha) * math.min(1, dt * 3)
	if titleAlpha < 0.01 and titleTarget == 0 then
		titleLayer.Visible = false
		return
	end
	titleLayer.Visible = true
	local fade = 1 - titleAlpha
	for k, e in letters do
		local wave = math.sin(t * 2.2 - k * 0.55)
		e.l.Position = UDim2.fromOffset((k - 0.5) * 46, 40 + wave * 5)
		e.l.Rotation = wave * 3
		e.l.TextColor3 = TEXT:Lerp(SPORE_A, 0.5 + 0.5 * math.sin(t * 1.3 + k * 0.4))
		e.l.TextTransparency = 0.1 + fade * 0.9
		e.st.Color = ACCENT:Lerp(SPORE_B, 0.5 + 0.5 * math.sin(t * 0.9 + k * 0.7))
		e.st.Transparency = 0.25 + 0.3 * (0.5 + 0.5 * math.sin(t * 3 + k)) + fade * 0.75
	end
	tagline.TextTransparency = 0.3 + fade * 0.7
	for _, s in spores do
		s.y -= s.vy * dt
		if s.y < -0.05 then
			s.y = 1.05
			s.x = math.random()
		end
		local x = s.x + math.sin(t * 0.8 + s.ph) * s.amp
		s.f.Position = UDim2.fromScale(x, s.y)
		s.f.BackgroundTransparency = 1 - (1 - s.base) * titleAlpha * (0.6 + 0.4 * math.sin(t * 2 + s.ph))
	end
end

-- Panel glow: a slow shimmer on the neon outline gradients, and a subtle
-- stroke / gradient on panels that have none.
local shimmers: { [UIGradient]: number } = setmetatable({}, { __mode = "k" }) :: any
local function decoratePanel(f: Instance)
	if not f:IsA("Frame") or f:GetAttribute("SfxGlow") then
		return
	end
	local fr = f :: Frame
	if fr.BackgroundTransparency > 0.6 or fr.AbsoluteSize.X < 100 or fr.AbsoluteSize.Y < 24 then
		return
	end
	local cam = workspace.CurrentCamera
	if cam and fr.AbsoluteSize.X > cam.ViewportSize.X * 0.7 and fr.AbsoluteSize.Y > cam.ViewportSize.Y * 0.7 then
		return -- the map, or a full-screen cover
	end
	fr:SetAttribute("SfxGlow", true)
	local st = fr:FindFirstChildOfClass("UIStroke")
	if not st then
		local ns = Instance.new("UIStroke")
		ns.Color = ACCENT
		ns.Thickness = 1.2
		ns.Transparency = 0.45
		ns.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
		ns.Parent = fr
		st = ns
	end
	if not fr:FindFirstChildOfClass("UICorner") then
		corner(fr, UDim.new(0, 8))
	end
	if not fr:FindFirstChildOfClass("UIGradient") then
		local g = Instance.new("UIGradient")
		g.Color = ColorSequence.new(Color3.new(1, 1, 1), Color3.new(0.82, 0.84, 0.92))
		g.Rotation = 90
		g.Parent = fr
	end
	local sg = (st :: UIStroke):FindFirstChildOfClass("UIGradient")
	if sg then
		shimmers[sg] = sg.Rotation
	end
end

-- Buttons: hover / click sounds on all, hover / press tweens on those without a UIScale.
local function juiceButton(b: Instance)
	if not b:IsA("GuiButton") or b:GetAttribute("SfxJuice") then
		return
	end
	local btn = b :: GuiButton
	btn:SetAttribute("SfxJuice", true)
	local function huge(): boolean
		local cam = workspace.CurrentCamera
		return cam ~= nil
			and btn.AbsoluteSize.X > cam.ViewportSize.X * 0.6
			and btn.AbsoluteSize.Y > cam.ViewportSize.Y * 0.6
	end
	btn.MouseEnter:Connect(function()
		if not huge() then
			play("Hover")
		end
	end)
	btn.Activated:Connect(function()
		if not huge() then
			play("Click")
		end
	end)
	-- Long thin buttons are slider tracks: scaling them would skew dragging.
	local sz = btn.AbsoluteSize
	local thin = sz.Y > 0 and sz.X / sz.Y > 6
	if btn:FindFirstChildOfClass("UIScale") or thin or huge() then
		return
	end
	local sc = Instance.new("UIScale")
	sc.Name = "JuiceScale"
	sc.Parent = btn
	local fast = TweenInfo.new(0.12, Enum.EasingStyle.Quad, Enum.EasingDirection.Out)
	local hovering = false
	btn.MouseEnter:Connect(function()
		hovering = true
		TweenService:Create(sc, fast, { Scale = 1.04 }):Play()
	end)
	btn.MouseLeave:Connect(function()
		hovering = false
		TweenService:Create(sc, fast, { Scale = 1 }):Play()
	end)
	btn.MouseButton1Down:Connect(function()
		TweenService:Create(sc, TweenInfo.new(0.06), { Scale = 0.95 }):Play()
	end)
	btn.MouseButton1Up:Connect(function()
		TweenService:Create(
			sc,
			TweenInfo.new(0.2, Enum.EasingStyle.Back, Enum.EasingDirection.Out),
			{ Scale = if hovering then 1.04 else 1 }
		):Play()
	end)
end

local PANEL_CONTAINERS = { LeftStack = true, RightColumn = true, TopStack = true }
local function watchGui(g: Instance)
	if not (g:IsA("ScreenGui") and string.sub(g.Name, 1, 9) == "Sporefall") or g == gui then
		return
	end
	local function consider(d: Instance)
		if d:IsA("GuiButton") then
			-- Sizes settle a frame later.
			task.defer(juiceButton, d)
		end
		local p = d.Parent
		if d:IsA("Frame") and p and (p == g or PANEL_CONTAINERS[p.Name]) then
			task.delay(0.5, decoratePanel, d)
		end
	end
	for _, d in g:GetDescendants() do
		consider(d)
	end
	g.DescendantAdded:Connect(consider)
end
for _, g in playerGui:GetChildren() do
	watchGui(g)
end
playerGui.ChildAdded:Connect(watchGui)

RunService.RenderStepped:Connect(function(dt: number)
	local t = os.clock()
	drawTitle(dt, t)
	local swing = math.sin(t * 0.45) * 25
	for g, base in shimmers do
		if g.Parent then
			g.Rotation = base + swing
		end
	end
end)

----------------------------------------------------------------------------
-- Settings: a small SOUND button in the right column; the panel opens under it.

task.spawn(function()
	local hud = playerGui:WaitForChild("SporefallGui", 60)
	local col = hud and hud:WaitForChild("RightColumn", 60)
	if not col then
		return
	end
	local ROW_H, PANEL_H = 28, 112
	local row = Instance.new("Frame")
	row.Name = "SoundRow"
	row.BackgroundTransparency = 1
	row.Size = UDim2.new(1, 0, 0, ROW_H)
	row.LayoutOrder = 60
	row.Parent = col

	local function styled(inst: GuiObject)
		inst.BackgroundColor3 = PANEL
		inst.BackgroundTransparency = 0.15
		inst.BorderSizePixel = 0
		corner(inst, UDim.new(0, 6))
		local st = Instance.new("UIStroke")
		st.Color = ACCENT
		st.Thickness = 1.2
		st.Transparency = 0.3
		st.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
		st.Parent = inst
	end
	local function button(parent: Instance, text: string, w: number): TextButton
		local b = Instance.new("TextButton")
		b.AutoButtonColor = true
		b.FontFace = FONT
		b.TextSize = 12
		b.TextColor3 = TEXT
		b.Text = text
		b.Size = UDim2.fromOffset(w, 24)
		styled(b)
		b.Parent = parent
		return b
	end

	local toggle = button(row, "SOUND", 86)
	toggle.Name = "SoundButton"
	toggle.AnchorPoint = Vector2.new(1, 0)
	toggle.Position = UDim2.new(1, 0, 0, 2)

	local panel = Instance.new("Frame")
	panel.Name = "SoundPanel"
	panel.AnchorPoint = Vector2.new(1, 0)
	panel.Position = UDim2.new(1, 0, 0, ROW_H + 4)
	panel.Size = UDim2.fromOffset(230, PANEL_H - 8)
	panel.Visible = false
	panel.Active = true
	styled(panel)
	panel.Parent = row

	local function volumeRow(y: number, title: string, attr: string)
		local cap = Instance.new("TextLabel")
		cap.BackgroundTransparency = 1
		cap.FontFace = FONT
		cap.TextSize = 12
		cap.TextColor3 = MUTED
		cap.TextXAlignment = Enum.TextXAlignment.Left
		cap.Text = title
		cap.Position = UDim2.fromOffset(12, y)
		cap.Size = UDim2.fromOffset(70, 24)
		cap.Parent = panel
		local minus = button(panel, "-", 28)
		minus.Position = UDim2.fromOffset(92, y)
		local val = Instance.new("TextLabel")
		val.BackgroundTransparency = 1
		val.FontFace = FONT
		val.TextSize = 13
		val.TextColor3 = TEXT
		val.Position = UDim2.fromOffset(124, y)
		val.Size = UDim2.fromOffset(52, 24)
		val.Parent = panel
		local plus = button(panel, "+", 28)
		plus.Position = UDim2.fromOffset(180, y)
		local function refresh()
			val.Text = string.format("%d%%", math.floor(SoundLogic.clamp01(localPlayer:GetAttribute(attr), 0) * 100 + 0.5))
		end
		refresh()
		localPlayer:GetAttributeChangedSignal(attr):Connect(refresh)
		local function step(d: number)
			local v = SoundLogic.clamp01(localPlayer:GetAttribute(attr), 0.5)
			localPlayer:SetAttribute(attr, SoundLogic.stepVolume(v, d))
		end
		minus.Activated:Connect(function()
			step(-0.1)
		end)
		plus.Activated:Connect(function()
			step(0.1)
		end)
	end
	volumeRow(8, "SFX", ATTR_SFX)
	volumeRow(38, "MUSIC", ATTR_MUSIC)
	local mute = button(panel, "", 206)
	mute.Position = UDim2.fromOffset(12, 70)
	local function refreshMute()
		mute.Text = if muted() then "UNMUTE ALL" else "MUTE ALL"
		mute.TextColor3 = if muted() then Color3.fromRGB(255, 90, 110) else TEXT
		toggle.Text = if muted() then "SOUND OFF" else "SOUND"
	end
	refreshMute()
	localPlayer:GetAttributeChangedSignal(ATTR_MUTE):Connect(refreshMute)
	mute.Activated:Connect(function()
		localPlayer:SetAttribute(ATTR_MUTE, not muted())
	end)

	toggle.Activated:Connect(function()
		panel.Visible = not panel.Visible
		row.Size = UDim2.new(1, 0, 0, if panel.Visible then ROW_H + PANEL_H else ROW_H)
	end)
end)
