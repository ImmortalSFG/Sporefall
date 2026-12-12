--!strict
-- Client helper: Sporefall's glyphs (Icons.luau) in one EditableImage atlas.
--   IconArt.glyph(parent, "wall") -> an ImageLabel (white, tint with ImageColor3)

local AssetService = game:GetService("AssetService")
local Icons = require(script.Parent:WaitForChild("Icons"))

local IconArt = {}

local content: Content? = nil
local cell: { [string]: Vector2 } = {}
local failed = false

local function build()
	if content or failed then
		return
	end
	local S = Icons.S
	local ok, img = pcall(function()
		return AssetService:CreateEditableImage({ Size = Vector2.new(S * #Icons.Order, S) })
	end)
	if not ok or img == nil then
		failed = true
		return
	end
	for k, name in Icons.Order do
		local px = Icons.decode(name)
		if px then
			local at = Vector2.new((k - 1) * S, 0)
			img:WritePixelsBuffer(at, Vector2.new(S, S), px)
			cell[name] = at
		end
	end
	content = Content.fromObject(img)
end

-- Point an ImageLabel at a glyph (hidden if unknown).
function IconArt.apply(label: ImageLabel, name: string)
	build()
	local at = cell[name]
	if not content or not at then
		label.Visible = false
		return
	end
	label.ImageContent = content :: Content
	label.ImageRectOffset = at
	label.ImageRectSize = Vector2.new(Icons.S, Icons.S)
	label.Visible = true
end

-- A new glyph ImageLabel filling its parent (size / position it as needed).
function IconArt.glyph(parent: Instance?, name: string): ImageLabel
	local l = Instance.new("ImageLabel")
	l.Name = "Glyph"
	l.BackgroundTransparency = 1
	l.BorderSizePixel = 0
	l.AnchorPoint = Vector2.new(0.5, 0.5)
	l.Position = UDim2.fromScale(0.5, 0.5)
	l.Size = UDim2.fromScale(0.72, 0.72)
	l.ScaleType = Enum.ScaleType.Fit
	l.Active = false
	IconArt.apply(l, name)
	l.Parent = parent
	return l
end

return IconArt
