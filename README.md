# Sporefall

A Roblox territory-war game: rival fungal colonies spread across a real-world map.
Plant your colony on any land tile, then send a share of your spores into
neutral land or a neighbouring colony to take it over. Spores regrow faster
the more land you hold.

**Phase 1** (this code): single shared grid, land grab, spreading, elimination.

## Layout

```
default.project.json            Rojo project
src/shared/Config.luau          tuning knobs + colours       -> ReplicatedStorage.Shared.Config
src/shared/Sim.luau             pure deterministic simulation -> ReplicatedStorage.Shared.Sim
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

- `ReplicatedStorage` > Folder `Shared` > ModuleScripts `Config`, `Sim`, `WorldMap`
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

`Sim.luau` uses no Roblox APIs, so it runs in the standalone `luau` CLI.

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
- `RegrowthRate`, `MinRegrowth` – how fast spores regrow toward the cap
- `NeutralTileCost` – spores per neutral tile
- `EnemyCostPerDensity`, `DefenderLossShare` – cost of taking enemy land and how much it hurts the defender
- `BorderShareTakenPerTick`, `MinTilesPerTick` – spread speed
- `SendPresets`, `DefaultSend` – the % buttons
- `MaxPlayers` – colony ids 1..250
- `WaterColor`, `NeutralColor`, `PlayerColors`, `InteriorDim` – look

## Networking notes

All in `ReplicatedStorage.SporefallNet`: `GetSnapshot` (full grid on join),
`TileDelta` (changed tiles each tick, 5 bytes per tile), `Stats` (your
numbers), `Action` (your clicks; validated and rate-limited to 10/s).
