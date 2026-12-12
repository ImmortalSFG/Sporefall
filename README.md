# Sporefall

A Roblox territory-war game: rival fungal colonies spread across a real-world map.
Plant your colony on any land tile, then send a share of your spores into
neutral land or a neighbouring colony to take it over. Spores regrow faster
the more land you hold.

**Phase 1**: single shared grid, land grab, spreading, elimination.

**Phase 2**:
- **Nutrients** (gold): every colony earns `BaseNutrients + NutrientsPerTile * tiles`
  per tick (400 tiles ~ 5/s). Taking a colony's last tile takes all its nutrients.
  Spent on growths (phase 3).
- **Optimal spores** (regrowth curve, `Sim.regrowthPerTick(config, spores, cap, bonus)`):
  spores regrow fastest at `RegrowthPeakFill` (45%) of the cap and fall off on both
  sides: ~27% of the peak at 5% full (21% when empty), ~35% at 80%, ~3% at 95% and
  nothing at the cap. `Config.OptimalFill = { low = 0.32, high = 0.6 }` is the band
  where growth is at least ~85% of the peak (computed from the curve; the HUD shows it).
  So hoarding at the cap and dumping everything both slow you down.
- **Smooth spread**: each attack's front is a wave, not a random pick. Front tiles
  are queued by "wave time" (distance from where the wave started plus terrain
  delays) and taken a whole layer per tick (`FrontLayersPerTick`), so the border
  advances as a clean, round band. The per-tick budget is
  `max(MinTilesPerTick, TilesPerSqrtSpore * sqrt(spores in the attack))`; when it
  runs out mid-layer the rest of the layer goes first next tick, nearest the
  clicked tile first. A lone colony covers ~4000 tiles of real terrain in 2 minutes
  at 1x (~6000 on all-plains land). Enemy tiles always cost more than neutral ones.
- **Wild colonies**: up to `BotCount` AI colonies spawn at match start (ids 250
  downward), at most one per country, each named exactly after its country and
  started inside it (biggest countries with at least `BotMinCountryTiles` land tiles
  first; fewer if fewer countries qualify). Each has a personality (aggressive /
  greedy / turtle). They grab neutral land first, then pick on the weakest neighbour.
  Players are named by their Roblox username (`Player.Name`).
- **Leaderboard**: the top 5 colonies by tiles are sent to clients once per second.

**Phase 3** (this code): terrain, game speed, and growths (buildings) plus sea crossing.
- **Growths**: spend nutrients to grow a building on one of your tiles. Building the
  same kind on a tile that already has it upgrades it (up to its max level); another
  kind on an occupied tile is refused, and so is a new growth within 4 tiles of one
  of yours (`GrowthMinSpacing`). Cost: `Config.GrowthCost(kind, ownedLevels)` =
  `baseCost * 1.6 ^ (levels of that kind you already own)`.
  - **Fruiting Body** (1200, max 5): +3000 spore cap and +3 spores/tick (30/s) regrowth per level.
  - **Chitin Wall** (800, max 5): your tiles within 10 tiles cost an attacker
    `1 + 0.4 * level` times more (on top of terrain defense, total capped at
    `MaxDefenseMul`) and the attacking wave crosses them `1 + 0.2 * level` times slower.
  - **Spore Dock** (1000, max 3): only on a coastal land tile (sea, lake or river
    bank). Launches Drift Pods (trade). Rafts do not need one.
  - When a tile with a growth is taken, the growth goes to the taker one level lower
    and is destroyed at level 0. Docks never drop below level 1, so taking a dock
    gets you the dock. A colony that leaves loses its growths.
- **Map**: 1000 x 460 square tiles from 84 N to 81.6 S, so Antarctica (unclaimed, no
  colony) is in. Major rivers (Natural Earth scalerank 1-4: Amazon, Nile, Mississippi,
  Rhine, Danube, Volga, Yangtze, ...) are one-tile water lines, drawn deeper blue.
  Rivers are water: land attacks cannot cross them, rafts can (they sail up and down
  rivers to the sea), and docks fit on their banks. A spawn only claims land it can
  reach over land, so spawning on a river bank stays on that bank.
- **Continent maps**: besides the world map, the host can pick Europe, North America,
  South America, Africa, Asia or Oceania (MAP picker under the banner before a match, or
  on the win screen for the next one; `Config.Maps`). They are 4-5x more detailed
  (820-960 tiles wide, about 530k-600k tiles each, tiles shrunk east-west by cos(latitude)
  so shapes look right), use the 10m Natural Earth rivers up to scalerank 5 (Elbe, Loire,
  Vistula, Ebro, ...) and get one wild colony per country on them. They don't wrap
  east-west: `Wrap = false` makes Sim turn column 0 into void (owner 253), which nobody can
  own, cross, sail or target. When the map changes, every client script restarts on the new
  map (MapView watches ReplicatedStorage's `SporefallMap` attribute). Generate one with
  `python tools/make_worldmap.py --region europe` (regions: europe, northamerica,
  southamerica, africa, asia, oceania; about 5 minutes each). Each module is about 1.2 MB
  of source, all replicated to clients; only the chosen one is required.
- **Rafts**: send a share of your spores by sea to any land tile that is not yours
  and touches water (left click across water, or NAVAL INVASION in the right-click
  menu; right click works on wild coasts too). No dock needed: the raft leaves from
  your coastal tile on the same water that is closest to the landing spot
  (`RaftLaunchCandidates` = 1; A* over water tiles, 8 neighbours, wraps east-west), moves `RaftSpeed` tiles per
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
src/shared/WorldMap.luau        generated land/water grid (1000x460) -> ReplicatedStorage.Shared.WorldMap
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
python tools/make_worldmap.py 1000 460              # the shipped map (1000 x 460, ~138k land tiles, 183 countries, rivers, Antarctica)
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
`luau` CLI. Time-based checks are written in seconds (ticks = seconds / `TickSeconds`).
The test also runs 40 wild colonies for 2 minutes and prints a
balance summary and the average tick time (must stay under 10 ms; ~0.3-1 ms on the
1000 x 460 map), checks the regrowth curve against `OptimalFill`, that a wave on flat
land stays a solid round band, one-bot-per-country names, the names map, the RLE
snapshot round-trip, growths (build, upgrade,
refusals, capture), walls slowing a front, a raft from Brittany to New York,
trade between Brest and Lisbon, and 5 minutes of bots with growths, rafts and
trade for determinism and tick time.

## Controls

| Input | Action |
|---|---|
| Left click land | Plant your colony (first click), then spread into the clicked land. Clicking a pocket you fully surround annexes it at once |
| 1 / 2 / 3 / 4 / 5 | Place Fruiting Body / Chitin Wall / Spore Dock / Blight Pit / Spore Net (placement stays on so several can build at once; Esc, right click or the same key stops) |
| 6 / 7 / 8 / 9 or the bottom buttons | Pick how many of your spores to send (10 / 25 / 50 / 100 %) |
| Z / X / C | Aim Wither Pod / Great Wither / Spore Burst |
| W A S D or arrow keys | Move the camera |
| , / . | Game speed down / up (host only on live servers) |
| B | Grow a Sporeship at your dock nearest the mouse (needs a Spore Dock) |
| Click your Sporeship, then click water | Send it there to patrol (Esc lets go) |
| G | Emotes and quick chat |
| P or the SYMBIOSIS button | Open the Symbiosis panel (pacts) |
| F or the FLAG button | Choose your flag |
| Q / E | Zoom in / out (held) |
| Click a colony | Open its info panel (and attack it, as before) |
| Hover a build / weapon button | What it does |
| Mouse wheel | Zoom around the cursor |
| Right drag | Pan |

## Tuning (src/shared/Config.luau)

- `TickSeconds` – sim step (0.1 = 10 ticks/s). Every per-tick number below is tuned for 10 ticks/s on the 1000 x 460 map
- `StartSpores`, `SpawnRadius` – starting state
- `BaseSporeCap`, `SporeCapPerTile` – max spores; more land, bigger cap
- `RegrowthRate`, `RegrowthPeakFill`, `RegrowthLowWidth`, `RegrowthFloor`, `MinRegrowth` – regrowth curve: peak per tick (share of the cap; 0.0022 = 2.2%/s), the fill where it peaks, the width of the falloff below it, the share of the peak with an empty pool, and the minimum per tick
- `OptimalFill` – `{ low, high }`, the fill band where regrowth is >= ~85% of its peak (derived from the curve at the bottom of Config; for the HUD)
- `NeutralTileCost` – spores per neutral tile
- `EnemyCostPerDensity`, `EnemyMinCostFactor`, `DefenderLossShare` – cost of taking enemy land (at least `EnemyMinCostFactor` x neutral) and how much it hurts the defender
- `FrontLayersPerTick`, `TilesPerSqrtSpore`, `MinTilesPerTick` – spread speed (layers the wave advances per tick, capped at `TilesPerSqrtSpore * sqrt(spores)` tiles per tick)
- `StartNutrients`, `BaseNutrients`, `NutrientsPerTile` – nutrient income per tick
- `BotCount`, `BotMinSpawnDistance`, `BotThinkTicks`, `BotBorderSamples`, `BotRaftRange` – wild colonies: the most to spawn, spawn spacing, how often each decides, how many owned tiles it samples to find neighbours, how far it aims rafts
- `BotMinCountryTiles` – a country needs this many land tiles to get a wild colony (one per country, named exactly after it, biggest countries first)
- `Terrain` – per terrain letter (`p` plains, `f` forest, `j` jungle, `d` desert, `t` tundra, `h` hills, `m` mountains, `i` ice, `s`/`w` water): `name` (tooltip), `speed` (how fast a front crosses the tile: each tile delays the wave by `1 / speed - 1` ticks, so rough land lags behind as a clean band; neutral tiles also cost `NeutralTileCost / speed`) and `defense` (enemy tiles cost `defense / sqrt(speed)` times more). Mountains (speed 0.3, defense 1.8) slow a front to a crawl, so colonies flow around the Alps and Himalaya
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
numbers), `Names` (colony names), `Action` (your clicks; validated and
rate-limited to 10/s, rafts also to 1/s with a burst of 3).

`Stats` args: `spores, cap, tiles, sporesInFlight, spawned, alive, id,
nutrients, colonies, speed, sporesPerSecond, nutrientsPerSecond`. `colonies` is
the top 5 as `{ {id, name, tiles} }`, sent about once per second and `nil`
otherwise; `speed` is the current game speed. `sporesPerSecond` (11) is the net
regrowth right now (regrowth, never past the cap; 0 when full) and
`nutrientsPerSecond` (12) the land income (trade pods come on top), both per
real second at the current game speed, as unrounded numbers. Stats and
`TileDelta` go out once per server frame that ran at least one tick (a delta
may cover several ticks at high speed).

`GetSnapshot` returns `width, height, ownerRLE, yourId, tickCount, growths, names`.
`ownerRLE` is the owner grid run-length encoded: a buffer of 5-byte records,
`u8 owner` then `u32 runLength` (little-endian, at offsets `k*5` and `k*5+1`),
row-major from tile 0; the runs add up to `width * height` (~30 KB instead of
400 KB). `Sim.decodeRLE(ownerRLE, width * height)` turns it back into the raw
u8-per-tile grid. `growths` is as in the `Growths` remote below, `names` as in `Names`.

`Names`: fired to everyone whenever a colony joins or leaves with
`{ [tostring(id)] = name }` for every current colony (string keys so the table
survives remotes). Players are named by their Roblox username, wild colonies by
their country.

`Growths`: fired to everyone whenever any growth is built, upgraded, captured
or removed (and to each player on join) with the full list
`{ {tile, kind, level, owner} }`, `kind` one of `GrowthOrder`.

`Rafts`: fired to everyone at most 10 times a second while any raft or Drift Pod is
at sea, then once with an empty list when the last one arrives (clients should
interpolate between updates):
`{ {id, owner, x, y, kind, spores} }` with `kind` `"raft"` or `"trade"`,
`spores` only on rafts, and `x, y` in tile coordinates (tile centre = index +
0.5), interpolated along the path (also between ticks).

`Action` kinds: `("spawn", tile)`, `("attack", tile, share)`,
`("build", tile, kindIndex)` (index into `GrowthOrder`; upgrades if the tile
already has that kind), `("raft", tile, share)`, and
`("speed", value)` where `value` must be one of `SpeedOptions` (only the host,
the player longest in the server, unless `HostOnlySpeed = false`; anyone in Studio),
and `("pact", colonyId, op)` with op 1 = request / accept, 2 = decline, 3 = break.
During germination only `spawn` is accepted (a second spawn moves your colony);
on the win screen nothing is.

## Phase 4: superweapons

- **Blight Pit** (build key R): launch site, one launch slot per level. **Spore Net** (T): fires once at each enemy bomb passing within its radius (50/70/85% by level), then reloads.
- Weapons (bottom-right panel, keys Z / X / C, nutrients): **Wither Pod** (small blast), **Great Wither** (large blast, destroys growths), **Spore Burst** (splits into 8 scattered blasts). Locked for the first `LaunchGraceSeconds` (90 s) of a match.
- Blasts turn land into **wilderness** (neutral land): its buildings are destroyed and anyone can spread back into it. (Before batch 5 it became withered land, owner code 254, which nobody could enter for a while.)
- `Action("launch", tile, weaponIndex)`; remotes `Bombs` (list of `{id, owner, kind, sx, sy, tx, ty, t}`, ≤10/s) and `Blasts` (`{x, y, radius, kind, intercepted}` per blast).
- Tests: `luau tests/weapons_test.luau`. Bots don't use weapons yet.

## Phase 5: multiplayer match flow and Symbiosis

- **Rounds** (`GameServer`): `waiting` (empty server) -> `germination` (`GerminationSeconds`,
  30 s: the map is frozen and everyone picks a spot; clicking open land again moves your
  colony; ends `GerminationReadySeconds` after every player has planted; anyone who did
  not pick is planted at a random spot, `Match.autoSpawnTile`) -> `playing` -> `ended`
  (win screen for `EndScreenSeconds`) -> a fresh world and wild colonies, same players.
  Players who join mid-match can still plant a colony.
- **Winning** (`src/shared/Match.luau`, checked once a second): a colony holds
  `WinLandShare` (80%) of all land; or it is the last colony alive; or every colony
  left is in Symbiosis with every other (they win together); or every player colony
  was wiped out (the biggest colony wins); or `MatchMaxMinutes` ran out (biggest wins).
  The win screen shows the top 10 and every player.
- **Symbiosis** (`Sim.requestPact` / `declinePact` / `breakPact`): ask a colony for a pact;
  it forms when they ask you back (Accept) within `PactRequestSeconds`. Allies cannot
  attack, raft into or launch at each other; attacks between them stop and the spores
  go home. Breaking a pact makes you a **Parasite** for `ParasiteSeconds`: everyone pays
  `ParasiteCostMul` (70%) of the usual cost to take your land. Wild colonies answer at
  once by personality (`Bots.answerPact`: turtles usually yes, greedy ones if you are
  at least half their size, aggressive ones only if you are 1.5x bigger, nobody trusts
  a Parasite) and never attack allies.
- **Host**: the player who has been in the server longest; only they change the speed.
- **UI** (`src/client/MatchUI.client.luau`, separate from MapView): phase banner with the
  germination countdown / match clock / host, Parasite warning, notices, request cards
  with Accept / Decline, the Symbiosis panel (P: every colony, search, Ask / Accept /
  Break), and the win screen.
- **Remotes**: `Match` (to all, on changes and once a second): `{ phase, timeLeft, match,
  hostId, hostName, elapsed, hostOnlySpeed, colonies = { {id, name, tiles} }, result? }`,
  `result = { winner, winners, reason, winnerName, standings }` while `ended`.
  `Pacts` (to each player on any change): `{ allies, incoming, outgoing, parasites }`
  (id lists; `parasites = { [tostring(id)] = seconds left }`). `Notice` (to one player):
  `(text, "info" | "good" | "bad")`. A new match reaches clients as one `TileDelta` with
  every changed tile plus fresh `Growths` / `Names` / `Rafts` / `Bombs`, so no new snapshot.
- The lobby and teleports into match servers came in phase 7 (see below); it
  needs only one place.
- Tests: `luau tests/match_test.luau` (pacts, Parasites, rafts and launches at allies,
  bot answers, allied bots, every win rule, auto-spawn).

## Feedback batch 2: map and HUD polish, moods, flags

- **Map**: Q / E zoom; colony names never overlap (biggest first, yours always shown; smaller
  names hide until there is room); hovering a colony makes it glow; land that changes hands
  flashes and fades into its new colour; allies' names are green with ALLY under them.
- **Attack counts**: each of your attacks shows its own floating count riding its front, near
  where you aimed (`Sim.attacksOf` gives `tile`, the attack's `mark`), gliding as it moves.
- **Info panel** (top centre, `MatchUI`): click any colony for its flag, name, type, land
  share, spores, nutrients, buildings, mood toward you (wild colonies) and pact buttons.
- **Leaderboard**: flag, name, land %, spores and nutrients for the top 8, plus your own row.
- **Explanations**: `desc` on every growth and weapon in Config, shown on hover.
- **Moods** (`Bots.mood`, `adjustMood`, `moodsFor`, `onBetrayal`; knobs `Mood*` in Config):
  each wild colony feels -100..100 about each player. Attacking it: -4/s. In a pact: +1/s
  (+30 when it forms). Breaking a pact: the betrayed colony drops to hostile, every other
  wild colony -15. Peaceful wild colonies warm up to big neighbours that leave them alone.
  Drifts back toward 0 otherwise. Hostile (<= -40): attacks you first, refuses pacts.
  Friendly (>= 40): never attacks you, nearly always accepts. Warm (>= 25): may ask you for a
  pact (a card appears). Sent per player in `Pacts.moods`.
- **Flags** (cosmetic only): `src/shared/Flags.luau` (generated by `tools/make_flags.py`:
  183 flags, 24 x 18 px, country flags from lipis/flag-icons, MIT) and `FlagArt.luau` (one
  atlas EditableImage, `FlagArt.apply(imageLabel, code)`). Wild colonies fly their country's
  flag; players pick a free Sporefall flag (Spore, Moss, Bloom, Ember) or, with the **World
  Flags** game pass (`Config.FlagPassId`), any country flag. Picks are saved per account in the
  `SporefallFlags` DataStore. Remote `Flags`: `{ [tostring(id)] = code }`; `Action("flag",
  orderIndex)`. With `FlagPassId = 0` every flag is unlocked in Studio only, for testing.
- Tests: `luau tests/match_test.luau` (54), `luau tests/flags_test.luau`.

### Setting up the World Flags pass on Roblox

1. Publish the place (File > Publish to Roblox).
2. Creator Hub > your experience > Monetization > Passes > Create a Pass, name it "World Flags",
   give it an image, then turn on "Item for sale" and set a price.
3. Copy the pass id (the number in its URL) into `FlagPassId` in `src/shared/Config.luau`.
4. Game Settings > Security: turn on **Enable Studio Access to API Services** so the flag
   DataStore works in Studio.

## Feedback batch 3

- The United States flag is first in the flag menu (`FIRST` in `tools/make_flags.py`).
- Attack counts are plain outlined text (green when you're winning, red when not), no box.
- Your land inside your Chitin Walls' radius is shaded darker; Spore Nets show a dashed range
  circle (and so do walls and nets while you place them).
- Spore Burst's blasts skip the launcher's own and allied land and buildings (`blastAt(..., spare)`).

## Feedback batch 4

- **Build times**: every growth has `buildSeconds` (Fruiting Body 8, Chitin Wall 6, Spore Dock 10,
  Blight Pit 15, Spore Net 10; upgrades take the same). Nutrients are paid up front; the growth
  (or its next level) appears when the time is up, if you still hold the tile, and is lost
  otherwise. While building, the tile is busy and the next build of that kind already costs
  more. Remote `Construction`: `{ {tile, kind, owner, progress, upgrade} }`. `BuildTimeScale`
  scales all build times (sim and weapons tests use 0).
- **No level cap** on growths. Pits: one launch slot per level, reload never below
  `minReloadMul` (40%). Nets past level 3: +3% intercept per level, at most 95%.
- **No launch grace**: a Blight Pit can launch the moment it is finished (`LaunchGraceSeconds = 0`).
- **Icons**: every building has its own glyph (`tools/make_icons.py` -> `src/shared/Icons.luau`,
  `IconArt.luau`): mushroom, chitin bricks, anchor, launch pit, web; linked rings mark allies'
  names on the map; a hammer and progress bar mark buildings under construction.
- **Allies**: clicking an ally explains you must break the pact first. A betrayer's attacks
  (and raft landings) cost `BetrayerAttackCostMul` (1.5x) while they are a Parasite, on top of
  their own land being cheaper for everyone (`ParasiteCostMul`).

## Feedback batch 5: controls, win rule, UI rework

- **Win rule:** holding 80% of the land (`WinLandShare`) is the only way to win. No time limit, no last-colony or alliance win.
- **Restart:** a wiped-out colony gets a card with RESTART (random spot), or can click open land to replant there. This sends `Action("respawn", tile, 0)`, handled by `Sim.respawnPlayer`, which gives fresh spores and nutrients with no pacts or buildings.
- **Controls:**
  - Left click attacks any colony that isn't an ally. Left click on an ally or on yourself opens the info panel.
  - Right click (without dragging) opens a radial menu with INFO, ASK PACT, ACCEPT/DECLINE and BETRAY. BETRAY needs a second click, and betrayal only happens here.
- **Wilderness:** nuked land (Wither Pod, Great Wither, Spore Burst) becomes neutral and can be retaken.
- **HUD rework:**
  - The top-left panel is compact, with SPORES and NUTRIENTS side by side as the two big numbers plus their per-second rates.
  - The SYMBIOSIS and FLAG buttons sit under it. The Symbiosis panel shrinks to fit the screen, and the Studio debug panel moved to the bottom-left.
- **Send slider:** a drag slider (1-100%) replaces the send % buttons. It shows how many spores one click sends, and 6-9 jump to the presets.
- **Look and feel:**
  - Panels use a navy-to-violet gradient with a cyan-to-magenta outline and fade in when shown.
  - Buttons grow on hover and squash on press. Notices pop in and fade out.
  - Spore and nutrient numbers count smoothly.
- **Attack numbers:** the floating count follows a smoothed front point with a damped spring. It has a fixed width so it doesn't shift sideways, its numbers count up and down smoothly, and it fades in and out.

## World events: Antifungal Rain and Hivefall

Code: `src/shared/WorldEvents.luau` (pure Luau, tested by `luau tests/worldevents_test.luau`),
hooked into `GameServer` (ticked after every sim tick, so it follows game speed) and drawn by
`src/client/WorldEvents.client.luau`. Tunables: `Config.Rain` and `Config.Hivefall`.

### Antifungal Rain (random, free, anti-snowball)

Every 240-420 game seconds (first one 300 s in) a 15 s warning appears, then it rains for 12 s.
Each colony's severity comes from its share `s` of the world's land:

```
severity(s) = 0                                   if s < SafeShare (1%)
            = MaxLoss * min(1, s / FullShare)^Power   (0.6, 25%, 2)
```

| land share | 1% | 5% | 10% | 15% | 20% | 25%+ |
|---|---|---|---|---|---|---|
| severity | 0.1% | 2.4% | 9.6% | 21.6% | 38.4% | 60% |

A colony with severity `f` loses `f` of its spores (drained over the rain), `f * 0.5` of its
nutrients, `f * 0.2` of its land (outer edge back to wilderness) and regrows at `(1 - f)` speed
during the rain and 20 s after. Small colonies are almost untouched; the leaders near the 80%
win are hit hardest. The warning shows each player their own severity; the screen fills with
falling rain while it lasts.

### Hivefall (Robux developer product)

A swarm of seed pods that lands on **every** living colony at once, the buyer's too. Everyone
loses the same share: 50% of their spores (and of spores in attacks in flight) and 25% of their
land, outer edge first. Equal shares keep everyone's rank, so it is a shake-up, not a win
button. Safeguards (defaults in `Config.Hivefall`):

- `MaxPerMatch = 1`, `MinMatchSeconds = 180` (locked for the first 3 minutes)
- `BlockAboveShare = 0.6`: locked while any colony holds 60% of the land, so a losing player
  cannot pay to deny someone's 80% win at the last moment
- `WarnSeconds = 10`: the whole server sees "HIVEFALL FROM <name> IN 10s"
- `PrivateOnly = false`: set true to allow it only in private servers; `Enabled = false` turns it off

If a purchase goes through but the strike can't fall (the match just ended, it was used
meanwhile), it is saved to the buyer's account (DataStore `SporefallHivefall`) and the
HIVEFALL button launches it free later. `GameServer` owns the game's only
`MarketplaceService.ProcessReceipt`: add any future developer products there.

### Setting up the Hivefall product on Roblox

1. Publish the place (File > Publish to Roblox).
2. Creator Hub > your experience > Monetization > Developer Products > Create a Developer
   Product, name it "Hivefall", give it an image (icon idea: one seed pod bursting into a ring
   of six smaller pods, as drawn on the in-game button) and a price.
3. Copy the product id into `Hivefall.ProductId` in `src/shared/Config.luau` and rebuild the place.
4. Game Settings > Security: turn on **Enable Studio Access to API Services** (for the saved-strike
   DataStore). With `ProductId = 0` the button launches free, in Studio only, for testing.
## Extras: genre basics, Hyphal Nodes and Sporeships

Kept out of the big files: sim code in `src/shared/Fleet.luau` and `src/shared/Hyphae.luau`
(pure, deterministic, like Bots) plus small hooks in Sim; server code in
`src/server/ExtrasServer.luau` (GameServer calls it at a few points); client code in
`src/client/Extras.client.luau`, which draws into MapView's overlay through `src/shared/MapBridge.luau`.

- **Recall** (`Sim.recall`): call back your attacks on one colony (or all); `RecallKeep` (80%) of the
  spores come home. ACTIONS panel button, or RECALL ATTACK in the right-click menu.
- **Help allies** (`Sim.sendAid`): send your send-share of spores (never past their cap) or nutrients
  to an ally. Right-click menu on an ally, or the ACTIONS panel after clicking one. Once a second at most.
- **Fresh sprout shield** (`ShieldSeconds`, 10 s): a newly planted colony can't be attacked, rafted,
  bombed or shot. The clock runs only while playing, so everyone is covered for the first 10 s.
  Attacking another colony (or launching at one) drops your own shield.
- **Warnings**: a red toast and a pulsing ring on the map when a weapon is launched at your land, a
  raft is sent at you, a Sporeship shells your coast or steals your pod; a green one when an ally helps.
- **Emotes and quick chat** (G or the ACTIONS panel): emotes float over your colony for everyone;
  quick-chat lines go to your allies. "Attack X!" (or MARK TARGET in the right-click menu) puts a red
  crosshair on X for your allies for `TargetMarkSeconds`.
- **Team mode**: before the match the host picks Free for all / 2 / 3 / 4 teams (ACTIONS panel).
  Players are spread over the teams; teammates are permanent allies (can't attack or betray each
  other); a team wins together once its colonies hold `WinLandShare` of the land (`Match.teamCheck`).
  Wild colonies stay on no team.
- **Hyphal Node** (6th growth, rail equivalent): grows hyphae to your and your allies' buildings
  within 30 tiles, over land you or that ally hold. Every 8 s each node sends a sap pulse down one
  link; on arrival it pays `(20 + 1 per tile) x node level` nutrients, and the ally too when it
  reaches an ally's building. Cut the land under a link and the pulse is lost.
- **Sporeships** (B or the ACTIONS panel): need a Spore Dock; 2 per dock level, each dearer
  (2500 x 1.5^owned). A ship patrols around where you send it (click it, then click water). It chases
  and steals enemy Drift Pods (80% of their value to you), shoots enemy ships, rafts (knocks spores
  off) and buildings in range (a building loses a level per 300 damage), and sails home to the
  nearest dock to heal below 35% hp. Enemy docks shoot ships within 8 tiles, and weapon blasts sink
  them. Wild colonies with docks and spare nutrients build some too.
- Remotes: `Ships`, `Shots`, `Hyphae`, `Alert`, `Emote`, `Mode` (see the header of ExtrasServer.luau).
  Actions: `recall`, `aid`, `emote`, `chat`, `ship`, `fleet`, `mode`.
- Tests: `luau tests/extras_test.luau` (42 checks, incl. 6 minutes of 40 bots with ships at ~0.6 ms/tick).

## Phase 6: Frost Season

A free, random world event in the world-events system (`src/shared/WorldEvents.luau`, tested by
`luau tests/worldevents_test.luau`; drawn by `src/client/WorldEvents.client.luau`). Tunables:
`Config.Frost` (`Enabled = true`).

- **When:** first warning 480 game seconds (8 min) into a match, then every 360-540 s (6-9 min).
  The schedule has its own seeded random stream, so the rain schedule is unchanged and every match
  seed replays the same frosts. One at a time.
- **Warning:** 30 s ahead the banner (same place and style as the rain warning, in the match UI's
  top stack) says which way it will sweep, and the map shows a faint pulsing preview of the path
  with an arrow.
- **The band:** 60-90 tiles wide, crossing the map in 40-60 game seconds, in one of three
  directions (`Directions`): `east` (a vertical band doing one full lap west to east, wrapping the
  date line), `south` (north pole down to the equator) or `north` (south pole up to the equator;
  `EquatorFrac` is the equator row / map height). Drawn as a translucent icy band with frost
  sparkles in MapView's map overlay through `MapBridge`.
- **Effects inside the band:**
  - Regrowth: each colony regrows at `(share of its land outside the band)` speed, so a fully
    frozen colony regrows nothing. Shares are recounted every `RefreshSeconds` (0.5 s) and set
    `Player.frostMul`, which `Sim.regrowth` multiplies in next to the rain's `regrowthMul`.
  - Spreading: taking a frozen tile costs `CostMul` (2) times the spores. Sim has a cheap optional
    hook, `sim.tileCostHook(i) -> multiplier` (nil = 1), used by `stepAttack` and `tileCostAt`
    (so planners that price tiles see the frost too); the frost sets it to a band range test while
    the band is out and clears it after. No per-tile buffer. What the defender loses is unchanged.
- **Never overlaps Antifungal Rain:** a frost only starts its warning when the rain is idle and not
  due within `WarnSeconds + DurationMax + RainGap`; a rain that comes due while a frost is out
  waits until it has passed.
- **HUD:** a FROST row in the map HUD's right column (LayoutOrder 5, under the Hivefall row) counts
  down and shows how much of YOUR land is frozen (`myFrozen` in the WorldEvent state).
- `GameServer` converts `frostLeft`, `frostDuration` and `frostElapsed` to real seconds like the
  other world-event times; the client moves the band smoothly between updates.
## Phase 6: smarter wild colonies and difficulty

Code: `src/shared/Bots.luau` (tested by `luau tests/bots_test.luau`), knobs in `Config.BotDifficulties`.

- **Difficulty** (host picks before the match in the ACTIONS panel: WILD COLONIES button; everyone sees it):
  - **Easy**: the old wild colonies. Spread, build, rafts and a couple of basic Sporeships; no weapons.
  - **Normal** (default): one Blight Pit when big, Wither Pods now and then, a Spore Net when threatened, smart naval invasions, up to 2 Sporeships, Hyphal Nodes.
  - **Hard**: faster thinking and reactions, up to 2 pits / 2 nets / 4 ships, launches more often, ships retreat to heal.
  - **Brutal**: fastest, up to 3 pits / 3 nets / 6 ships, launches whenever ready, and +15% regrowth and land income (the only difficulty with a bonus).
- **Weapons**: bots target the strongest rival nearby, whoever is attacking them, dense enemy growth clusters, and anyone holding `BotLeaderAlarmShare` (45%) of the land becomes everyone's target. They never hit their own land, allies or shielded colonies, and keep a spore/nutrient reserve.
- **Naval**: invasions pick weakly defended rival coasts, with a cooldown and a cap on rafts in flight.
- **Sporeships**: built at docks when coastal and rich; they hunt enemy ships and rafts, steal pods, shell coastal growths and go home to heal when damaged (`Fleet.retreat`).
- Headless 10-minute run (40 bots): Easy 0 launches, Normal 4, Brutal 12; about 1 ms per tick.
## Phase 6: Territory skins and border effects

Cosmetic only (sold for Robux, zero gameplay effect). A **skin** paints a pattern or a big
pixel-art picture across your colony's whole interior; a **border effect** recolours its edge
tiles. Borders stay visible under every skin, the terrain still shows faintly through, and every
colony's skin is visible to everyone. Wild colonies always stay plain.

- **Catalog** (`src/shared/Skins.luau`, pure, original art): 12 skins. 8 tiling patterns: Spore
  Stripes (free), Checkercap, Polka Spores, Hex Mycelium, Tidefungus (waves), Lichen Camo, Night
  Bloom (stars), Zigzag Gills. 4 pictures (16 x 16 palette strings, each pixel 6 x 6 tiles, so one
  picture is 96 x 96 tiles): Grinning Cap, Spore Skull, Big Heart, Fungal Crown. 4 border
  effects: Dashed Edge (free), Thick Rind (2 tiles), Pulse Glow and Rainbow Edge (both animated).
  Everything is laid out in world tile coordinates, so a colony's tiles line up into one big
  picture and every client draws the same thing. Palette letters `c d l` follow the colony's
  own colour (colony / dark / light); the rest are fixed colours.
  `Skins.color(skin, x, y, baseRGB, colonyRGB)` and `Skins.border(effect, x, y, t, baseRGB, colonyRGB)`.
- **Map** (`MapView` `paint()`): one hook. For a colony listed in `MapBridge.skinOf` /
  `MapBridge.effectOf` it calls `MapBridge.paintCosmetic` (set by `Cosmetics.client.luau`). When a
  colony's skin or effect changes, all its tiles are repainted once. Animated / thick borders are
  refreshed by a row sweep (about 31 rows a frame, the whole map ~4 times a second; every ~3 s
  if only Thick Rind is in use) that repaints only those colonies' border tiles, and it does
  nothing while no colony uses one. MapView also shares `MapBridge.ownerBuf` and `markDirty`.
- **Locker / shop** (`src/client/Cosmetics.client.luau`): the COSMETICS button (its own row in the
  right column) opens a panel with SKINS / BORDER EFFECTS tabs and a live preview of each item
  in your colony colour, plus PLAIN cards to unequip. EQUIP, or BUY R$ (real price fetched from
  the pass / product once its id is set).
- **Server** (`src/server/CosmeticsServer.luau`, called from a few lines in GameServer): owns the
  locker, checks ownership, saves owned items and the equipped pair in the `SporefallCosmetics`
  DataStore (`{ owned = { ids }, skin, effect }` per user id, every call in pcall), and sends every
  colony's equipped pair to all clients (remote `Cosmetics`: `"map"`, `"you"`; client sends
  `"hello"`, `"equip"`, `"buy"`). Developer products go through GameServer's one ProcessReceipt.
- **Selling them**: `Config.Skins.Items[id] = { pass = 0, product = 0 }`. Create either a game pass
  (permanent, checked with UserOwnsGamePassAsync) or a developer product (one-time unlock saved in
  the DataStore) per item and paste its id. In Studio everything is owned. While
  `Config.Skins.FreeWhenUnset = true`, an item whose ids are both 0 counts as owned in live games
  too: set it to false once the real ids are in. Turn on **Enable Studio Access to API Services**
  to test saving in Studio.
- Test: `luau tests/skins_test.luau` (catalog, every skin over a 200 x 120 patch, picture scaling,
  effects over time, and speed: ~0.2 us per skinned tile).

### Seamless tilings (batch 2)

11 more skins built to interlock and repeat with no seams (each is exactly periodic, checked by
`tests/skins_test.luau`): ROOT BRICKS, HERRINGBONE, CAP SCALES, BASKET WEAVE, ARGYLE, KEY FRET,
MOSS TARTAN, QUATREFOIL, CHAIN RINGS, TRI-TILE and JIGSAW. All are tinted by the colony colour.
Robux ids in `Config.Skins.Items` (0 placeholders). Preview: `sporefall-previews/skins-seamless.png`
in the project files.

## Phase 6: sound and UI juice

All client-side, in `src/client/Sound.client.luau`. Pure helpers live in `src/shared/SoundLogic.luau`
and every sound id is in `Config.Sounds`.

- **Sound ids**: the defaults are sounds that ship inside the Roblox client (`rbxasset://sounds/...`:
  `button.wav`, `clickfast.wav`, `electronicpingshort.wav`, `swoosh.wav`, `snap.mp3`, `bass.mp3`,
  `collide.wav`, `impact_water.mp3`, `Rocket shot.wav`, `Launching rocket.wav`), so nothing needs
  uploading. To use catalog sounds, replace an `id` with `"rbxassetid://<number>"`. An entry is
  `{ id, volume, pitch, vary, gap }` (`vary` = random +- pitch spread, `gap` = min seconds between
  plays) or `{ seq = { {id, pitch, volume?, delay}, ... } }` for layered sounds and the arpeggio stingers.
- **Events** (all from remotes the game already sends; nothing new on the server):
  hover / click on every HUD button (`Hover`, `Click`); `Plant` (MapBridge `emit("plant")` from MapView's
  click handler, plus Stats `spawned` turning true); `AttackSend` (Stats attack list grows or gains spores);
  `Capture` (tiles grow while attacking a colony, at most every 1.2 s) and `LostGround`; `Build` (a new
  construction site of yours), `Grown` (your growth finished / upgraded), `CaptureBuilding` (a growth
  changed owner to you); `WeaponLaunch`, `RaftLaunch`, `ShipLaunch` (a new bomb / raft / ship of yours
  in the `Bombs` / `Rafts` / `Ships` lists); `ShipHit` (your ship's hp dropped); `Explosion`,
  `Intercept` (Spore Net), `HivefallImpact` (`Blasts`; quieter when the blast is not on your land);
  `Incoming` / `AidIn` (Extras `Alert`); `PactRequest`, `PactAccept`, `Betrayal` (an ally lost) from the
  `Pacts` diffs; `RainWarn`, `RainStart`, `HivefallWarn` (`WorldEvent`); germination `Tick` /
  `TickFinal` over the last `CountdownFrom` (5) seconds, `Go` when the match starts, `Win` / `Lose`
  stingers on the result (team wins count), `Eliminated`; a soft `NoticeGood` / `NoticeBad` for
  `Notice` messages that no other sound covers.
- **Ambient**: one quiet looped sound per match phase (`Config.Sounds.Ambient.waiting / germination /
  playing / ended`), cross-faded over `AmbientFade` s. The defaults are slowed-down client sounds as
  placeholders: swap them for real ambient tracks.
- **Mixing**: SoundGroups `SFX` and `Music` in SoundService; at most 24 effects at once; every entry is
  throttled by its `gap`.
- **Settings**: a small SOUND button in the right column opens SFX / MUSIC volume (-/+ in 10% steps) and
  MUTE ALL. Stored as LocalPlayer attributes `SporefallSfxVolume`, `SporefallMusicVolume`,
  `SporefallMuted` (kept across respawns for the session; defaults `DefaultSfxVolume` / `DefaultMusicVolume`).
- **UI juice**: panels in the Sporefall ScreenGuis (and in LeftStack / RightColumn / TopStack) get a slow
  shimmer on their neon outline gradient, plus a subtle stroke, corner and shading gradient if they had
  none; HUD buttons without a UIScale get hover (1.04) / press (0.95) tweens (slider tracks are skipped).
  While waiting and during germination an animated SPOREFALL title (wave, colour cycling, glowing
  outline) with drifting spores floats over the map; it fades out when the match starts. It lives in its
  own `SporefallSoundGui` (DisplayOrder 1) and takes no input.
- **MapBridge**: gained a tiny signal, `emit(name, ...)` / `on(fn) -> disconnect`, usable by any client script.
- Tests: `luau tests/sound_test.luau` (throttle, pitch / volume, id diffing, attack detection, countdown,
  result, pact diffs, and that every event in `Config.Sounds` has a valid asset id).
## Phase 6: match replays

Every finished match can be watched again as a timelapse.

- **Recording** (`src/shared/Replay.luau`, pure and deterministic; `src/server/ReplayServer.luau`):
  GameServer starts a `Replay.Recorder` when a match starts playing, calls `observe` after every
  sim tick and `finish` at the win (a match abandoned without a winner keeps no replay). Every
  `Replay.Interval` (4) game seconds the owner grid is stored: every `KeyEvery`-th (16th) snapshot as
  a full RLE key, the rest as deltas against the previous snapshot (skip / count headers + RLE of
  the changed runs; short unchanged gaps are folded in). Each snapshot also stores the top 5
  colonies (id, land share); colonies get a name and colour. Events: weapon launches (with target
  tile and weapon), eliminations, pacts, betrayals and the win. Memory is bounded: past
  `MaxBytes` (4 MB) or `MaxSnapshots` (480) every other snapshot is dropped, the rest re-encoded and
  the interval doubled, so any match length fits (a 5-minute 40-colony match is ~0.3 MB; keys
  ~25 KB, deltas ~2.6 KB; recording costs ~0.05 ms per tick). Only the last finished match is kept.
- **Transfer**: RemoteFunction `GetReplay`: `("info")` -> `{id, duration, snapshots}`, `("meta")` ->
  times, key flags, packed tops / events buffers, colonies and the chunk table, `("chunk", id, k)` ->
  one buffer of consecutive snapshots of at most `ChunkBytes` (180 KB). Rate-limited per player.
- **Viewer** (`src/client/ReplayView.client.luau`): a **WATCH REPLAY** button appears under the win
  screen, and **WATCH LAST MATCH** in the right column during the next germination (and while the
  server waits for players). Full-screen, its own EditableImage with the same terrain palette and
  colony tinting as the map. Play / pause (Space), speed 1x / 2x / 4x / 8x (1x =
  `GameSecondsPerSecond`, 8 game seconds per second), a scrub bar with event markers (red ticks =
  weapons, green = pacts, orange = betrayals, grey = wiped out, gold = win) and a loaded-so-far
  band, timer, live top 5, event feed, red rings where weapons were aimed, close (X / Esc).
  Playback starts once the first chunk is in; only changed tiles are repainted.
- Tuning: `Config.Replay` (Enabled, Interval, KeyEvery, MaxBytes, MaxSnapshots, MaxEvents,
  TopCount, ChunkBytes, GameSecondsPerSecond).
- Test: `luau tests/replay_test.luau` (43 checks: exact round trip of every snapshot on the
  1000 x 460 map with 40 wild colonies, seeks across keys, size budget, delta edge cases, events,
  chunking, packed meta, thinning under a tight budget, determinism).
## Thriving (green zone bonus)

When your spore pool is inside the optimal band (`Config.OptimalFill`, the green zone on the spore bar), your colony is **Thriving**:
- Regrowth runs at its peak.
- Land nutrients go up by `ThriveNutrientBonus` (+30%).
- Your attacks and naval landings cost `ThriveAttackDiscount` fewer spores per tile (-10%).
- Your land costs attackers `ThriveDefenseBonus` more (+15%).

The band glows and reads THRIVING, and the hint line lists the perks. This is `Sim.isThriving`.

## Conquest bonus and invasion warning

- **Conquest:** taking a colony's last tile pays you its nutrients plus `ConquestBonusBase` (1000) and `ConquestBonusPerTile` (2) for each tile it held at its biggest. The winner gets a notice with the total, and the loser is told who wiped them out (`Sim.takeConquests`).
- **Invasion warning:** a yellow border flashes around the screen while any land attack or raft is coming at you. This comes from Stats arg 15, `Sim.incomingSpores`.

## Phase 7: main menu, parties and matchmaking

Players now land in a main menu instead of straight in a match.

- **Single player**: four sliders (bot difficulty Easy to Brutal, wild
  colonies 0 to 40, rival bots 0 to 12, game speed 1x to 5x), then START.
  Rival bots are stand-ins that play like extra players: planted anywhere,
  never turtles, named like `Mosswick [BOT]`. A party leader brings the whole
  party along.
- **Multiplayer**: FIND MATCH queues your party. Matches hold
  `Config.Lobby.Slots` (8) players. A full match starts at once; otherwise,
  after `FillSeconds` (45 s), it starts with whoever was found and bots take
  the empty slots. Players who never arrive are filled too: the count is
  taken when play starts.
- **Party**: invite anyone in your server (friends sorted first and tagged),
  accept or decline invites, leader can kick, max 4. INVITE FRIENDS TO THIS
  SERVER opens Roblox's own invite prompt so friends land in your server.
- **MENU button** (next to SOUND): leaves a match server for the menu, or in
  Studio ends the match for everyone (host only). Click twice to confirm.

### How servers are used

| Where | Role | What happens |
| --- | --- | --- |
| Studio, private (VIP) servers | local | The menu shows while no match runs; Single player and Multiplayer start the match in this same server, and everyone in it plays. Multiplayer bots fill after `StudioFillSeconds` (12 s). |
| Public server of the published game | hub | Menu only. Single player and matches teleport into reserved servers of **this same place** (no second place needed). The queue is shared by every hub through MemoryStoreService; one hub at a time holds a short lock and forms matches; MessagingService tells the other hubs whom to teleport. |
| Reserved server | match | Reads its settings from MemoryStore (keyed by `game.PrivateServerId`, teleport data as backup), plays rounds back to back with them. |

Teleports use the current API: a GUID in `TeleportOptions.ReservedServerId`
(the older `ReserveServer` access codes are deprecated).

### What to do on Roblox for real matchmaking

1. Publish the place (File > Publish to Roblox).
2. Game Settings > Places > the place > Server size: at least 8 (the value of `Config.Lobby.Slots`).
3. Test in the live game, not Studio: teleports never work in Studio. Two
   accounts (or a friend) queuing at once will meet after up to 45 s.

MemoryStoreService and MessagingService need no setup for published games.

Code: rules in `src/shared/Lobby.luau` (pure), server in
`src/server/MenuServer.luau`, screen in `src/client/Menu.client.luau`,
stand-in bots in `Bots.addStandIns`, knobs in `Config.Lobby`.
Tests: `luau tests/lobby_test.luau` (48) and
`python tools/make_menu_test.py && luau tests/_menu_harness.luau` (46, MenuServer
against mocked Roblox services: Studio flow, a reserved match server, two hubs
sharing one queue).
