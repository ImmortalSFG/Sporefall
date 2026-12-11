--!strict
-- Sporefall tuning knobs. Shared by the server sim and the client view.

local Config = {
	TickSeconds = 0.2, -- simulation tick length (5 ticks per second)
	Seed = 12345, -- change per match for different bot/spread randomness

	-- Spawning
	SpawnRadius = 2, -- tiles claimed around your first click
	StartSpores = 500,

	-- Spores (troops)
	BaseSporeCap = 1000,
	SporeCapPerTile = 25,
	RegrowthRate = 0.004, -- peak regrowth per tick as a share of the cap (reached at a half-full pool)
	MinRegrowth = 1,

	-- Spreading (attacks)
	NeutralTileCost = 8, -- spores spent per neutral tile taken
	EnemyCostPerDensity = 1.2, -- cost per enemy tile = this * defender spores per tile
	DefenderLossShare = 0.6, -- defender loses this share of the attacker's cost per tile
	BorderShareTakenPerTick = 0.15, -- share of the current front that flips each tick (see TilesPerSqrtSpore)
	MinTilesPerTick = 2,
	SendPresets = { 0.1, 0.25, 0.5, 1.0 }, -- the % buttons on the HUD
	DefaultSend = 0.25,

	-- Phase 2: economy, regrowth shape, spread cap, wild colonies
	StartNutrients = 0,
	BaseNutrients = 0.05, -- nutrients per tick for any living colony
	NutrientsPerTile = 0.01, -- per tile per tick: 100 tiles ~ 5 nutrients/s at 5 ticks/s
	RegrowthFloor = 0.2, -- regrowth near an empty pool is at least this share of the peak
	TilesPerSqrtSpore = 0.5, -- an attack takes at most this * sqrt(its spores) tiles per tick
	EnemyMinCostFactor = 1.5, -- an enemy tile costs at least this * NeutralTileCost
	BotCount = 40, -- wild colonies spawned at match start (ids MaxPlayers downward)
	BotMinSpawnDistance = 25, -- tiles between wild colony spawns (relaxed if the map is crowded)
	BotThinkTicks = 10, -- each bot decides about this often (staggered, jittered)
	BotBorderSamples = 48, -- owned tiles sampled per decision to find neighbours
	BotMinCountryTiles = 30, -- a country needs this many land tiles to get its own wild colony

	-- Phase 3: terrain and game speed
	-- speed: chance per attempt that a front tile is taken (1 = always), and
	-- neutral tiles cost NeutralTileCost / speed. Enemy tiles cost
	-- tileCost * defense / sqrt(speed). `name` is shown in the client tooltip.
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
	GrowthOrder = { "fruiting", "wall", "dock" }, -- kindIndex for Action("build", tile, kindIndex)
	Growths = {
		fruiting = {
			name = "Fruiting Body",
			baseCost = 1200,
			maxLevel = 5,
			capPerLevel = 3000, -- + spore cap per level
			regrowthPerLevel = 6, -- + spores per tick per level (while below the cap)
		},
		wall = {
			name = "Chitin Wall",
			baseCost = 800,
			maxLevel = 5,
			radius = 5, -- own tiles within this many tiles are defended
			defensePerLevel = 0.4, -- enemy cost x (1 + this * level)
			slowPerLevel = 0.2, -- enemy capture chance / (1 + this * level)
		},
		dock = {
			name = "Spore Dock",
			baseCost = 1000,
			maxLevel = 3,
			coastal = true, -- land tile touching water (4 neighbours)
			keepOnCapture = true, -- taking the tile takes the dock (level - 1, but at least 1)
			tradePerLevel = 0.5, -- trade value x (1 + this * (level - 1))
		},
	},
	GrowthCostGrowth = 1.6, -- cost = baseCost * this ^ (levels of that kind you own)
	GrowthMinSpacing = 2, -- no two of your growths within this many tiles (Chebyshev)
	MaxDefenseMul = 5, -- cap on terrain defense x wall defense for enemy tile cost
	RaftSpeed = 1.5, -- tiles per tick
	MaxRaftsPerPlayer = 3,
	RaftMaxSearch = 40000, -- A* node cap for a raft path
	BotRaftMaxSearch = 6000, -- smaller cap for wild colonies' rafts (they only aim nearby)
	SeaPathWeight = 1.5, -- A* heuristic weight (>1: much faster, paths a little longer than shortest)
	TradeIntervalTicks = 50, -- each dock may launch a Drift Pod this often
	TradeSpeed = 2, -- tiles per tick
	TradeBaseNutrients = 10, -- each owner gets this + TradeNutrientsPerTile * path length on arrival
	TradeNutrientsPerTile = 0.4,
	MaxTradePods = 40, -- active Drift Pods on the whole map
	TradeMaxSearch = 8000, -- A* node cap for a trade route (routes are cached; longer ones are skipped)
	TradePathfindsPerTick = 1, -- new (uncached) trade routes searched per tick

	MaxPlayers = 250, -- ids 1..250; 0 = neutral land, 255 = water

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

	-- HUD (R, G, B in 0..255)
	UiPanelColor = { 6, 10, 32 },
	UiPanelTransparency = 0.25,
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

return Config
