-- Unit tests for values.lua (no debugger needed)
local H = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/helpers.lua")
local V = require("local.dap_memory.values")
local F = V.by_id

--- Big-endian hex string -> little-endian byte array (as read from memory)
local function le(hex)
  local t = {}
  for i = #hex - 1, 1, -2 do
    t[#t + 1] = tonumber(hex:sub(i, i + 1), 16)
  end
  return t
end

H.test("format table", function()
  local widths = {}
  for _, f in ipairs(V.list) do
    widths[#widths + 1] = f.id .. ":" .. f.width
  end
  H.eq(table.concat(widths, " "), "x1:2 x2:4 x4:8 x8:16 d1:4 d2:6 d4:11 d8:20 u1:3 u2:5 u4:10 u8:20 f4:14 f8:23", "ids and widths")
end)

H.test("integers", function()
  for _, c in ipairs({
    { "x1", "0a", "0a" }, { "x2", "beef", "beef" }, { "x4", "cafebabe", "cafebabe" },
    { "x8", "00007fffffffd138", "00007fffffffd138" }, { "x8", "ffffffffffffffff", "ffffffffffffffff" },
    { "u1", "ff", "255" }, { "u4", "ffffffff", "4294967295" }, { "u8", "ffffffffffffffff", "18446744073709551615" },
    { "d1", "80", "-128" }, { "d4", "80000000", "-2147483648" }, { "d8", "ffffffffffffffff", "-1" },
    { "d8", "8000000000000000", "-9223372036854775808" },
  }) do
    H.eq(V.format(F[c[1]], le(c[2])), c[3], c[1] .. " " .. c[2])
  end
end)

H.test("floats, including NaN/Inf (LuaJIT NaN-boxing regression)", function()
  for _, c in ipairs({
    { "f4", "3f800000", "1" }, { "f4", "41424344", "12.14142" }, { "f4", "00000001", "1.401298e-45" },
    { "f4", "ffffffff", "nan" }, { "f4", "7fc00001", "nan" }, { "f4", "7f800000", "inf" }, { "f4", "ff800000", "-inf" },
    { "f8", "400921fb54442d18", "3.14159265358979" }, { "f8", "ffffffffffffffff", "nan" },
    { "f8", "7ff0000000000000", "inf" }, { "f8", "fff0000000000000", "-inf" },
  }) do
    H.eq(V.format(F[c[1]], le(c[2])), c[3], c[1] .. " " .. c[2])
  end
  -- Arbitrary bit patterns must always format to a string (NaN payloads used to come back as nil)
  for _, top in ipairs({ 0xff, 0x7f, 0x80, 0x00 }) do
    for b = 0, 255, 5 do
      H.eq(type(V.format(F.f4, { 0x12, 0x34, b, top })), "string", ("f4 type %02x%02x"):format(top, b))
      H.eq(type(V.format(F.f8, { 1, 2, 3, 4, 5, 6, b, top })), "string", ("f8 type %02x%02x"):format(top, b))
    end
  end
end)

H.test("to_number", function()
  H.eq(V.to_number(le("00007fffffffd138")), 0x7fffffffd138, "user-space pointer")
  H.eq(V.to_number(le("ffffffffffffffff")), nil, "beyond 2^53")
end)

H.test("parse round-trips", function()
  for _, c in ipairs({
    { "u8", "18446744073709551615" }, { "d8", "-9223372036854775808" }, { "d8", "9223372036854775807" },
    { "d4", "-42" }, { "x4", "0xcafebabe" }, { "x8", "00007fffffffd138" }, { "x8", "0xffffffffffffffff" },
    { "u2", "65535" }, { "d1", "-128" }, { "d1", "127" }, { "f8", "3.14159265358979" }, { "f4", "1.5" }, { "x1", "0x0a" },
  }) do
    local bytes, err = V.parse(F[c[1]], c[2])
    H.eq(bytes and V.format(F[c[1]], bytes), (c[2]:gsub("^0x", "")), ("%s %s (err: %s)"):format(c[1], c[2], tostring(err)))
  end
end)

H.test("parse rejects invalid input", function()
  for _, c in ipairs({
    { "u2", "65536" }, { "u4", "-1" }, { "x2", "12345" }, { "d1", "128" }, { "d1", "-129" },
    { "d8", "9223372036854775808" }, { "u8", "18446744073709551616" }, { "x4", "xyz" }, { "d4", "1.5" }, { "f4", "abc" },
  }) do
    local bytes, err = V.parse(F[c[1]], c[2])
    H.check(bytes == nil and err ~= nil, ("%s should reject %s"):format(c[1], c[2]))
  end
end)

H.finish()
