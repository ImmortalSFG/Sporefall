-- luau tests/flags_test.luau
local Flags = require("../src/shared/Flags")
local n, bad = 0, 0
for _, code in Flags.Order do
	local b = Flags.decode(code)
	n += 1
	if not b or buffer.len(b) ~= Flags.W * Flags.H * 4 or buffer.readu8(b, 3) ~= 255 then
		bad += 1
		print("FAIL", code)
	end
end
-- France: blue, white, red columns
local fr = Flags.decode(Flags.Country["France"]) :: buffer
local function px(b, x, y)
	local o = (y * Flags.W + x) * 4
	return buffer.readu8(b, o), buffer.readu8(b, o + 1), buffer.readu8(b, o + 2)
end
local r1, g1, b1 = px(fr, 2, 9)
local r3, g3, b3 = px(fr, 21, 9)
assert(b1 > r1 + 40 and b1 > g1, "France left is blue")
assert(r3 > 200 and b3 < 90, "France right is red")
print(string.format("%d flags decoded, %d bad", n, bad))
assert(bad == 0)
