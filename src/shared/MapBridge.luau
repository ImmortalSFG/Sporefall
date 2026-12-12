--!strict
-- A plain table shared by the client scripts (one require = one table per
-- client). MapView fills it once the map is up; Extras.client.luau reads it
-- to draw ships, hyphae, alerts and emotes in the map's own overlay:
--   ready: boolean
--   overlay: Frame             drawn above the map image, follows pan / zoom
--   width, height: number      map size in tiles
--   toScreen(x, y) -> (Vector2, number)   tile coordinates (centre = +0.5) to
--                              overlay pixels, plus the size of one tile in px
--   tileAt(screen: Vector2) -> number?    the tile under a screen point
--   mouseTile() -> number?     the tile under the mouse
--   ownerAt(i) -> number       owner code of tile i as the client sees it
--   myId() -> number?
--   share() -> number          the send share picked on the HUD (0..1)
--   colorOf(id) -> Color3      a colony's map colour
--   toast(text, color?)        MapView's short message line
-- Phase 6 skins (MapView sets the first two; Cosmetics.client.luau the rest):
--   ownerBuf: buffer           MapView's live owner grid (u8 per tile), read only
--   markDirty(i)               repaint tile i next frame
--   skinOf: { [id]: string }   equipped skin id per colony (Skins.luau)
--   effectOf: { [id]: string } equipped border effect id per colony
--   paintCosmetic(o, i, edge, blend, br, bg, bb, cr, cg, cb) -> r, g, b
--                              MapView's paint() calls it for tiles of colonies in
--                              skinOf / effectOf (base terrain + colony colour in)
-- Phase 6 (sound): a tiny event signal any client script may use. MapView
-- emits "plant" when you click to plant / move / replant your colony; Sound.client
-- listens. emit(name, ...) / on(fn(name, ...)) -> disconnect function.
local MapBridge: { [string]: any } = {}
local listeners: { [number]: (string, ...any) -> () } = {}
local nextListener = 0
MapBridge.emit = function(name: string, ...: any)
	for _, fn in listeners do
		task.spawn(fn, name, ...)
	end
end
MapBridge.on = function(fn: (string, ...any) -> ()): () -> ()
	nextListener += 1
	local key = nextListener
	listeners[key] = fn
	return function()
		listeners[key] = nil
	end
end
return MapBridge
