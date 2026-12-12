--!strict
-- Phase 6: territory skins and border effects, server side. Cosmetic only:
-- nothing here touches the Sim. GameServer calls:
--   Cosmetics.init(ctx)                    once
--   Cosmetics.playerJoined(plr)            loads owned + equipped (DataStore)
--   Cosmetics.playerLeft(plr)              saves and forgets the player
--   Cosmetics.broadcast()                  colony ids may have changed (broadcastNames)
--   Cosmetics.processReceipt(info, plr) -> boolean?
--       nil = not a cosmetics product; true = granted; false = retry later
--
-- Remote SporefallNet.Cosmetics (RemoteEvent):
--   server -> all:  ("map", { [tostring(colonyId)] = { s = skinId?, e = effectId? } })
--   server -> one:  ("you", { owned = { [itemId] = true }, skin = id?, effect = id? })
--   client -> server: ("hello")                 send me the map and my locker
--                     ("equip", "skin" | "effect", itemId | "")   "" = none
--                     ("buy", itemId)           Robux prompt (pass or product)
-- Ownership: free items, everything in Studio, items whose Config ids are both
-- 0 when Config.Skins.FreeWhenUnset, owned game passes, and developer
-- products bought before (saved in the SporefallCosmetics DataStore).
-- Wild colonies are never players, so they always stay plain.

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local MarketplaceService = game:GetService("MarketplaceService")
local DataStoreService = game:GetService("DataStoreService")

local Shared = ReplicatedStorage:WaitForChild("Shared")
local Config = require(Shared:WaitForChild("Config")) :: any
local Skins = require(Shared:WaitForChild("Skins"))

export type Context = {
	net: Folder,
	idOf: { [Player]: number },
	notice: (Player, string, string) -> (),
}

type Save = { owned: { string }, skin: string?, effect: string? }

local Cosmetics = {}

local ctx: Context = nil :: any
local remote: RemoteEvent = nil :: any
local store: DataStore? = nil
local bought: { [number]: { [string]: boolean } } = {} -- userId -> products bought
local passCache: { [number]: { [string]: boolean } } = {} -- userId -> pass id checks
local equipped: { [number]: { skin: string?, effect: string? } } = {}
local loaded: { [number]: boolean } = {}
local lastEquip: { [Player]: number } = {}
local saveQueued: { [number]: boolean } = {}
local lastMapKey = ""

local function cfg(): any
	return Config.Skins or {}
end

local function ids(itemId: string): (number, number)
	local e = (cfg().Items or {})[itemId]
	if type(e) ~= "table" then
		return 0, 0
	end
	return if type(e.pass) == "number" then e.pass else 0, if type(e.product) == "number" then e.product else 0
end

local function owns(plr: Player, itemId: string): boolean
	local it = Skins.get(itemId)
	if not it then
		return false
	end
	if it.free or RunService:IsStudio() then
		return true
	end
	local pass, product = ids(itemId)
	if pass == 0 and product == 0 and cfg().FreeWhenUnset ~= false then
		return true
	end
	local uid = plr.UserId
	if bought[uid] and bought[uid][itemId] then
		return true
	end
	if pass > 0 then
		local cache = passCache[uid] or {}
		passCache[uid] = cache
		if cache[itemId] == nil then
			local ok, res = pcall(function()
				return MarketplaceService:UserOwnsGamePassAsync(uid, pass)
			end)
			if not ok then
				return false -- try again next time instead of caching a failure
			end
			cache[itemId] = res == true
		end
		return cache[itemId]
	end
	return false
end

local function ownedSet(plr: Player): { [string]: boolean }
	local out: { [string]: boolean } = {}
	for _, list in { Skins.SkinOrder, Skins.EffectOrder } do
		for _, id in list do
			if owns(plr, id) then
				out[id] = true
			end
		end
	end
	return out
end

local function sendYou(plr: Player)
	local e = equipped[plr.UserId] or {}
	remote:FireClient(plr, "you", { owned = ownedSet(plr), skin = e.skin, effect = e.effect })
end

local function buildMap(): { [string]: { s: string?, e: string? } }
	local out = {}
	if cfg().Enabled == false then
		return out
	end
	for _, plr in Players:GetPlayers() do
		local id = ctx.idOf[plr]
		local e = equipped[plr.UserId]
		if id and e and (e.skin or e.effect) then
			out[tostring(id)] = { s = e.skin, e = e.effect }
		end
	end
	return out
end

local function mapKey(m: { [string]: { s: string?, e: string? } }): string
	local keys = {}
	for k, v in m do
		table.insert(keys, k .. "=" .. (v.s or "") .. "/" .. (v.e or ""))
	end
	table.sort(keys)
	return table.concat(keys, ";")
end

function Cosmetics.broadcast(force: boolean?)
	if not remote then
		return
	end
	local m = buildMap()
	local key = mapKey(m)
	if force or key ~= lastMapKey then
		lastMapKey = key
		remote:FireAllClients("map", m)
	end
end

local function saveData(plr: Player): boolean
	if not store then
		return true
	end
	local uid = plr.UserId
	local e = equipped[uid] or {}
	local mine = bought[uid] or {}
	local ok = pcall(function()
		(store :: DataStore):UpdateAsync(tostring(uid), function(old: any): any
			local owned: { [string]: boolean } = {}
			if type(old) == "table" and type(old.owned) == "table" then
				for _, id in old.owned do
					if type(id) == "string" then
						owned[id] = true
					end
				end
			end
			for id in mine do
				owned[id] = true
			end
			local list = {}
			for id in owned do
				table.insert(list, id)
			end
			table.sort(list)
			return { owned = list, skin = e.skin, effect = e.effect } :: Save
		end)
	end)
	return ok
end

-- Equip changes are saved a few seconds later (and on leave), not per click.
local function queueSave(plr: Player)
	local uid = plr.UserId
	if saveQueued[uid] then
		return
	end
	saveQueued[uid] = true
	task.delay(8, function()
		saveQueued[uid] = nil
		if plr.Parent then
			saveData(plr)
		end
	end)
end

local function loadData(plr: Player)
	local uid = plr.UserId
	bought[uid] = bought[uid] or {}
	equipped[uid] = equipped[uid] or {}
	if store then
		local ok, data = pcall(function()
			return (store :: DataStore):GetAsync(tostring(uid))
		end)
		if ok and type(data) == "table" then
			if type(data.owned) == "table" then
				for _, id in data.owned do
					if type(id) == "string" and Skins.get(id) then
						bought[uid][id] = true
					end
				end
			end
			local e = equipped[uid]
			if type(data.skin) == "string" and Skins.isSkin(data.skin) and owns(plr, data.skin) then
				e.skin = data.skin
			end
			if type(data.effect) == "string" and Skins.isEffect(data.effect) and owns(plr, data.effect) then
				e.effect = data.effect
			end
		end
	end
	loaded[uid] = true
end

local function onEvent(plr: Player, op: any, a: any, b: any)
	if op == "hello" then
		sendYou(plr)
		remote:FireClient(plr, "map", buildMap())
	elseif op == "equip" then
		local now = os.clock()
		if now - (lastEquip[plr] or 0) < 0.25 then
			return
		end
		lastEquip[plr] = now
		local e = equipped[plr.UserId]
		if not e or (a ~= "skin" and a ~= "effect") or type(b) ~= "string" then
			return
		end
		if b ~= "" then
			local okKind = if a == "skin" then Skins.isSkin(b) else Skins.isEffect(b)
			if not okKind then
				return
			end
			if not owns(plr, b) then
				ctx.notice(plr, "You don't own that yet", "bad")
				return
			end
		end
		local v: string? = if b == "" then nil else b
		if a == "skin" then
			e.skin = v
		else
			e.effect = v
		end
		sendYou(plr)
		Cosmetics.broadcast()
		queueSave(plr)
	elseif op == "buy" then
		if type(a) ~= "string" or not Skins.get(a) then
			return
		end
		if owns(plr, a) then
			sendYou(plr)
			return
		end
		local pass, product = ids(a)
		if pass > 0 then
			MarketplaceService:PromptGamePassPurchase(plr, pass)
		elseif product > 0 then
			MarketplaceService:PromptProductPurchase(plr, product)
		else
			ctx.notice(plr, "That item isn't on sale yet", "bad")
		end
	end
end

function Cosmetics.init(c: Context)
	ctx = c
	remote = Instance.new("RemoteEvent")
	remote.Name = "Cosmetics"
	remote.Parent = c.net
	store = (function(): DataStore?
		local ok, s = pcall(function()
			return DataStoreService:GetDataStore("SporefallCosmetics")
		end)
		return if ok then s else nil
	end)()
	remote.OnServerEvent:Connect(onEvent)
	MarketplaceService.PromptGamePassPurchaseFinished:Connect(function(plr: Player, passId: number, ok: boolean)
		if not ok then
			return
		end
		for _, list in { Skins.SkinOrder, Skins.EffectOrder } do
			for _, id in list do
				local pass = ids(id)
				if pass > 0 and pass == passId then
					local cache = passCache[plr.UserId] or {}
					passCache[plr.UserId] = cache
					cache[id] = true
					local it = Skins.get(id)
					ctx.notice(plr, (if it then it.name else id) .. " unlocked! Equip it in COSMETICS", "good")
					sendYou(plr)
				end
			end
		end
	end)
end

function Cosmetics.playerJoined(plr: Player)
	task.spawn(function()
		loadData(plr)
		if plr.Parent then
			sendYou(plr)
			Cosmetics.broadcast()
		end
	end)
end

function Cosmetics.playerLeft(plr: Player)
	local uid = plr.UserId
	if loaded[uid] then
		task.spawn(saveData, plr)
	end
	task.defer(function()
		bought[uid] = nil
		passCache[uid] = nil
		equipped[uid] = nil
		loaded[uid] = nil
		Cosmetics.broadcast()
	end)
	lastEquip[plr] = nil
end

function Cosmetics.processReceipt(info: any, plr: Player): boolean?
	local productId = info.ProductId
	if type(productId) ~= "number" or productId <= 0 then
		return nil
	end
	for _, list in { Skins.SkinOrder, Skins.EffectOrder } do
		for _, id in list do
			local _, product = ids(id)
			if product == productId then
				if not loaded[plr.UserId] then
					return false -- data not loaded yet: Roblox retries later
				end
				bought[plr.UserId][id] = true
				if not saveData(plr) then
					bought[plr.UserId][id] = nil
					return false
				end
				local it = Skins.get(id)
				ctx.notice(plr, (if it then it.name else id) .. " unlocked! Equip it in COSMETICS", "good")
				sendYou(plr)
				return true
			end
		end
	end
	return nil
end

return Cosmetics
