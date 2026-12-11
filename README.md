# Sporefall

A Roblox territory-war game: rival fungal colonies spread across a real-world map.
Plant your colony on any land tile, then send a share of your spores into
neutral land or a neighbouring colony to take it over. Spores regrow faster
the more land you hold.

**Phase 1**: single shared grid, land grab, spreading, elimination.

**Phase 2** (this code):
- **Nutrients** (gold): every colony earns `BaseNutrients + NutrientsPerTile * tiles`
  per tick (100 tiles ~ 5/s). Taking a colony's last tile takes all its nutrients.
  Nothing to spend them on yet (phase 3).
- **Regrowth curve**: spores regrow fastest with a half-full pool and slowly
  near empty or near the cap, so neither hoarding nor dumping everything pays.
- **Slower spread**: an attack takes at most `TilesPerSqrtSpore * sqrt(spores)`
  tiles per tick; tiles cost more (a lone colony covers ~600 tiles in 2 minutes).
  Enemy tiles always cost more than neutral ones.
- **Wild colonies**: `BotCount` AI colonies with fungal names spawn at match
  start (ids 250 downward), each with a personality (aggressive / greedy / turtle).
  They grab neutral land first, then pick on the weakest neighbour.
- **Leaderboard**: the top 5 colonies by tiles are sent to clients once per second.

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
pip install global-land-mask numpy
python tools/make_worldmap.py            # 500 x 200 (default)
python tools/make_worldmap.py 600 240    # custom size (EditableImage max is 1024 per side)
```

## Headless test

```
luau tests/sim_test.luau
```

`Sim.luau` and `Bots.luau` use no Roblox APIs, so they run in the standalone
`luau` CLI. The test also runs 40 wild colonies for 2 minutes and prints a
balance summary and the average tick time.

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
- `SendPresets`, `DefaultSend` – the % buttons
- `MaxPlayers` – colony ids 1..250
- `WaterColor`, `NeutralColor`, `PlayerColors`, `InteriorDim` – look

## Networking notes

All in `ReplicatedStorage.SporefallNet`: `GetSnapshot` (full grid on join),
`TileDelta` (changed tiles each tick, 5 bytes per tile), `Stats` (your
numbers), `Action` (your clicks; validated and rate-limited to 10/s).

`Stats` args: `spores, cap, tiles, sporesInFlight, spawned, alive, id,
nutrients, colonies`. `colonies` is the top 5 as `{ {id, name, tiles} }`, sent
once per second and `nil` on other ticks.
