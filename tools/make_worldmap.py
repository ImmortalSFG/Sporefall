"""Build src/shared/WorldMap.luau: a real-world map grid with land/water, terrain,
colours and countries.

Data (downloaded once and cached, all public domain / open):
  * land mask .......... `global-land-mask` pip package (source of truth for land vs water)
  * colours, land cover  Natural Earth I shaded relief raster NE1_50M_SR_W (10800 x 5400)
  * countries .......... Natural Earth 10m admin-0 countries shapefile
  * elevation/bathymetry AWS terrain tiles (terrarium PNG, zoom 4, web mercator)

Projection: plain equirectangular (longitude -> x, latitude -> y), tile-centre sampling,
lat LAT_TOP..LAT_BOTTOM, lon -180..180.

Usage:
  pip install global-land-mask numpy pillow tifffile imagecodecs pyshp shapely
  python tools/make_worldmap.py [width] [height] [--preview DIR]

Cache directory: $SPOREFALL_WORLDMAP_CACHE or /tmp/sporefall-worldmap-cache.
--preview DIR writes colors.png and terrain.png (4x scale) for a visual check.
"""
import concurrent.futures
import io
import math
import os
import sys
import urllib.request
import zipfile

import numpy as np
from global_land_mask import globe

args = [a for a in sys.argv[1:]]
PREVIEW = None
if "--preview" in args:
    i = args.index("--preview")
    PREVIEW = args[i + 1]
    del args[i : i + 2]
REGION = None
if "--region" in args:
    i = args.index("--region")
    REGION = args[i + 1]
    del args[i : i + 2]

# Continent maps: a box (lon left/right, lat top/bottom) at a finer scale than
# the world map. Tiles are shrunk east-west by cos(mid latitude), so shapes
# look right. They don't wrap east-west: Sim walls off column 0 (Wrap = false).
REGIONS = {
    "europe": dict(name="Europe", module="MapEurope", lon=(-25.0, 45.0), lat=(71.5, 34.0), w=820),
    "northamerica": dict(name="North America", module="MapNorthAmerica", lon=(-170.0, -50.0), lat=(72.0, 7.0), w=900),
    "southamerica": dict(name="South America", module="MapSouthAmerica", lon=(-93.0, -32.0), lat=(13.5, -56.0), w=660),
    "africa": dict(name="Africa", module="MapAfrica", lon=(-26.0, 58.0), lat=(38.5, -36.0), w=780),
    "asia": dict(name="Asia", module="MapAsia", lon=(25.0, 150.0), lat=(62.0, -11.0), w=960),
    "oceania": dict(name="Oceania", module="MapOceania", lon=(108.0, 180.0), lat=(2.0, -48.0), w=840),
}

RIVER_COLOR = (46, 108, 178)  # rivers get their own, deeper blue so they read as barriers
VOID_COLOR = (10, 14, 26)  # the edge column of a continent map (not land, not water)
if REGION:
    R = REGIONS[REGION]
    LON_LEFT, LON_RIGHT = R["lon"]
    LAT_TOP, lat_bottom_box = R["lat"]
    W = int(args[0]) if len(args) > 0 else R["w"]
    _lon_step = (LON_RIGHT - LON_LEFT) / W
    _lat_step = _lon_step * math.cos(math.radians((LAT_TOP + lat_bottom_box) / 2))
    H = int(round((LAT_TOP - lat_bottom_box) / _lat_step))
    LAT_BOTTOM = LAT_TOP - H * _lat_step
    WRAP = False
    RIVER_MAX_RANK = 5  # 10m rivers: the big ones plus Elbe, Loire, Vistula, Ebro, ...
    RIVERS_URL = "https://naturalearth.s3.amazonaws.com/10m_physical/ne_10m_rivers_lake_centerlines.zip"
    TERRAIN_Z = 6
    MODULE = R["module"]
    MAP_NAME = R["name"]
else:
    W = int(args[0]) if len(args) > 0 else 1000
    H = int(args[1]) if len(args) > 1 else 460
    LON_LEFT, LON_RIGHT = -180.0, 180.0
    # Square tiles: the map runs from 84 N down as far as H rows reach (1000 x 460
    # reaches 81.6 S, so Antarctica's coast and ice shelves are in).
    LAT_TOP = 84.0
    LAT_BOTTOM = LAT_TOP - H * (LON_RIGHT - LON_LEFT) / W
    WRAP = True
    RIVER_MAX_RANK = 4  # Natural Earth scalerank: 1..4 = the world's major rivers
    RIVERS_URL = "https://naturalearth.s3.amazonaws.com/50m_physical/ne_50m_rivers_lake_centerlines.zip"
    TERRAIN_Z = 4
    MODULE = "WorldMap"
    MAP_NAME = "World"
SUB = 3  # sub-samples per tile edge; a tile is land if most samples are land
MAX_COLORS = 90
WATER_COLORS = 14

CACHE = os.environ.get("SPOREFALL_WORLDMAP_CACHE", "/tmp/sporefall-worldmap-cache")
NE1_URL = "https://naturalearth.s3.amazonaws.com/50m_raster/NE1_50M_SR_W.zip"
COUNTRIES_URL = "https://naturalearth.s3.amazonaws.com/10m_cultural/ne_10m_admin_0_countries.zip"
TERRAIN_URL = "https://s3.amazonaws.com/elevation-tiles-prod/terrarium/{z}/{x}/{y}.png"

lat_step = (LAT_TOP - LAT_BOTTOM) / H
lon_step = (LON_RIGHT - LON_LEFT) / W
tile_lat = LAT_TOP - (np.arange(H) + 0.5) * lat_step  # tile centre latitudes
tile_lon = LON_LEFT + (np.arange(W) + 0.5) * lon_step


def log(*a):
    print(*a, flush=True)


# ---------------------------------------------------------------- downloads
def fetch(url, dest):
    if os.path.exists(dest) and os.path.getsize(dest) > 0:
        return dest
    os.makedirs(os.path.dirname(dest), exist_ok=True)
    log("downloading", url)
    tmp = dest + ".part"
    with urllib.request.urlopen(url, timeout=300) as r, open(tmp, "wb") as f:
        while True:
            chunk = r.read(1 << 20)
            if not chunk:
                break
            f.write(chunk)
    os.replace(tmp, dest)
    return dest


def fetch_zip(url, member_suffixes):
    """Download a zip and extract the members ending with the given suffixes."""
    name = url.rsplit("/", 1)[1]
    zpath = fetch(url, os.path.join(CACHE, name))
    outdir = os.path.join(CACHE, name[:-4])
    out = {}
    with zipfile.ZipFile(zpath) as z:
        for info in z.infolist():
            for suf in member_suffixes:
                if info.filename.endswith(suf):
                    dest = os.path.join(outdir, os.path.basename(info.filename))
                    if not os.path.exists(dest) or os.path.getsize(dest) != info.file_size:
                        os.makedirs(outdir, exist_ok=True)
                        with z.open(info) as src, open(dest, "wb") as f:
                            while True:
                                chunk = src.read(1 << 20)
                                if not chunk:
                                    break
                                f.write(chunk)
                    out[suf] = dest
    return out


# ---------------------------------------------------------------- land mask (unchanged rule)
def land_mask():
    offs = (np.arange(SUB) + 0.5) / SUB
    ys = LAT_TOP - (np.arange(H)[:, None] + offs[None, :]).reshape(-1) * lat_step
    xs = LON_LEFT + (np.arange(W)[:, None] + offs[None, :]).reshape(-1) * lon_step
    lon, lat = np.meshgrid(np.clip(xs, -179.999, 179.999), ys)
    return globe.is_land(lat, lon).reshape(H, SUB, W, SUB).mean(axis=(1, 3)) >= 0.5


def river_mask():
    """Major rivers as 4-connected one-tile water lines (Natural Earth centerlines)."""
    import shapefile

    shp = fetch_zip(RIVERS_URL, [".shp", ".shx", ".dbf"])[".shp"]
    r = shapefile.Reader(shp)
    mask = np.zeros((H, W), bool)
    names = set()

    def tile(lon, lat):
        x = int(math.floor((lon - LON_LEFT) / lon_step))
        if WRAP:
            x %= W
        elif not 0 <= x < W:
            return x, -1  # outside a continent map: skipped like off-map rows
        y = int(math.floor((LAT_TOP - lat) / lat_step))
        return x, y

    for sr in r.iterShapeRecords():
        rec = sr.record.as_dict()
        if rec["scalerank"] > RIVER_MAX_RANK or rec["featurecla"] == "Canal":
            continue
        names.add(rec["name"])
        pts = sr.shape.points
        parts = list(sr.shape.parts) + [len(pts)]
        for a, b in zip(parts[:-1], parts[1:]):
            prev = None
            for (lon0, lat0), (lon1, lat1) in zip(pts[a : b - 1], pts[a + 1 : b]):
                n = max(1, int(max(abs(lon1 - lon0), abs(lat1 - lat0)) / (lon_step / 4)))
                for k in range(n + 1):
                    t = k / n
                    x, y = tile(lon0 + (lon1 - lon0) * t, lat0 + (lat1 - lat0) * t)
                    if not 0 <= y < H:
                        prev = None
                        continue
                    if prev and prev != (x, y):
                        px, py = prev
                        if px != x and py != y:
                            mask[py, x] = True  # diagonal step: keep it 4-connected
                    mask[y, x] = True
                    prev = (x, y)
    log("rivers:", len(names), "tiles:", int(mask.sum()))
    return mask


def nbrs4(y, x):
    """4 neighbours of a tile; x wraps on the world map only. Column 0 of a
    continent map is the void edge and is never anyone's neighbour."""
    if WRAP:
        return ((y - 1, x), (y + 1, x), (y, (x - 1) % W), (y, (x + 1) % W))
    return tuple((ny, nx) for ny, nx in ((y - 1, x), (y + 1, x), (y, x - 1), (y, x + 1)) if 1 <= nx < W)


def water_components(water):
    """4-connected water components (x wraps). Returns (labels, sizes)."""
    from collections import deque

    lab = np.zeros((H, W), np.int32)
    sizes = [0]
    for y0 in range(H):
        for x0 in range(W):
            if water[y0, x0] and lab[y0, x0] == 0 and (WRAP or x0 > 0):
                cid = len(sizes)
                lab[y0, x0] = cid
                q = deque([(y0, x0)])
                n = 0
                while q:
                    y, x = q.popleft()
                    n += 1
                    for ny, nx in nbrs4(y, x):
                        if 0 <= ny < H and water[ny, nx] and lab[ny, nx] == 0:
                            lab[ny, nx] = cid
                            q.append((ny, nx))
                sizes.append(n)
    return lab, sizes


def connect_rivers(land, rivers, max_gap=16):
    """Rivers whose line stops a few tiles short of the sea (or of the lake or
    river they flow into) get a short 4-connected channel to that water, so a
    raft can sail from the river mouth out to sea."""
    from collections import deque

    for _ in range(20):
        water = ~land
        lab, sizes = water_components(water)
        biggest = int(np.argmax(sizes))
        river_comps = set(np.unique(lab[rivers]).tolist()) - {0, biggest}
        carved = 0
        for cid in sorted(river_comps, key=lambda c: sizes[c]):
            if sizes[cid] > 20000:
                continue
            ys, xs = np.nonzero(lab == cid)
            prev = {}
            q = deque()
            for y, x in zip(ys.tolist(), xs.tolist()):
                prev[(y, x)] = None
                q.append((y, x, 0))
            hit = None
            while q and hit is None:
                y, x, d = q.popleft()
                if d >= max_gap:
                    continue
                for ny, nx in nbrs4(y, x):
                    if not 0 <= ny < H or (ny, nx) in prev:
                        continue
                    prev[(ny, nx)] = (y, x)
                    if water[ny, nx] and lab[ny, nx] != cid:
                        if sizes[lab[ny, nx]] > sizes[cid]:
                            hit = (ny, nx)
                            break
                        continue
                    if land[ny, nx]:
                        q.append((ny, nx, d + 1))
            if hit is None:
                continue
            log("  river channel to water at lat %.1f lon %.1f" % (tile_lat[hit[0]], tile_lon[hit[1]]))
            node = prev[hit]
            while node is not None and land[node]:
                land[node] = False
                rivers[node] = True
                carved += 1
                node = prev[node]
        if carved == 0:
            break
        log("river mouths: carved", carved, "tiles")
    return land, rivers


def runs_of(land):
    flat = land.reshape(-1)
    runs, cur, n = [], False, 0  # runs alternate, starting with water
    for v in flat:
        if bool(v) == cur:
            n += 1
        else:
            runs.append(n)
            cur, n = bool(v), 1
    runs.append(n)
    return runs


# ---------------------------------------------------------------- NE1 colours
def ne1_tile_colors():
    """Per tile: mean NE1 colour of land-ish pixels, fraction of such pixels."""
    import tifffile

    tif = fetch_zip(NE1_URL, [".tif"])[".tif"]
    img = tifffile.imread(tif)[:, :, :3].astype(np.float64)
    ih, iw = img.shape[:2]
    # NE1 water is a bathymetric blue; everything else (incl. ice, which is only
    # slightly blue) counts as land.
    r, g, b = img[:, :, 0], img[:, :, 1], img[:, :, 2]
    is_land = ~((b - r > 40) & (b > g))
    ppd_x, ppd_y = iw / 360.0, ih / 180.0
    # integral images over land-masked colour
    def integral(a):
        s = np.zeros((ih + 1, iw + 1))
        s[1:, 1:] = a.cumsum(0).cumsum(1)
        return s

    sums = [integral(img[:, :, c] * is_land) for c in range(3)]
    cnt = integral(is_land.astype(np.float64))
    allc = [integral(img[:, :, c]) for c in range(3)]
    y0 = np.round((90 - (LAT_TOP - np.arange(H) * lat_step)) * ppd_y).astype(int)
    y1 = np.round((90 - (LAT_TOP - (np.arange(H) + 1) * lat_step)) * ppd_y).astype(int)
    x0 = np.round((LON_LEFT + 180 + np.arange(W) * lon_step) * ppd_x).astype(int)
    x1 = np.round((LON_LEFT + 180 + (np.arange(W) + 1) * lon_step) * ppd_x).astype(int)
    Y0, X0 = np.meshgrid(y0, x0, indexing="ij")
    Y1, X1 = np.meshgrid(y1, x1, indexing="ij")

    def box(s):
        return s[Y1, X1] - s[Y0, X1] - s[Y1, X0] + s[Y0, X0]

    n = box(cnt)
    area = (Y1 - Y0) * (X1 - X0)
    col = np.stack([box(s) for s in sums], -1) / np.maximum(n, 1)[..., None]
    col_all = np.stack([box(s) for s in allc], -1) / area[..., None]
    return col, n / area, col_all


# ---------------------------------------------------------------- elevation
def elevation_stats(sub=6):
    """Per tile: mean, 90th percentile and min elevation (m) from sub x sub samples."""
    n = 2 ** TERRAIN_Z
    tdir = os.path.join(CACHE, "terrarium%d" % TERRAIN_Z)
    size = n * 256
    offs = (np.arange(sub) + 0.5) / sub
    lats = LAT_TOP - (np.arange(H)[:, None] + offs[None, :]).reshape(-1) * lat_step
    lons = LON_LEFT + (np.arange(W)[:, None] + offs[None, :]).reshape(-1) * lon_step
    px = np.clip(((lons + 180) / 360 * size).astype(int), 0, size - 1)
    lr = np.radians(np.clip(lats, -85.0, 85.0))
    py = np.clip(((1 - np.log(np.tan(lr) + 1 / np.cos(lr)) / math.pi) / 2 * size).astype(int), 0, size - 1)
    jobs = sorted({(int(x), int(y)) for y in set((py // 256).tolist()) for x in set((px // 256).tolist())})

    def get(xy):
        x, y = xy
        return fetch(TERRAIN_URL.format(z=TERRAIN_Z, x=x, y=y), os.path.join(tdir, "%d_%d.png" % (x, y)))

    with concurrent.futures.ThreadPoolExecutor(8) as ex:
        paths = list(ex.map(get, jobs))
    from PIL import Image

    tiles = {}
    for (x, y), p in zip(jobs, paths):
        a = np.asarray(Image.open(p).convert("RGB")).astype(np.float32)
        tiles[(x, y)] = a[:, :, 0] * 256 + a[:, :, 1] + a[:, :, 2] / 256 - 32768
    e = np.zeros((len(py), len(px)), np.float32)
    for (tx, ty), t in tiles.items():
        rs = np.nonzero(py // 256 == ty)[0]
        cs = np.nonzero(px // 256 == tx)[0]
        if len(rs) and len(cs):
            e[np.ix_(rs, cs)] = t[py[rs, None] % 256, px[None, cs] % 256]
    e = e.reshape(H, sub, W, sub).transpose(0, 2, 1, 3).reshape(H, W, sub * sub)
    # percentiles ignore the sea floor so coastal tiles do not count as rugged
    ec = np.maximum(e, 0)
    return e.mean(-1), np.percentile(ec, 90, axis=-1), e.min(-1), np.percentile(ec, 10, axis=-1)


# ---------------------------------------------------------------- countries
NAME_OVERRIDES = {
    "People's Republic of China": "China",
    "Turkish Republic of Northern Cyprus": "Northern Cyprus",
    "Federated States of Micronesia": "Micronesia",
    "United Nations Buffer Zone in Cyprus": "Cyprus",
    "Akrotiri Sovereign Base Area": "Cyprus",
    "Dhekelia Cantonment": "Cyprus",
    "Brazilian Island": "Brazil",
    "Guantanamo Bay Naval Base": "Cuba",
    "Macau": "Macau",
    "Baikonur": "Kazakhstan",
    "Baikonur Cosmodrome": "Kazakhstan",
    "United States of America": "United States",
}


def country_name(rec):
    d = rec.as_dict()
    if d.get("NAME") == "Spratly Is.":
        return "Spratly Islands"  # NAME_EN is wrong for this feature in NE 5.x
    if d.get("ADM0_A3") == "KAS":
        return "India"  # Siachen Glacier
    name = (d.get("NAME_EN") or d.get("NAME") or "").strip()
    if name == "Antarctica":
        return ""  # no colony for Antarctica: it stays neutral land
    return NAME_OVERRIDES.get(name, name)


def country_grid(land):
    import shapefile
    import shapely
    from shapely.geometry import shape

    shp = fetch_zip(COUNTRIES_URL, [".shp", ".shx", ".dbf"])[".shp"]
    r = shapefile.Reader(shp)
    geoms, names = [], []
    for sr in r.iterShapeRecords():
        geoms.append(shape(sr.shape.__geo_interface__))
        names.append(country_name(sr.record))
    tree = shapely.STRtree(geoms)
    sub = SUB
    offs = (np.arange(sub) + 0.5) / sub
    lats = LAT_TOP - (np.arange(H)[:, None] + offs[None, :]).reshape(-1) * lat_step
    lons = LON_LEFT + (np.arange(W)[:, None] + offs[None, :]).reshape(-1) * lon_step
    LON, LAT = np.meshgrid(lons, lats)
    pts = shapely.points(LON.reshape(-1), LAT.reshape(-1))
    feat = np.full(pts.shape[0], -1, dtype=np.int64)
    pi, gi = tree.query(pts, predicate="intersects")
    feat[pi] = gi
    feat = feat.reshape(H, sub, W, sub).transpose(0, 2, 1, 3).reshape(H, W, sub * sub)

    # unique, 1-based country list in order of first appearance (row-major)
    uniq = sorted(set(names) - {""})
    name_idx = {n: i + 1 for i, n in enumerate(uniq)}
    name_idx[""] = 0  # land that belongs to no colony (Antarctica)
    fid_to_c = np.array([name_idx[n] for n in names] + [0], dtype=np.int64)  # -1 -> 0
    cs = fid_to_c[feat]  # H, W, sub*sub country indices
    # most common non-zero country among each tile's samples (ties: smallest index)
    counts = np.stack([((cs == cs[..., k : k + 1]) & (cs > 0)).sum(-1) * (cs[..., k] > 0) for k in range(cs.shape[-1])], -1)
    best = counts.max(-1, keepdims=True)
    cand = np.where((counts == best) & (best > 0), cs, np.iinfo(np.int64).max)
    grid = np.where(best[..., 0] > 0, cand.min(-1), 0).astype(np.int64)
    grid[~land] = 0
    # land tiles with no polygon: nearest country within 5 tiles (ring by ring)
    missing = land & (grid == 0)
    for _ in range(5):
        if not missing.any():
            break
        best = np.zeros_like(grid)
        for dy, dx in [(-1, 0), (1, 0), (0, -1), (0, 1), (-1, -1), (-1, 1), (1, -1), (1, 1)]:
            sh = np.roll(grid, dx, axis=1)
            if dy:
                sh = np.roll(sh, dy, axis=0)
                if dy > 0:
                    sh[0, :] = 0
                else:
                    sh[-1, :] = 0
            best = np.where(best == 0, sh, best)
        fill = missing & (best > 0)
        grid[fill] = best[fill]
        missing = land & (grid == 0)
    # renumber to only the countries actually used, sorted by name
    used = sorted(set(grid[grid > 0].tolist()), key=lambda i: uniq[i - 1])
    remap = np.zeros(len(uniq) + 1, dtype=np.int64)
    for new, old in enumerate(used, 1):
        remap[old] = new
    return remap[grid], [uniq[i - 1] for i in used]


# ---------------------------------------------------------------- terrain classification
def neighbours_any(mask, radius):
    """True where any tile within `radius` (Euclidean, x wraps) is set."""
    out = np.zeros_like(mask)
    for dy in range(-radius, radius + 1):
        for dx in range(-radius, radius + 1):
            if dx * dx + dy * dy > radius * radius + 0.5:
                continue
            sh = np.roll(mask, dx, axis=1)
            if dy > 0:
                sh = np.vstack([np.zeros((dy, W), bool), sh[:-dy]])
            elif dy < 0:
                sh = np.vstack([sh[-dy:], np.zeros((-dy, W), bool)])
            out |= sh
    return out


def fill_nearest(values, valid):
    """Fill invalid tiles with the value of a nearby valid tile (repeated dilation)."""
    values = values.copy()
    valid = valid.copy()
    for _ in range(50):
        if valid.all():
            break
        acc = np.zeros(values.shape, np.float64)
        n = np.zeros(valid.shape, np.float64)
        for dy, dx in [(-1, 0), (1, 0), (0, -1), (0, 1)]:
            v = np.roll(np.roll(valid, dx, 1), dy, 0)
            s = np.roll(np.roll(values, dx, 1), dy, 0)
            acc += s * v[..., None] if values.ndim == 3 else s * v
            n += v
        new = (~valid) & (n > 0)
        if values.ndim == 3:
            values[new] = acc[new] / n[new][:, None]
        else:
            values[new] = acc[new] / n[new]
        valid |= new
    return values


def classify(land, col, emean, ep90, ep10, latg, country, countries):
    r, g, b = col[..., 0], col[..., 1], col[..., 2]
    L = (r + g + b) / 3
    mx = np.maximum(np.maximum(r, g), b)
    mn = np.minimum(np.minimum(r, g), b)
    sat = mx - mn
    alat = np.abs(latg)
    T = np.full((H, W), "p", dtype="<U1")

    # base land cover from colour. In NE1, r - g separates humid (green, negative)
    # from arid (tan/pink, positive); polar tundra is a low-saturation grey.
    rg = r - g
    T[rg <= -10] = "f"
    T[(rg <= -18) & (alat < 20)] = "j"
    T[(rg >= 5) & (L >= 195)] = "d"
    T[(sat < 14) & (alat >= 50)] = "t"
    T[(alat >= 64) & (T == "p")] = "t"
    T[(L >= 228) & (b >= r + 2) & (alat >= 45)] = "i"

    # elevation overrides
    relief = ep90 - ep10
    mountains = ((emean >= 2000) & ((relief >= 400) | (emean >= 3000))) | ((relief >= 1300) & (ep90 >= 1800))
    hills = ((emean >= 1000) & (relief >= 300)) | ((relief >= 700) & (ep90 >= 800)) | (emean >= 1800)
    # deserts stay desert unless high and rugged (Gobi, Iranian plateau, Atacama)
    flat_desert = (T == "d") & (((relief < 700) & (emean < 2000)) | (emean < 1500))
    keep_ice = T == "i"
    T[hills & ~flat_desert & ~keep_ice] = "h"
    T[mountains & ~keep_ice] = "m"

    T[~land] = "w"
    return T


# ---------------------------------------------------------------- colours
def rgb_to_hsv(c):
    c = c / 255.0
    mx, mn = c.max(-1), c.min(-1)
    d = mx - mn
    h = np.zeros(mx.shape)
    m = d > 1e-9
    r, g, b = c[..., 0], c[..., 1], c[..., 2]
    i = m & (mx == r)
    h[i] = ((g - b)[i] / d[i]) % 6
    i = m & (mx == g) & ~(mx == r)
    h[i] = (b - r)[i] / d[i] + 2
    i = m & (mx == b) & ~(mx == r) & ~(mx == g)
    h[i] = (r - g)[i] / d[i] + 4
    h /= 6
    s = np.where(mx > 0, d / np.maximum(mx, 1e-9), 0)
    return np.stack([h, s, mx], -1)


def hsv_to_rgb(hsv):
    h, s, v = hsv[..., 0], hsv[..., 1], hsv[..., 2]
    i = np.floor(h * 6).astype(int) % 6
    f = h * 6 - np.floor(h * 6)
    p, q, t = v * (1 - s), v * (1 - f * s), v * (1 - (1 - f) * s)
    out = np.zeros(h.shape + (3,))
    for k, (a, b_, c) in enumerate([(v, t, p), (q, v, p), (p, v, t), (p, q, v), (t, p, v), (v, p, q)]):
        sel = i == k
        out[sel] = np.stack([a[sel], b_[sel], c[sel]], -1)
    return out * 255


def land_colors(col, emean, land, terrain):
    hsv = rgb_to_hsv(col)
    # NE1 is pastel; boost saturation and contrast for a richer physical-map look
    hsv[..., 1] = np.clip(hsv[..., 1] * 2.2, 0, 0.72)
    hsv[..., 2] = np.clip((hsv[..., 2] - 0.5) * 1.3 + 0.42, 0, 1)
    c = hsv_to_rgb(hsv)
    # relief shading from the elevation grid (light from the north-west)
    e = np.where(land, np.maximum(emean, 0), 0)
    dzdx = (np.roll(e, -1, 1) - np.roll(e, 1, 1)) / 2
    dzdy = (np.vstack([e[1:], e[-1:]]) - np.vstack([e[:1], e[:-1]])) / 2
    shade = np.clip(-(dzdx + dzdy) / 1200.0, -0.22, 0.22)
    c = c * (1 + shade[..., None])
    snow = terrain == "i"
    c[snow] = c[snow] * 0.5 + np.array([240, 244, 248]) * 0.5
    return np.clip(c, 0, 255)


WATER_SHALLOW = np.array([104, 170, 212], float)
WATER_MID = np.array([52, 116, 178], float)
WATER_DEEP = np.array([30, 72, 140], float)


def water_ramp(t):
    t = np.clip(t, 0, 1)[..., None]
    a = WATER_SHALLOW + (WATER_MID - WATER_SHALLOW) * np.clip(t / 0.45, 0, 1)
    return np.where(t < 0.45, a, WATER_MID + (WATER_DEEP - WATER_MID) * np.clip((t - 0.45) / 0.55, 0, 1))


def kmeans(x, k, iters=40, seed=1):
    rng = np.random.default_rng(seed)
    # k-means++ init
    cent = [x[rng.integers(len(x))]]
    d2 = ((x - cent[0]) ** 2).sum(1)
    for _ in range(1, k):
        cent.append(x[rng.choice(len(x), p=d2 / d2.sum())])
        d2 = np.minimum(d2, ((x - cent[-1]) ** 2).sum(1))
    cent = np.array(cent)
    for _ in range(iters):
        lab = np.argmin(((x[:, None, :] - cent[None]) ** 2).sum(-1), 1)
        for j in range(k):
            m = lab == j
            if m.any():
                cent[j] = x[m].mean(0)
    lab = np.argmin(((x[:, None, :] - cent[None]) ** 2).sum(-1), 1)
    return cent, lab


# ---------------------------------------------------------------- encoding
def idx_char(i):
    """Palette index (1..90) -> character. Bytes 35..91 then 94..126 (skips '\\' and ']')."""
    assert 1 <= i <= 90
    return chr(i + 34) if i <= 57 else chr(i + 36)


def main():
    land = land_mask()
    rivers = river_mask() & land
    land &= ~rivers
    if not WRAP:
        land[:, 0] = False  # column 0 walls off a continent map (Sim makes it void)
        rivers[:, 0] = False
    land, rivers = connect_rivers(land, rivers)
    runs = runs_of(land)
    log("land tiles:", int(land.sum()), "runs:", len(runs))

    col, frac, col_all = ne1_tile_colors()
    log("NE1 colours done")
    emean, ep90, emin, ep10 = elevation_stats()
    log("elevation done")
    country, countries = country_grid(land)
    log("countries:", len(countries))

    latg = np.repeat(tile_lat[:, None], W, 1)
    # land tiles with no NE1 land pixels (coast mismatch) borrow neighbour colours
    col = fill_nearest(col, frac > 0.15)
    terrain = classify(land, col, emean, ep90, ep10, latg, country, countries)

    # water: shallow within 2 tiles of land or shallower than 200 m (lakes included)
    near = neighbours_any(land, 2)
    depth = np.where(land, 0, -emean)
    water = ~land
    terrain[water] = np.where((near | (depth < 200))[water], "s", "w")

    # ---- colours
    lc = land_colors(col, emean, land, terrain)
    land_pts = lc[land]
    extra = [RIVER_COLOR] if WRAP else [RIVER_COLOR, VOID_COLOR]  # palette slots for rivers (and the void edge)
    k_land = MAX_COLORS - WATER_COLORS - len(extra)
    cent, lab = kmeans(land_pts, k_land)
    # water: depth bins on a log scale; coast-adjacent water a touch lighter
    t = np.log1p(np.maximum(depth, 0) / 40.0) / np.log1p(6000 / 40.0)
    t = np.where(neighbours_any(land, 1), np.minimum(t, 0.12), t)
    wbin = np.clip(np.round(t * (WATER_COLORS - 1)), 0, WATER_COLORS - 1).astype(int)
    wcols = water_ramp(np.arange(WATER_COLORS) / (WATER_COLORS - 1))
    palette = np.vstack([wcols, extra, cent])
    palette = np.clip(np.round(palette), 0, 255).astype(int)
    pidx = np.zeros((H, W), int)
    pidx[water] = wbin[water] + 1
    pidx[rivers] = WATER_COLORS + 1
    pidx[land] = lab + WATER_COLORS + 1 + len(extra)
    if not WRAP:
        pidx[:, 0] = WATER_COLORS + 2
        terrain[:, 0] = "w"

    # ---- write module
    color_rows = ["".join(idx_char(int(i)) for i in row) for row in pidx]
    terrain_rows = ["".join(row) for row in terrain]
    flat = country.reshape(-1)
    cruns = []
    cur, n = int(flat[0]), 0
    for v in flat:
        v = int(v)
        if v == cur:
            n += 1
        else:
            cruns.append("%d:%d" % (cur, n))
            cur, n = v, 1
    cruns.append("%d:%d" % (cur, n))

    def lua_str(s):
        assert '"' not in s and "\\" not in s
        return '"%s"' % s

    out = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "src", "shared", MODULE + ".luau")
    with open(out, "w", encoding="utf-8") as f:
        f.write("-- GENERATED by tools/make_worldmap.py. Do not edit by hand.\n")
        f.write("-- %s map, equirectangular, lat %.2f to %.2f, lon %.1f to %.1f, tile centres.\n" % (MAP_NAME, LAT_TOP, LAT_BOTTOM, LON_LEFT, LON_RIGHT))
        if not WRAP:
            f.write("-- Wrap = false: no east-west wrap; Sim turns column 0 into void (not land, not water).\n")
        f.write("-- Sources: global-land-mask (land/water), Natural Earth NE1_50M_SR_W (colours,\n")
        f.write("-- land cover), Natural Earth 10m admin-0 countries, AWS terrain tiles (elevation).\n")
        f.write("-- Runs: run lengths alternating water, land, water, ... starting with water.\n")
        f.write("-- Palette: {r, g, b} 0..255. ColorRows[y][x] -> palette index from the byte b:\n")
        f.write("--   b in 35..91  (#..[) : index = b - 34   (1..57)\n")
        f.write("--   b in 94..126 (^..~) : index = b - 36   (58..90)   (bytes 92 '\\' and 93 ']' unused)\n")
        f.write("-- TerrainRows letters: w deep ocean, s shallow water/coast/lake, p plains, f forest,\n")
        f.write("--   j jungle, d desert, t tundra, h hills, m mountains, i ice/snow.\n")
        f.write("-- Countries: names, 1-based. CountryRuns: \"idx:count,...\" row-major, 0 = none/water.\n")
        f.write("return {\n\tName = \"%s\",\n\tWidth = %d,\n\tHeight = %d,\n\tLatTop = %s,\n\tLatBottom = %s,\n" % (MAP_NAME, W, H, LAT_TOP, LAT_BOTTOM))
        f.write("\tLonLeft = %s,\n\tLonRight = %s,\n\tWrap = %s,\n" % (LON_LEFT, LON_RIGHT, "true" if WRAP else "false"))
        f.write('\tRuns = "%s",\n' % ",".join(map(str, runs)))
        f.write("\tPalette = {\n")
        for c in palette:
            f.write("\t\t{ %d, %d, %d },\n" % tuple(c))
        f.write("\t},\n\tColorRows = {\n")
        for row in color_rows:
            f.write("\t\t%s,\n" % lua_str(row))
        f.write("\t},\n\tTerrainRows = {\n")
        for row in terrain_rows:
            f.write("\t\t%s,\n" % lua_str(row))
        f.write("\t},\n\tCountries = {\n")
        for name in countries:
            assert '"' not in name and "\\" not in name
            f.write('\t\t"%s",\n' % name)
        f.write("\t},\n")
        f.write('\tCountryRuns = "%s",\n' % ",".join(cruns))
        f.write("}\n")
    log("wrote", os.path.normpath(out), os.path.getsize(out), "bytes")
    letters, counts = np.unique(terrain, return_counts=True)
    log("terrain:", dict(zip(letters.tolist(), counts.tolist())))

    if PREVIEW:
        from PIL import Image

        os.makedirs(PREVIEW, exist_ok=True)
        img = palette[pidx - 1].astype(np.uint8)
        Image.fromarray(img).resize((W * 4, H * 4), Image.NEAREST).save(os.path.join(PREVIEW, "colors.png"))
        flatc = {
            "w": (20, 50, 110), "s": (70, 130, 200), "p": (170, 210, 100), "f": (30, 110, 40),
            "j": (0, 70, 20), "d": (235, 205, 120), "t": (150, 150, 120), "h": (170, 120, 70),
            "m": (110, 70, 50), "i": (250, 250, 255),
        }
        timg = np.array([[flatc[c] for c in row] for row in terrain], np.uint8)
        Image.fromarray(timg).resize((W * 4, H * 4), Image.NEAREST).save(os.path.join(PREVIEW, "terrain.png"))
        log("previews in", PREVIEW)


if __name__ == "__main__":
    main()
