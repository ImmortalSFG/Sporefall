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
	RegrowthRate = 0.003, -- peak regrowth per tick as a share of the cap (reached at a half-full pool)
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

	MaxPlayers = 250, -- ids 1..250; 0 = neutral land, 255 = water

	-- Colours (R, G, B in 0..255): dark retro neon blue theme
	WaterColor = { 4, 6, 18 }, -- near-black navy
	WaterGridColor = { 10, 18, 44 }, -- faint retro grid lines drawn over the water
	WaterGridSpacing = 10, -- every Nth row/column of water tiles is a grid line
	NeutralColor = { 14, 28, 72 }, -- dim deep blue land
	CoastColor = { 40, 200, 255 }, -- glowing cyan edge on neutral land next to water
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
	InteriorDim = 0.5, -- interior tiles are drawn at this brightness; border tiles at full colour

	-- HUD (R, G, B in 0..255)
	UiPanelColor = { 6, 10, 32 },
	UiPanelTransparency = 0.25,
	UiAccentColor = { 0, 240, 255 }, -- neon cyan strokes, selected buttons, title
	UiTextColor = { 220, 250, 255 },
	UiTextStrokeColor = { 0, 60, 160 }, -- deep blue "glow" behind text
	UiDangerColor = { 255, 70, 130 },
	UiGoldColor = { 255, 210, 70 }, -- nutrients
	HoverColor = { 0, 240, 255 }, -- outline around the tile under the mouse
}

return Config
