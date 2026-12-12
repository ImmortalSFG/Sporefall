--!strict
-- Sporefall tuning knobs. Shared by the server sim and the client view.

local Config = {
	TickSeconds = 0.1, -- simulation tick length (10 ticks per second)
	Seed = 12345, -- change per match for different bot/spread randomness

	-- Spawning
	SpawnRadius = 3, -- tiles claimed around your first click
	StartSpores = 500,

	-- Spores (troops). Map is 1000 x 400: tiles are a quarter of the old
	-- 500 x 200 ones, so per-tile costs and caps are a quarter too.
	BaseSporeCap = 1000,
	SporeCapPerTile = 6.25,
	RegrowthRate = 0.0022, -- peak regrowth per tick as a share of the cap (at RegrowthPeakFill)
	RegrowthPeakFill = 0.45, -- regrowth is fastest with the pool this full (see Sim.regrowthPerTick)
	RegrowthLowWidth = 0.31, -- Gaussian width of the falloff below the peak
	MinRegrowth = 0.5,
	OptimalFill = { low = 0.32, high = 0.6 }, -- recomputed from the curve at the bottom of this file
	-- Thriving (spore pool inside OptimalFill, the green zone): real perks on
	-- top of the peak regrowth there.
	ThriveNutrientBonus = 0.3, -- +30% nutrients from land
	ThriveAttackDiscount = 0.1, -- your attacks cost 10% fewer spores per tile
	ThriveDefenseBonus = 0.15, -- your land costs attackers 15% more spores
	-- Conquest: taking a colony's last tile pays its nutrients plus this bonus.
	ConquestBonusBase = 1000,
	ConquestBonusPerTile = 2, -- per tile at the colony's biggest

	-- Spreading (attacks)
	NeutralTileCost = 2, -- spores spent per neutral tile taken
	EnemyCostPerDensity = 1.2, -- cost per enemy tile = this * defender spores per tile
	DefenderLossShare = 0.6, -- defender loses this share of the attacker's cost per tile
	FrontLayersPerTick = 1, -- the front advances this many tiles (one layer) per tick, budget allowing
	MinTilesPerTick = 2,
	SendPresets = { 0.1, 0.25, 0.5, 1.0 }, -- the % buttons on the HUD
	DefaultSend = 0.25,

	-- Phase 2: economy, regrowth shape, spread cap, wild colonies
	StartNutrients = 0,
	BaseNutrients = 0.025, -- nutrients per tick for any living colony
	NutrientsPerTile = 0.00125, -- per tile per tick: 400 tiles ~ 5 nutrients/s at 10 ticks/s
	RegrowthFloor = 0.1, -- regrowth with an empty pool is this share of the peak
	TilesPerSqrtSpore = 1.0, -- an attack takes at most this * sqrt(its spores) tiles per tick
	EnemyMinCostFactor = 1.5, -- an enemy tile costs at least this * NeutralTileCost
	BotCount = 40, -- at most this many wild colonies at match start (one per country; ids MaxPlayers downward)
	BotMinSpawnDistance = 50, -- tiles between wild colony spawns (relaxed if the map is crowded)
	BotThinkTicks = 20, -- each bot decides about this often (staggered, jittered)
	BotBorderSamples = 64, -- owned tiles sampled per decision to find neighbours
	BotMinCountryTiles = 120, -- a country needs this many land tiles to get a wild colony
	BotRaftRange = 80, -- wild colonies aim rafts at coasts within this many tiles (x; half that in y)

	-- Phase 3: terrain and game speed
	-- speed: how fast a front crosses the tile (1 = one layer per tick; a
	-- tile delays the wave by 1 / speed - 1 ticks, so mountains lag a few
	-- layers behind as a clean band), and neutral tiles cost
	-- NeutralTileCost / speed. Enemy tiles cost tileCost * defense / sqrt(speed).
	-- `name` is shown in the client tooltip.
	Terrain = {
		p = { name = "Plains", speed = 1.0, defense = 1.0 },
		f = { name = "Forest", speed = 0.75, defense = 1.1 },
		j = { name = "Jungle", speed = 0.6, defense = 1.2 },
		d = { name = "Desert", speed = 0.85, defense = 1.0 },
		t = { name = "Tundra", speed = 0.8, defense = 1.0 },
		h = { name = "Hills", speed = 0.55, defense = 1.3 },
		m = { name = "Mountains", speed = 0.3, defense = 1.8 },
		i = { name = "Ice", speed = 0.45, defense = 1.0 },
		s = { name = "Shallow water" },
		w = { name = "Ocean" },
	},
	SpeedOptions = { 1, 2, 3, 5 }, -- game speed multipliers (ticks run TickSeconds / speed apart)
	DefaultSpeed = 1,

	-- Phase 3: growths (buildings), rafts and trade. Costs are in nutrients;
	-- see GrowthCost below (each level of a kind you own makes the next dearer).
	GrowthOrder = { "fruiting", "wall", "dock", "pit", "net", "node" }, -- kindIndex for Action("build", tile, kindIndex)
	Growths = {
		fruiting = {
			name = "Fruiting Body",
			buildSeconds = 8, -- time to build or upgrade (no level cap)
			desc = "Raises your spore cap by 3,000 and adds +30 spores/s per level. Build several to grow a bigger army.",
			baseCost = 1200,
			capPerLevel = 3000, -- + spore cap per level
			regrowthPerLevel = 3, -- + spores per tick per level (while below the cap)
		},
		wall = {
			name = "Chitin Wall",
			buildSeconds = 6, -- time to build or upgrade (no level cap)
			desc = "Your land within 10 tiles costs attackers more spores and slows their front. Put it on borders you need to hold.",
			baseCost = 800,
			radius = 10, -- own tiles within this many tiles are defended
			defensePerLevel = 0.4, -- enemy cost x (1 + this * level)
			slowPerLevel = 0.2, -- enemy front speed / (1 + this * level)
		},
		dock = {
			name = "Spore Dock",
			buildSeconds = 10, -- time to build or upgrade (no level cap)
			desc = "Coast only. Lets you send rafts across water and launches Drift Pods that trade for nutrients with other docks.",
			baseCost = 1000,
			coastal = true, -- land tile touching water (4 neighbours)
			keepOnCapture = true, -- taking the tile takes the dock (level - 1, but at least 1)
			tradePerLevel = 0.5, -- trade value x (1 + this * (level - 1))
		},
		pit = {
			name = "Blight Pit",
			buildSeconds = 15, -- time to build or upgrade (no level cap)
			desc = "Launch site for weapons (Z / X / C). Each level adds a launch slot and reloads a little faster.",
			baseCost = 4000,
			reloadMulPerLevel = 0.85, -- higher levels reload a little faster
		},
		net = {
			name = "Spore Net",
			buildSeconds = 10, -- time to build or upgrade (no level cap)
			desc = "Shoots down enemy weapons flying within 40 tiles: 50% / 70% / 85% chance by level, then reloads.",
			baseCost = 2500,
			radius = 40, -- tiles; fires once at each enemy bomb passing within this range
			interceptChance = { 0.5, 0.7, 0.85 }, -- by level
		},
		node = {
			name = "Hyphal Node",
			buildSeconds = 8, -- time to build or upgrade (no level cap)
			desc = "Grows hyphae (living rails) over your land to your and your allies' buildings within 30 tiles. Sap pulses run along them and pay nutrients on arrival, more when they reach an ally.",
			baseCost = 1500,
			radius = 30, -- links to buildings within this many tiles over your / allied land
		},
	},
	-- Phase 4: superweapons. Launched from a Blight Pit; any tile is a target.
	WeaponOrder = { "wither", "great", "burst" },
	Weapons = {
		wither = {
			name = "Wither Pod",
			cost = 3000,
			radius = 12,
			flightSpeed = 4,
			desc = "A small blast that withers land for about a minute. Nobody can take or build on withered land.",
		},
		great = {
			name = "Great Wither",
			cost = 12000,
			radius = 30,
			flightSpeed = 3,
			destroysGrowths = true,
			desc = "A huge blast that withers land and destroys every building it hits.",
		},
		burst = {
			name = "Spore Burst",
			cost = 20000,
			radius = 9,
			flightSpeed = 3,
			count = 8,
			scatter = 45,
			desc = "Splits into 8 smaller blasts scattered around the target. Hard for Spore Nets to stop.",
		},
	},
	PitReloadTicks = 300, -- a launch slot is busy this long after a launch (30 s at 1x)
	NetReloadTicks = 60, -- a Spore Net reloads this long after firing
	LaunchGraceSeconds = 0, -- no grace: a finished Blight Pit can launch at once
	WitherTicks = 600, -- withered land recovers to neutral after about 60 s
	WitherJitterTicks = 150, -- edge tiles recover first, by up to this much
	WitherSpread = 0, -- extra ragged edge on blasts (tiles)
	WitherSporeLossMul = 1.0, -- victim loses this share of spores per share of tiles lost
	WitherFlatSporesPerTile = 2, -- plus this many spores per own tile in the blast
	GrowthCostGrowth = 1.6, -- cost = baseCost * this ^ (levels of that kind you own)
	GrowthMinSpacing = 4, -- no two of your growths within this many tiles (Chebyshev)
	MaxDefenseMul = 5, -- cap on terrain defense x wall defense for enemy tile cost
	RaftSpeed = 1.5, -- tiles per tick (15 tiles/s at 1x)
	MaxRaftsPerPlayer = 3,
	RaftMaxSearch = 80000, -- A* node cap for a raft path (~2 us per node: Brittany to Japan is ~55k)
	BotRaftMaxSearch = 16000, -- smaller cap for wild colonies' rafts (they only aim nearby)
	RaftLaunchCandidates = 1, -- rafts need no dock: they leave from your coastal tile (on the same water) nearest the landing spot
	SeaPathWeight = 1.5, -- A* heuristic weight (>1: much faster, paths a little longer than shortest)
	TradeIntervalTicks = 100, -- each dock may launch a Drift Pod this often (10 s at 1x)
	TradeSpeed = 2, -- tiles per tick
	TradeBaseNutrients = 10, -- each owner gets this + TradeNutrientsPerTile * path length on arrival
	TradeNutrientsPerTile = 0.2,
	MaxTradePods = 40, -- active Drift Pods on the whole map
	TradeMaxSearch = 12000, -- A* node cap for a trade route (routes are cached; longer ones are skipped)
	TradePathfindsPerTick = 1, -- new (uncached) trade routes searched per tick

	-- Missing genre basics (Extras): recall, aid, spawn shield, emotes, teams
	RecallKeep = 0.8, -- recalling an attack brings back this share of its spores
	ShieldSeconds = 10, -- "fresh sprout" shield after planting: nobody can attack, raft, launch or shoot at you
	AidMinSeconds = 1, -- at most one aid shipment per second per colony
	Emotes = { "👋", "😂", "😡", "🤝", "💀", "🍄", "❤️", "👀", "🔥", "😭" },
	QuickChat = { "Help me!", "Attack %s!", "Truce?", "Thanks!", "Watch out!", "Good game!", "Join me!", "Leave me alone!" },
	QuickChatTargeted = { [2] = true }, -- these lines name a target colony (and mark it for your allies)
	TargetMarkSeconds = 20, -- an "Attack X!" mark stays on X for your allies this long
	EmoteCooldownSeconds = 1.5,
	GameModes = { "Free for all", "2 teams", "3 teams", "4 teams" }, -- Action("mode", index), host only, before play
	TeamNames = { "Red Caps", "Blue Gills", "Gold Morels", "Green Molds" },
	TeamColors = { { 255, 80, 80 }, { 80, 160, 255 }, { 255, 210, 70 }, { 90, 255, 120 } },

	-- Hyphae (Hyphal Node): living rails carrying sap pulses (trade by land)
	HyphaeRelinkTicks = 10, -- links are rebuilt this often
	PulseIntervalTicks = 80, -- each node sends a pulse this often (8 s at 1x)
	PulseSpeed = 1.5, -- tiles per tick
	PulseBaseNutrients = 20, -- paid on arrival: (base + perTile * length) * node level
	PulseNutrientsPerTile = 1,
	PulseAllyBonus = 1.0, -- a pulse to an ally's building pays its owner this share too (and the sender the full value)

	-- Spore warships (Sporeships): built at a Spore Dock, repaired at docks
	ShipOrder = { "sporeship" },
	Ships = {
		sporeship = {
			name = "Sporeship",
			desc = "A fungal warship. Needs a Spore Dock. Loots enemy trade pods for nutrients, escorts your rafts (carrying them and taking the hits), shoots enemy ships, rafts and coastal buildings, and goes home to a dock to heal when hurt. Click it, then click water to send it there.",
			baseCost = 2500, -- x ShipCostGrowth per ship you own
			hp = 1000,
			speed = 1.0, -- tiles per tick
			range = 12, -- shoots and hunts within this many tiles
			huntRange = 24, -- chases trade pods this far from its patrol point
			damage = 90, -- per shot at ships
			buildingDamage = 60, -- per shot at buildings (a building loses a level every BuildingHp)
			raftDamage = 150, -- spores knocked off a raft per shot
			reloadTicks = 10,
			stealShare = 0.8, -- share of a stolen pod's value the ship's owner gets
			repairPerTick = 8,
			retreatShare = 0.35, -- goes home to repair below this share of hp
			patrolRadius = 12,
		},
	},
	ShipCostGrowth = 1.5,
	ShipsPerDockLevel = 2, -- each dock level allows this many ships
	BuildingHp = 300, -- ship damage a building takes per lost level
	DockGuardRange = 8, -- docks shoot enemy ships this close
	DockGuardDamage = 30, -- per dock level, every ShipReloadTicks
	DockRaftRange = 12, -- docks also shoot enemy spore rafts this close ...
	DockRaftDamage = 120, -- ... knocking off this many spores per dock level ...
	DockRaftReloadTicks = 5, -- ... this often (an escorting Sporeship takes the hit instead)
	EscortRange = 40, -- a new raft gets your nearest free Sporeship within this many tiles as escort
	EscortJoinRange = 6, -- within this many tiles the escort picks the raft up at once
	EscortCatchUpSpeed = 2, -- tiles per tick while the escort sails to the raft
	EscortDamageShare = 0.5, -- an escort takes this share of the damage meant for its raft
	ShipPathMaxSearch = 30000,
	ShipScanTicks = 5,
	BotShipChance = 0.15, -- each think, a wild colony with a dock and spare nutrients may build a ship

	-- Phase 6: wild colony difficulty, picked by the host before a match
	-- (Action("difficulty", index)). Knobs: see DIFF_DEFAULTS in Bots.luau.
	BotDifficultyOrder = { "Easy", "Normal", "Hard", "Brutal" },
	BotDefaultDifficulty = 2, -- Normal
	BotShipMaxSearch = 6000, -- A* node cap when a wild colony sends a Sporeship somewhere
	BotLeaderAlarmShare = 0.45, -- a colony holding this share of the land (nearing the 80% win) becomes everyone's target
	BotDifficulties = {
		-- The pre-phase-6 wild colonies: no weapons, simple rafts and ships.
		Easy = {
			thinkMul = 1,
			buildEvery = 3,
			react = 0,
			smart = 0,
			weapons = false,
			maxNets = 0,
			navalSmart = false,
			shipMode = "basic",
			maxShips = 2,
			shipMargin = 2,
			nodes = false,
		},
		Normal = {
			thinkMul = 1,
			buildEvery = 3,
			react = 0.5,
			smart = 0.5,
			weapons = true,
			weaponEvery = 6,
			launchChance = 0.4,
			launchGapSeconds = 90,
			maxPits = 1,
			pitMinTiles = 800,
			reserve = 1.5,
			maxNets = 1,
			navalSmart = true,
			raftCooldownSeconds = 30,
			maxRafts = 1,
			shipMode = "smart",
			maxShips = 2,
			shipMargin = 1.5,
			shipMinTiles = 400,
			nodes = true,
		},
		Hard = {
			thinkMul = 0.8,
			buildEvery = 2,
			react = 0.8,
			smart = 0.8,
			weapons = true,
			weaponEvery = 4,
			launchChance = 0.7,
			launchGapSeconds = 45,
			maxPits = 2,
			pitMinTiles = 500,
			reserve = 1.2,
			maxNets = 2,
			navalSmart = true,
			raftCooldownSeconds = 20,
			maxRafts = 1,
			shipMode = "smart",
			maxShips = 4,
			shipMargin = 1.2,
			shipMinTiles = 300,
			shipRetreat = 0.5,
			nodes = true,
		},
		Brutal = {
			thinkMul = 0.6,
			buildEvery = 2,
			react = 1,
			smart = 1,
			weapons = true,
			weaponEvery = 3,
			launchChance = 1,
			launchGapSeconds = 25,
			maxPits = 3,
			pitMinTiles = 350,
			reserve = 1,
			maxNets = 3,
			navalSmart = true,
			raftCooldownSeconds = 12,
			maxRafts = 2,
			shipMode = "smart",
			maxShips = 6,
			shipMargin = 1,
			shipMinTiles = 200,
			shipRetreat = 0.55,
			nodes = true,
			regrowthBonus = 0.15, -- Brutal only: +15% regrowth
			incomeBonus = 0.15, -- Brutal only: +15% land income
		},
	},

	MaxPlayers = 250, -- ids 1..250; 0 = neutral land, 253 = void map edge, 254 = withered, 255 = water

	-- Maps the host can pick before a match (module names in Shared, made by
	-- tools/make_worldmap.py; continent maps: --region NAME). First = default.
	Maps = {
		{ module = "WorldMap", name = "World" },
		{ module = "MapEurope", name = "Europe" },
		{ module = "MapNorthAmerica", name = "North America" },
		{ module = "MapSouthAmerica", name = "South America" },
		{ module = "MapAfrica", name = "Africa" },
		{ module = "MapAsia", name = "Asia" },
		{ module = "MapOceania", name = "Oceania" },
	},

	-- Phase 5: match flow and Symbiosis pacts
	GerminationSeconds = 30, -- spawn-picking phase at the start of each match (the map is frozen)
	GerminationReadySeconds = 3, -- once every player has planted, start this soon instead
	AutoSpawnDistance = 12, -- players who did not pick get a random spot at least this far from others
	WinLandShare = 0.8, -- a colony holding this share of all land wins
	MatchMaxMinutes = 0, -- unused: holding WinLandShare of the land is the only way a match ends
	EndScreenSeconds = 15, -- the win screen stays this long, then a new match starts
	PactRequestSeconds = 30, -- a Symbiosis request runs out after this long
	ParasiteSeconds = 120, -- breaking a pact marks you a Parasite this long
	ParasiteCostMul = 0.7, -- ... and everyone pays this share of the usual cost for your land
	BetrayerAttackCostMul = 1.5, -- ... and your own attacks cost this much more while marked
	BuildTimeScale = 1, -- multiplies every buildSeconds (0 = instant, used by some tests)
	-- Wild colonies' mood toward each player (-100 hostile .. 100 friendly)
	MoodFriendly = 40, -- at or above: never attacks you, almost always accepts a pact
	MoodHostile = 40, -- at or below minus this: attacks you first, refuses pacts
	MoodAskPact = 25, -- at or above: may ask you for a pact (once a minute at most)
	MoodAttackedPerSecond = 4, -- lost each second you are attacking it
	MoodAlliedPerSecond = 1, -- gained each second in a pact with it
	MoodPactBonus = 30, -- gained when a pact forms
	MoodBetrayalOthers = 15, -- lost by every other wild colony when you break a pact
	MoodDecayPerSecond = 0.5, -- drift back toward 0 otherwise
	BotPactAskSeconds = 60,
	HostOnlySpeed = true,
	-- Flags (cosmetic only, no gameplay effect). Wild colonies fly their country's
	-- flag; players pick a free Sporefall flag, or any country flag with the
	-- World Flags game pass. Set this to the pass id once the game is published
	-- (0 = not set up: only unlocked when testing in Studio).
	FlagPassId = 0, -- only the host (longest in the server) may change the game speed

	-- Map colours (R, G, B in 0..255). The map uses WorldMap.Palette (natural
	-- terrain colours); WaterColor / NeutralColor are only the fallback if the
	-- generated map has no palette. WaterColor also fills the area around the map.
	WaterColor = { 4, 6, 18 }, -- near-black navy
	NeutralColor = { 14, 28, 72 }, -- dim deep blue land
	MapBrightness = 0.9, -- terrain colours are multiplied by this so the neon HUD reads on top
	ColonyInteriorBlend = 0.45, -- colony colour share over the terrain on interior tiles
	ColonyBorderBlend = 0.95, -- colony colour share on border tiles, so territories read clearly
	LocalPlayerColor = { 0, 240, 255 }, -- your own colony is always electric cyan
	PlayerColors = { -- everyone else (no cyans, so yours stays unique)
		{ 255, 50, 170 }, -- hot pink
		{ 170, 90, 255 }, -- violet
		{ 150, 255, 60 }, -- lime
		{ 255, 190, 40 }, -- amber
		{ 255, 100, 60 }, -- neon orange
		{ 240, 60, 255 }, -- magenta
		{ 255, 245, 90 }, -- neon yellow
		{ 60, 255, 150 }, -- neon green
		{ 255, 90, 110 }, -- neon red
		{ 120, 120, 255 }, -- periwinkle
	},

	-- World events (see WorldEvents.luau for the equation). Times are game seconds.
	Rain = {
		Enabled = true,
		FirstAfter = 300, -- first rain warning this long into a match
		IntervalMin = 240, -- then every 240..420 s (random)
		IntervalMax = 420,
		WarnSeconds = 15, -- warning banner before the rain
		RainSeconds = 12, -- spores drain over this long
		SoakSeconds = 20, -- regrowth stays slowed this long after the rain
		-- severity(share) = MaxLoss * min(1, share / FullShare) ^ Power; 0 below SafeShare
		MaxLoss = 0.6,
		FullShare = 0.25,
		Power = 2,
		SafeShare = 0.01,
		NutrientScale = 0.5, -- nutrients lost = severity * this
		LandScale = 0.2, -- land lost = severity * this (outer edge to wilderness)
	},
	-- Hivefall: Robux strike that hits every colony (the buyer too) by the same share.
	Hivefall = {
		Enabled = true,
		ProductId = 0, -- developer product id; 0 = not set up (free in Studio only)
		SporeLoss = 0.5, -- every colony loses this share of its spores (and of its attacks in flight)
		LandLoss = 0.25, -- ... and this share of its land, outer edge first
		WarnSeconds = 10, -- server-wide countdown, with the buyer's name, before impact
		MaxPerMatch = 1,
		MinMatchSeconds = 180, -- locked for the first 3 minutes of a match
		BlockAboveShare = 0.6, -- locked while any colony holds this much land (close to the 80% win)
		PrivateOnly = false, -- true = only in private servers
	},
	-- Phase 6 Frost Season: a cold band sweeps the map (see WorldEvents.luau).
	-- Inside it colonies regrow nothing and taking tiles costs CostMul x spores.
	Frost = {
		Enabled = true,
		FirstAfter = 480, -- first frost warning this long into a match (8 min)
		IntervalMin = 360, -- then every 6..9 min (seeded)
		IntervalMax = 540,
		WarnSeconds = 30, -- warning banner (shows where it will sweep) before the band appears
		WidthMin = 60, -- band width in tiles
		WidthMax = 90,
		DurationMin = 40, -- game seconds the band takes to cross
		DurationMax = 60,
		CostMul = 2, -- spores to take a frozen tile, x normal
		Directions = { "east", "south", "north" }, -- west->east lap, north pole->equator, south pole->equator
		EquatorFrac = 0.507, -- equator row / map height (bundled map: 84 / (84 + 81.6))
		RainGap = 10, -- seconds kept clear between frost and Antifungal Rain
		RefreshSeconds = 0.5, -- how often frozen land shares are recounted
	},

	-- Phase 6: territory skins and border effects (cosmetic only, no gameplay
	-- effect; catalog in src/shared/Skins.luau). Each item can be sold as a game
	-- pass (pass) or a one-time developer product (product, saved in the
	-- SporefallCosmetics DataStore). Fill in the Robux ids once they exist.
	-- In Studio everything is owned; FreeWhenUnset = an item whose ids are both
	-- 0 counts as owned in live games too (turn off once the real ids are in).
	Skins = {
		Enabled = true,
		FreeWhenUnset = true,
		BotsPlain = true, -- wild colonies never wear skins
		Items = {
			stripes = { pass = 0, product = 0 },
			checker = { pass = 0, product = 0 },
			polka = { pass = 0, product = 0 },
			hexnet = { pass = 0, product = 0 },
			waves = { pass = 0, product = 0 },
			camo = { pass = 0, product = 0 },
			stars = { pass = 0, product = 0 },
			zigzag = { pass = 0, product = 0 },
			bricks = { pass = 0, product = 0 },
			herring = { pass = 0, product = 0 },
			scales = { pass = 0, product = 0 },
			weave = { pass = 0, product = 0 },
			argyle = { pass = 0, product = 0 },
			meander = { pass = 0, product = 0 },
			plaid = { pass = 0, product = 0 },
			quatre = { pass = 0, product = 0 },
			rings = { pass = 0, product = 0 },
			tri = { pass = 0, product = 0 },
			jigsaw = { pass = 0, product = 0 },
			grin = { pass = 0, product = 0 },
			skull = { pass = 0, product = 0 },
			heart = { pass = 0, product = 0 },
			crown = { pass = 0, product = 0 },
			dashed = { pass = 0, product = 0 },
			thick = { pass = 0, product = 0 },
			glow = { pass = 0, product = 0 },
			rainbow = { pass = 0, product = 0 },
		},
	},

	-- Phase 6: match replays (src/shared/Replay.luau, ReplayView.client.luau).
	Replay = {
		Enabled = true,
		Interval = 4, -- game seconds between owner-grid snapshots (doubles when thinned)
		KeyEvery = 16, -- every 16th snapshot is a full RLE key; the rest are deltas
		MaxBytes = 4 * 1024 * 1024, -- snapshot budget; past it every other snapshot is dropped
		MaxSnapshots = 480,
		MaxEvents = 1500, -- weapon launches logged per match (other events: up to 2x this)
		TopCount = 5,
		ChunkBytes = 180 * 1024, -- per RemoteFunction reply (Roblox remotes cap payloads)
		GameSecondsPerSecond = 8, -- playback at 1x; the viewer offers 1x / 2x / 4x / 8x
	},

	-- HUD (R, G, B in 0..255)
	UiPanelColor = { 6, 10, 32 },
	UiPanelTransparency = 0.1,
	UiAccentColor = { 0, 240, 255 }, -- neon cyan strokes, selected buttons, title
	UiTextColor = { 220, 250, 255 },
	UiTextStrokeColor = { 0, 60, 160 }, -- deep blue "glow" behind text
	UiDangerColor = { 255, 70, 130 },
	UiGoldColor = { 255, 210, 70 }, -- nutrients
	HoverColor = { 0, 240, 255 }, -- outline around the tile under the mouse
	UiValidColor = { 80, 255, 130 }, -- placement outline / tooltip when a growth can go here
	UiInvalidColor = { 255, 60, 90 }, -- ... and when it cannot
	UiToastSeconds = 2.2, -- how long short messages ("Raft launched") stay up
	GrowthIconMin = 8, -- growth icon size on the map, px (scales with zoom)
	GrowthIconMax = 28,
	UiGoodColor = { 80, 255, 130 }, -- spores/s and the optimal band while growth is near its peak
	UiWarnColor = { 255, 170, 40 }, -- spores/s when the pool is outside the optimal band
	UiMutedColor = { 120, 160, 215 }, -- captions and key hints
	UiReferenceSize = { 1600, 900 }, -- HUD is designed for this screen; UIScale = min(view / this)
	UiScaleMin = 0.75, -- HUD scale limits (1366x768 ~ 0.85, 1920x1080 = 1.2)
	UiScaleMax = 1.5,
}

----------------------------------------------------------------------------
-- Phase 6: sound (Sound.client.luau). Every sound id lives here so they can be
-- swapped for catalog ids ("rbxassetid://123") later. The defaults are sounds
-- that ship with the Roblox client (rbxasset://sounds/...), so they need no upload.
-- Entry: { id, volume, pitch, vary (+- pitch spread), gap (min seconds between
-- plays) } or { seq = { {id, pitch, volume?, delay}, ... }, gap } for layered /
-- arpeggio stingers. Group "Music" for the ambient loops, everything else SFX.
local S = "rbxasset://sounds/"
Config.Sounds = {
	DefaultSfxVolume = 0.7,
	DefaultMusicVolume = 0.35,
	-- UI
	Hover = { id = S .. "clickfast.wav", volume = 0.12, pitch = 1.7, vary = 0.04, gap = 0.06 },
	Click = { id = S .. "button.wav", volume = 0.35, pitch = 1.1, vary = 0.05, gap = 0.04 },
	NoticeGood = { id = S .. "electronicpingshort.wav", volume = 0.18, pitch = 1.45, vary = 0.02, gap = 0.4 },
	NoticeBad = { id = S .. "clickfast.wav", volume = 0.3, pitch = 0.6, vary = 0.03, gap = 0.4 },
	-- Your colony
	Plant = { seq = { { id = S .. "snap.mp3", pitch = 0.8 }, { id = S .. "swoosh.wav", pitch = 1.3, volume = 0.2, delay = 0.03 } }, volume = 0.45, gap = 0.15 },
	AttackSend = { id = S .. "swoosh.wav", volume = 0.35, pitch = 1.1, vary = 0.08, gap = 0.12 },
	Capture = { id = S .. "snap.mp3", volume = 0.18, pitch = 1.35, vary = 0.1, gap = 1.2 },
	CaptureBuilding = { seq = { { id = S .. "snap.mp3", pitch = 1.1 }, { id = S .. "electronicpingshort.wav", pitch = 1.25, volume = 0.3, delay = 0.06 } }, volume = 0.45, gap = 0.5 },
	LostGround = { id = S .. "collide.wav", volume = 0.15, pitch = 0.7, vary = 0.08, gap = 4 },
	Build = { id = S .. "snap.mp3", volume = 0.45, pitch = 1.0, vary = 0.06, gap = 0.1 },
	Grown = { id = S .. "electronicpingshort.wav", volume = 0.2, pitch = 1.6, vary = 0.03, gap = 0.3 },
	Eliminated = { seq = { { id = S .. "bass.mp3", pitch = 0.7 }, { id = S .. "electronicpingshort.wav", pitch = 0.5, volume = 0.3, delay = 0.25 } }, volume = 0.6, gap = 2 },
	-- Weapons and ships
	WeaponLaunch = { id = S .. "Launching rocket.wav", volume = 0.5, pitch = 1.0, vary = 0.06, gap = 0.2 },
	Explosion = { seq = { { id = S .. "bass.mp3", pitch = 0.75 }, { id = S .. "collide.wav", pitch = 0.6, volume = 0.4 } }, volume = 0.6, vary = 0.06, gap = 0.15 },
	Intercept = { seq = { { id = S .. "Rocket shot.wav", pitch = 1.5, volume = 0.35 }, { id = S .. "electronicpingshort.wav", pitch = 1.8, delay = 0.05 } }, volume = 0.35, vary = 0.04, gap = 0.15 },
	HivefallImpact = { seq = { { id = S .. "bass.mp3", pitch = 0.45 }, { id = S .. "Rocket shot.wav", pitch = 0.6, volume = 0.5, delay = 0.05 } }, volume = 0.9, gap = 1 },
	RaftLaunch = { id = S .. "impact_water.mp3", volume = 0.4, pitch = 1.1, vary = 0.08, gap = 0.2 },
	ShipLaunch = { seq = { { id = S .. "impact_water.mp3", pitch = 0.7 }, { id = S .. "bass.mp3", pitch = 1.3, volume = 0.25, delay = 0.1 } }, volume = 0.5, gap = 0.3 },
	ShipHit = { id = S .. "collide.wav", volume = 0.35, pitch = 0.9, vary = 0.1, gap = 0.5 },
	-- Warnings
	Incoming = { seq = { { id = S .. "electronicpingshort.wav", pitch = 0.6 }, { id = S .. "electronicpingshort.wav", pitch = 0.6, delay = 0.18 }, { id = S .. "electronicpingshort.wav", pitch = 0.6, delay = 0.36 } }, volume = 0.45, gap = 1.5 },
	AidIn = { seq = { { id = S .. "electronicpingshort.wav", pitch = 1.5 }, { id = S .. "electronicpingshort.wav", pitch = 1.9, delay = 0.1 } }, volume = 0.3, gap = 1 },
	RainWarn = { seq = { { id = S .. "impact_water.mp3", pitch = 0.5 }, { id = S .. "electronicpingshort.wav", pitch = 0.7, volume = 0.3, delay = 0.2 } }, volume = 0.5, gap = 3 },
	RainStart = { id = S .. "impact_water.mp3", volume = 0.4, pitch = 0.4, gap = 3 },
	HivefallWarn = { seq = { { id = S .. "electronicpingshort.wav", pitch = 0.55 }, { id = S .. "electronicpingshort.wav", pitch = 0.5, delay = 0.35 }, { id = S .. "electronicpingshort.wav", pitch = 0.55, delay = 0.7 }, { id = S .. "electronicpingshort.wav", pitch = 0.5, delay = 1.05 } }, volume = 0.6, gap = 3 },
	-- Symbiosis
	PactRequest = { seq = { { id = S .. "electronicpingshort.wav", pitch = 1.0 }, { id = S .. "electronicpingshort.wav", pitch = 1.25, delay = 0.12 } }, volume = 0.35, gap = 0.8 },
	PactAccept = { seq = { { id = S .. "electronicpingshort.wav", pitch = 1.0 }, { id = S .. "electronicpingshort.wav", pitch = 1.26, delay = 0.1 }, { id = S .. "electronicpingshort.wav", pitch = 1.5, delay = 0.2 } }, volume = 0.35, gap = 0.8 },
	Betrayal = { seq = { { id = S .. "bass.mp3", pitch = 0.6 }, { id = S .. "electronicpingshort.wav", pitch = 0.5, volume = 0.35, delay = 0.15 }, { id = S .. "electronicpingshort.wav", pitch = 0.42, volume = 0.35, delay = 0.35 } }, volume = 0.6, gap = 1 },
	-- Match flow
	Tick = { id = S .. "clickfast.wav", volume = 0.35, pitch = 1.0, gap = 0.3 },
	TickFinal = { id = S .. "electronicpingshort.wav", volume = 0.4, pitch = 1.0, gap = 0.3 },
	Go = { seq = { { id = S .. "electronicpingshort.wav", pitch = 1.5 }, { id = S .. "swoosh.wav", pitch = 0.9, volume = 0.4 } }, volume = 0.5, gap = 2 },
	Win = { seq = { { id = S .. "electronicpingshort.wav", pitch = 1.0 }, { id = S .. "electronicpingshort.wav", pitch = 1.26, delay = 0.14 }, { id = S .. "electronicpingshort.wav", pitch = 1.5, delay = 0.28 }, { id = S .. "electronicpingshort.wav", pitch = 2.0, delay = 0.45 }, { id = S .. "bass.mp3", pitch = 1.0, volume = 0.5, delay = 0.45 } }, volume = 0.55, gap = 5 },
	Lose = { seq = { { id = S .. "bass.mp3", pitch = 0.8 }, { id = S .. "electronicpingshort.wav", pitch = 0.75, delay = 0.2 }, { id = S .. "electronicpingshort.wav", pitch = 0.6, delay = 0.45 }, { id = S .. "electronicpingshort.wav", pitch = 0.5, delay = 0.75 } }, volume = 0.5, gap = 5 },
	CountdownFrom = 5, -- germination ticks over the last this many seconds
	-- Quiet ambient loop per match phase (Music group, cross-faded). Placeholder
	-- loops made from client sounds slowed down; swap for real ambient tracks.
	Ambient = {
		waiting = { id = S .. "impact_water.mp3", volume = 0.1, pitch = 0.3 },
		germination = { id = S .. "impact_water.mp3", volume = 0.12, pitch = 0.4 },
		playing = { id = S .. "bass.mp3", volume = 0.08, pitch = 0.35 },
		ended = { id = S .. "impact_water.mp3", volume = 0.1, pitch = 0.3 },
	},
	AmbientFade = 2.5, -- seconds to cross-fade between phase loops
}

----------------------------------------------------------------------------
-- Phase 7: main menu, parties and matchmaking (src/shared/Lobby.luau,
-- src/server/MenuServer.luau, src/client/Menu.client.luau).
-- Published game: the start place's public servers are menu hubs; Single
-- player and Multiplayer teleport into reserved servers of the SAME place
-- (no second place needed). In Studio and in private (VIP) servers
-- everything runs inside the one server instead.
Config.Lobby = {
	Slots = 8, -- player slots in a matchmade match (humans + stand-in bots); the place's Max Players must be at least this
	FillSeconds = 45, -- a match that is not full after this long starts anyway; bots take the empty slots
	StudioFillSeconds = 12, -- the same in Studio / private servers (matchmaking inside the one server)
	MinHumans = 1,
	MultiDifficulty = 2, -- Normal: wild colonies in matchmade games
	MultiWild = 40, -- wild colonies in matchmade games
	MaxPartySize = 4,
	InviteSeconds = 60,
	MaxRivals = 12, -- single player "rival bots" slider
	WildStep = 5, -- single player "wild colonies" slider step
	SoloDefaults = { difficulty = 2, wild = 40, rivals = 3, speed = 1 }, -- speed = index into SpeedOptions
	QueueEntrySeconds = 60, -- MemoryStore queue entries expire unless refreshed (a crashed hub drops out)
	MatchmakerSeconds = 2, -- how often a hub with queued parties tries to form matches
}

-- Nutrients for the next growth or upgrade of `kind`, given the total levels
-- of that kind the player already owns. Used by the server and the client.
function Config.GrowthCost(kind: string, ownedLevels: number): number
	local g = (Config.Growths :: any)[kind]
	if not g then
		return math.huge
	end
	return math.floor(g.baseCost * Config.GrowthCostGrowth ^ ownedLevels + 0.5)
end

-- Spore fill band (share of the cap) where regrowth is at least ~85% of its
-- peak: the "optimal troops" range the HUD shows. Derived from the curve in
-- Sim.regrowthPerTick (Gaussian below the peak, (1 - d^2)^2 above it).
do
	local peak, width, floor = Config.RegrowthPeakFill, Config.RegrowthLowWidth, Config.RegrowthFloor
	local good = 0.85
	local low = peak - width * math.sqrt(-math.log((good - floor) / (1 - floor)))
	local high = peak + (1 - peak) * math.sqrt(1 - math.sqrt(good))
	Config.OptimalFill = {
		low = math.ceil(low * 100) / 100,
		high = math.floor(high * 100) / 100,
	}
end

return Config
