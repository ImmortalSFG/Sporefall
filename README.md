# Sporefall

A Roblox territory-war game: rival fungal colonies spread across a real-world map.
Plant your colony on any land tile, then send a share of your spores into
neutral land or a neighbouring colony to take it over. Spores regrow faster
the more land you hold.

**Phase 1**: single shared grid, land grab, spreading, elimination.

**Phase 2**:
- **Nutrients** (gold): every colony earns `BaseNutrients + NutrientsPerTile * tiles`
  per tick (100 tiles ~ 5/s). Taking a colony's last tile takes all its nutrients.
  Spent on growths (phase 3).
- **Regrowth curve**: spores regrow fastest with a half-full pool and slowly
  near empty or near the cap, so neither hoarding nor dumping everything pays.
- **Slower spread**: an attack takes at most `TilesPerSqrtSpore * sqrt(spores)`
  tiles per tick; tiles cost more (a lone colony covers ~1100 plains tiles in 2 minutes at 1x).
  Enemy tiles always cost more than neutral ones.
- **Wild colonies**: `BotCount` AI colonies with fungal names spawn at match
  start (ids 250 downward), each with a personality (aggressive / greedy / turtle).
  They grab neutral land first, then pick on the weakest neighbour.
- **Leaderboard**: the top 5 colonies by tiles are sent to clients once per second.

**Phase 3** (this code): terrain, game speed, and growths (buildings) plus sea crossing.
- **Growths**: spend nutrients to grow a building on one of your tiles. Building the
  same kind on a tile that already has it upgrades it (up to its max level); another
  kind on an occupied tile is refused, and so is a new growth within 2 tiles of one
  of yours (`GrowthMinSpacing`). Cost: `Config.GrowthCost(kind, ownedLevels)` =
  `baseCost * 1.6 ^ (levels of that kind you already own)`.
  - **Fruiting Body** (1200, max 5): +3000 spore cap and +6 spores/tick regrowth per level.
  - **Chitin Wall** (800, max 5): your tiles within 5 tiles cost an attacker
    `1 + 0.4 * level` times more (on top of terrain defense, total capped at
    `MaxDefenseMul`) and each capture attempt succeeds `1 + 0.2 * level` times less often.
  - **Spore Dock** (1000, max 3): only on a coastal land tile. Lets you send rafts and
    launches Drift Pods (trade).
  - When a tile with a growth is taken, the growth goes to the taker one level lower
    and is destroyed at level 0. Docks never drop below level 1, so taking a dock
    gets you the dock. A colony that leaves loses its growths.
- **Rafts**: send a share of your spores by sea to any land tile that is not yours
  and touches water. The raft leaves from whichever of your docks is nearest by sea
  (A* over water tiles, 8 neighbours, wraps east-west), moves `RaftSpeed` tiles per
  tick, then lands: it takes the landing tile (neutral cost, or enemy cost incl.
  walls; too few spores and the raft is lost) and keeps spreading from that
  beachhead as a normal attack. At most `MaxRaftsPerPlayer` at sea per colony.
- **Trade**: every `TradeIntervalTicks` each dock sends a Drift Pod to one of the few
  nearest docks of another colony on the same sea (its own other docks if there are
  none). On arrival both owners get `TradeBaseNutrients + TradeNutrientsPerTile *
  path length` (times `1 + 0.5 * (level - 1)` of the sending dock). Pods cannot be
  attacked yet.
- **Wild colonies** spend nutrients on growths by personality (turtles like walls,
  greedy colonies fruiting bodies and docks) and send rafts from a dock when they
  have no land neighbours left or only strong ones.

## Layout

```
default.project.json            Rojo project
src/shared/Config.luau          tuning knobs + colours       -> ReplicatedStorage.Shared.Config
src/shared/Sim.luau             pure deterministic simulation -> ReplicatedStorage.Shared.Sim
src/shared/Bots.luau            wild colony AI (pure, uses Sim) -> ReplicatedStorage.Shared.Bots
src/shared/WorldMap.luau        generated land/water grid (500x200) -> ReplicatedStorage.Shared.WorldMap
src/server/GameServer.server.luau   authoritative server loop  -> ServerScriptService.Server.GameServer
src/client/MapView.client.luau      map rendering, input, HUD  -> StarterPlayerScripts.Client.MapView
tools/make_worldmap.py          regenerates WorldMap.luau
tests/sim_test.luau             headless Sim test
```

## Quickest start: open the place file

1. Build it: `python tools/make_place.py . sporefall.rbxlx` (or download `sporefall.rbxlx` from the project files).
2. Double-click `sporefall.rbxlx`, or in Studio use **File > Open from File**.
3. **Game Settings > Security**: turn on **Allow Mesh / Image APIs** (publish the place first if it is greyed out).
4. Press **Play**.

## Run in Studio (Rojo)

1. Install Rojo 7 (e.g. `aftman add rojo-rbx/rojo` or `cargo install rojo`) and the Rojo Studio plugin.
2. In this folder: `rojo serve`
3. In Studio, open a new Baseplate, open the Rojo plugin, click **Connect**.
4. **Game Settings > Security**: turn on **Allow Mesh / Image APIs** (EditableImage needs it; the game shows an on-screen message if it is off). Publish the place first if the setting is greyed out.
5. Press **Play**.

### Without Rojo

Create these by hand and paste in each file's contents (names must match):

- `ReplicatedStorage` > Folder `Shared` > ModuleScripts `Config`, `Sim`, `Bots`, `WorldMap`
- `ServerScriptService` > Folder `Server` > Script `GameServer`
- `StarterPlayer > StarterPlayerScripts` > Folder `Client` > LocalScript `MapView`

Then do step 4 above and Play.

## Regenerate the world map

```
pip install global-land-mask numpy pillow tifffile imagecodecs pyshp shapely
python tools/make_worldmap.py                       # 500 x 200 (default)
python tools/make_worldmap.py 600 240               # custom size (EditableImage max is 1024 per side)
python tools/make_worldmap.py --preview /tmp/prev   # also write colors.png / terrain.png
```

`src/shared/WorldMap.luau` holds the land mask (`Runs`), a 90-colour `Palette` with
per-tile `ColorRows`, per-tile `TerrainRows` (w deep ocean, s shallow/coast/lake,
p plains, f forest, j jungle, d desert, t tundra, h hills, m mountains, i ice) and
per-tile countries (`Countries` + `CountryRuns`). The format is documented at the top
of the generated file. Sources, downloaded once into `/tmp/sporefall-worldmap-cache`
(override with `SPOREFALL_WORLDMAP_CACHE`): `global-land-mask` (land vs water),
Natural Earth NE1_50M_SR_W raster (colours and land cover), Natural Earth 10m admin-0
countries, and AWS terrain tiles (terrarium, zoom 4) for elevation and ocean depth.

## Headless test

```
luau tests/sim_test.luau
```

`Sim.luau` and `Bots.luau` use no Roblox APIs, so they run in the standalone
`luau` CLI. The test also runs 40 wild colonies for 2 minutes and prints a
balance summary and the average tick time, checks growths (build, upgrade,
refusals, capture), walls slowing a front, a raft from Brittany to New York,
trade between Brest and Lisbon, and 5 minutes of bots with growths, rafts and
trade for determinism and tick time.

## Controls

| Input | Action |
|---|---|
| Left click land | Plant your colony (first click), then spread into the clicked neighbour |
| 1 / 2 / 3 / 4 or the bottom buttons | Pick how many of your spores to send (10 / 25 / 50 / 100 %) |
| Mouse wheel | Zoom around the cursor |
| Right drag | Pan |

## Tuning (src/shared/Config.luau)

- `TickSeconds` – sim step (0.2 = 5 ticks/s)
- `StartSpores`, `SpawnRadius` – starting state
- `BaseSporeCap`, `SporeCapPerTile` – max spores; more land, bigger cap
- `RegrowthRate`, `RegrowthFloor`, `MinRegrowth` – peak regrowth per tick (share of the cap, at a half-full pool), the floor near empty, and the minimum
- `NeutralTileCost` – spores per neutral tile
- `EnemyCostPerDensity`, `EnemyMinCostFactor`, `DefenderLossShare` – cost of taking enemy land (at least `EnemyMinCostFactor` x neutral) and how much it hurts the defender
- `BorderShareTakenPerTick`, `TilesPerSqrtSpore`, `MinTilesPerTick` – spread speed (share of the front, capped by sqrt of the attack's spores)
- `StartNutrients`, `BaseNutrients`, `NutrientsPerTile` – nutrient income per tick
- `BotCount`, `BotMinSpawnDistance`, `BotThinkTicks`, `BotBorderSamples` – wild colonies: how many, spawn spacing, how often each decides, how many owned tiles it samples to find neighbours
- `BotMinCountryTiles` – a country needs this many land tiles to get its own wild colony, named after it (biggest countries first; extra colonies in big countries get names like "North Russia", then fungal names)
- `Terrain` – per terrain letter (`p` plains, `f` forest, `j` jungle, `d` desert, `t` tundra, `h` hills, `m` mountains, `i` ice, `s`/`w` water): `name` (tooltip), `speed` (chance per tick that a front tile is taken; neutral tiles also cost `NeutralTileCost / speed`) and `defense` (enemy tiles cost `defense / sqrt(speed)` times more). Mountains (speed 0.3, defense 1.8) slow a front to a crawl, so colonies flow around the Alps and Himalaya
- `SpeedOptions`, `DefaultSpeed` – game speed multipliers (1x, 2x, 3x, 5x); the server runs ticks `TickSeconds / speed` apart
- `GrowthOrder`, `Growths` – growth kinds (`baseCost`, `maxLevel`, and per kind: `capPerLevel` / `regrowthPerLevel`; `radius` / `defensePerLevel` / `slowPerLevel`; `coastal` / `keepOnCapture` / `tradePerLevel`); `GrowthCostGrowth` (cost x per owned level), `GrowthMinSpacing`, `MaxDefenseMul`
- `RaftSpeed`, `MaxRaftsPerPlayer`, `RaftMaxSearch`, `BotRaftMaxSearch`, `SeaPathWeight` – rafts and sea pathfinding (A* node caps; heuristic weight > 1 trades a little path length for a lot of speed)
- `TradeIntervalTicks`, `TradeSpeed`, `TradeBaseNutrients`, `TradeNutrientsPerTile`, `MaxTradePods`, `TradeMaxSearch`, `TradePathfindsPerTick` – Drift Pods (routes are cached; at most this many new route searches per tick)
- `SendPresets`, `DefaultSend` – the % buttons
- `MaxPlayers` – colony ids 1..250
- `WaterColor`, `NeutralColor`, `PlayerColors`, `InteriorDim` – look

## Networking notes

All in `ReplicatedStorage.SporefallNet`: `GetSnapshot` (full grid on join),
`TileDelta` (changed tiles each tick, 5 bytes per tile), `Stats` (your
numbers), `Action` (your clicks; validated and rate-limited to 10/s).

`Stats` args: `spores, cap, tiles, sporesInFlight, spawned, alive, id,
nutrients, colonies, speed`. `colonies` is the top 5 as `{ {id, name, tiles} }`,
sent about once per second and `nil` otherwise; `speed` is the current game
speed. Stats and `TileDelta` go out once per server frame that ran at least one
tick (a delta may cover several ticks at high speed).

`GetSnapshot` returns `width, height, ownerBuffer, yourId, tickCount, growths`
(`growths` as in the `Growths` remote below).

`Growths`: fired to everyone whenever any growth is built, upgraded, captured
or removed (and to each player on join) with the full list
`{ {tile, kind, level, owner} }`, `kind` one of `GrowthOrder`.

`Rafts`: fired to everyone once per server frame while any raft or Drift Pod is
at sea, then once with an empty list when the last one arrives:
`{ {id, owner, x, y, kind, spores} }` with `kind` `"raft"` or `"trade"`,
`spores` only on rafts, and `x, y` in tile coordinates (tile centre = index +
0.5), interpolated along the path (also between ticks).

`Action` kinds: `("spawn", tile)`, `("attack", tile, share)`,
`("build", tile, kindIndex)` (index into `GrowthOrder`; upgrades if the tile
already has that kind), `("raft", tile, share)`, and
`("speed", value)` where `value` must be one of `SpeedOptions` (any player may
change it for now; phase 5 multiplayer should make it host-only or a vote).
