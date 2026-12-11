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
	RegrowthRate = 0.03, -- share of the gap to the cap regrown per tick, at most
	MinRegrowth = 1,

	-- Spreading (attacks)
	NeutralTileCost = 2, -- spores spent per neutral tile taken
	EnemyCostPerDensity = 1.2, -- cost per enemy tile = this * defender spores per tile
	DefenderLossShare = 0.6, -- defender loses this share of the attacker's cost per tile
	BorderShareTakenPerTick = 0.35, -- share of the current front that flips each tick
	MinTilesPerTick = 2,
	SendPresets = { 0.1, 0.25, 0.5, 1.0 }, -- the % buttons on the HUD
	DefaultSend = 0.25,

	MaxPlayers = 250, -- ids 1..250; 0 = neutral land, 255 = water

	-- Colours (R, G, B in 0..255)
	WaterColor = { 8, 14, 28 },
	NeutralColor = { 46, 58, 44 },
	PlayerColors = {
		{ 120, 255, 160 }, -- spore green
		{ 255, 120, 220 }, -- orchid
		{ 110, 200, 255 }, -- glow blue
		{ 255, 210, 90 }, -- amber
		{ 190, 140, 255 }, -- violet
		{ 255, 140, 100 }, -- ember
		{ 90, 255, 240 }, -- cyan
		{ 230, 255, 110 }, -- lime
	},
	InteriorDim = 0.55, -- interior tiles are drawn at this brightness; border tiles at full colour
}

return Config
