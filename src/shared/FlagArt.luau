--!strict
-- Client helper: every flag in one EditableImage atlas (built once, on first
-- use) and a function that points an ImageLabel at one flag.
--   local FlagArt = require(Shared.FlagArt)
--   FlagArt.apply(imageLabel, "fr")   -- France; nil / unknown code hides it

local AssetService = game:GetService("AssetService")
local Flags = require(script.Parent:WaitForChild("Flags"))

local FlagArt = {}

local COLS = 16
local cell: { [string]: Vector2 } = {}
local content: Content? = nil
local failed = false

local function build()
	if content or failed then
		return
	end
	local n = #Flags.Order
	local rows = math.ceil(n / COLS)
	local size = Vector2.new(COLS * Flags.W, rows * Flags.H)
	local ok, img = pcall(function()
		return AssetService:CreateEditableImage({ Size = size })
	end)
	if not ok or img == nil then
		failed = true
		warn("[Sporefall] flags need EditableImage (Allow Mesh / Image APIs)")
		return
	end
	local flagSize = Vector2.new(Flags.W, Flags.H)
	for k, code in Flags.Order do
		local px = Flags.decode(code)
		if px then
			local at = Vector2.new(((k - 1) % COLS) * Flags.W, ((k - 1) // COLS) * Flags.H)
			img:WritePixelsBuffer(at, flagSize, px)
			cell[code] = at
		end
	end
	content = Content.fromObject(img)
end

-- Show flag `code` on an ImageLabel (hidden if there is no such flag).
function FlagArt.apply(label: ImageLabel, code: string?)
	build()
	local at = if code then cell[code] else nil
	if not content or not at then
		label.Visible = false
		return
	end
	if label:GetAttribute("FlagCode") ~= code then
		label.ImageContent = content :: Content
		label.ImageRectOffset = at
		label.ImageRectSize = Vector2.new(Flags.W, Flags.H)
		label:SetAttribute("FlagCode", code)
	end
	label.Visible = true
end

-- A new flag ImageLabel (3:4 is not needed: flags are W x H = 4:3).
function FlagArt.new(parent: Instance?): ImageLabel
	local l = Instance.new("ImageLabel")
	l.Name = "Flag"
	l.BackgroundTransparency = 1
	l.BorderSizePixel = 0
	l.ScaleType = Enum.ScaleType.Stretch
	l.Active = false
	l.Visible = false
	local s = Instance.new("UIStroke")
	s.Color = Color3.new(0, 0, 0)
	s.Transparency = 0.4
	s.Thickness = 1
	s.Parent = l
	l.Parent = parent
	return l
end

FlagArt.Flags = Flags

-- Which flag each colony flies, from the server's Flags remote
-- ({ [tostring(id)] = code }). Call FlagArt.listen() once per client script;
-- FlagArt.Changed fires after each update.
local owners: { [number]: string } = {}
local changed = Instance.new("BindableEvent")
FlagArt.Changed = changed.Event
local listening = false

function FlagArt.listen()
	if listening then
		return
	end
	listening = true
	task.spawn(function()
		local net = game:GetService("ReplicatedStorage"):WaitForChild("SporefallNet")
		local r = net:WaitForChild("Flags", 30)
		if r and r:IsA("RemoteEvent") then
			r.OnClientEvent:Connect(function(map: any)
				if type(map) ~= "table" then
					return
				end
				table.clear(owners)
				for k, v in map do
					local id = tonumber(k)
					if id and type(v) == "string" then
						owners[id] = v
					end
				end
				changed:Fire()
			end)
		end
	end)
end

function FlagArt.codeFor(id: number): string?
	return owners[id]
end

return FlagArt
