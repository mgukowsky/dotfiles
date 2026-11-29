-- Byte <-> value conversions for the memory view.
-- LuaJIT's ffi reinterprets the bytes as C types, which gives exact 64-bit integers (Lua numbers are doubles).
local ffi = require("ffi")
local bit = require("bit")

local M = {}

---@class dapmem.Format
---@field id string
---@field label string
---@field kind "hex"|"signed"|"unsigned"|"float"
---@field size integer bytes
---@field ctype string C type the bytes are reinterpreted as
---@field width integer display width

M.list = {} ---@type dapmem.Format[]
M.by_id = {} ---@type table<string, dapmem.Format>

local function add(id, label, kind, size, ctype, width)
  local f = { id = id, label = label, kind = kind, size = size, ctype = ctype, width = width }
  M.list[#M.list + 1] = f
  M.by_id[id] = f
end

local LOG10_2 = math.log10(2)
for _, k in ipairs({ { "x", "hex", "hex" }, { "d", "signed integer", "signed" }, { "u", "unsigned integer", "unsigned" } }) do
  for _, size in ipairs({ 1, 2, 4, 8 }) do
    local bits = size * 8
    local width = (k[3] == "hex" and size * 2)
        or (k[3] == "unsigned" and math.ceil(bits * LOG10_2))
        or math.ceil((bits - 1) * LOG10_2) + 1 -- room for the sign
    add(k[1] .. size, ("%d-byte %s"):format(size, k[2]), k[3], size,
      (k[3] == "signed" and "int" or "uint") .. bits .. "_t", width)
  end
end
add("f4", "32-bit floating point", "float", 4, "float", 14)
add("f8", "64-bit floating point", "float", 8, "double", 23)

local SCRATCH = ffi.new("uint8_t[8]")
local UINT = { [1] = "uint8_t", [2] = "uint16_t", [4] = "uint32_t", [8] = "uint64_t" }

--- Reinterpret little-endian bytes as `ctype`
local function load(le, ctype)
  for i = 1, #le do
    SCRATCH[i - 1] = le[i]
  end
  return ffi.cast(ctype .. "*", SCRATCH)[0]
end

--- Format little-endian bytes according to `fmt`
---@param fmt dapmem.Format
---@param le integer[]
function M.format(fmt, le)
  if fmt.kind == "float" then
    -- Classify NaN/Inf from the raw bits first: LuaJIT NaN-boxes its values, so a NaN with a payload
    -- (e.g. bytes ff ff ff ff) can come back from the ffi as a *tagged* value such as `nil`.
    local total, mant = fmt.size * 8, fmt.size == 4 and 23 or 52
    local raw = load(le, UINT[fmt.size])
    local exp_mask = 2 ^ (total - mant - 1) - 1
    if bit.band(bit.rshift(raw, mant), exp_mask) == exp_mask then
      if bit.lshift(raw, total - mant) ~= 0 then
        return "nan"
      end
      return le[#le] >= 128 and "-inf" or "inf"
    end
    return string.format(fmt.size == 4 and "%.7g" or "%.15g", load(le, fmt.ctype))
  end
  local v = load(le, fmt.ctype)
  if fmt.kind == "hex" then
    return bit.tohex(v, fmt.size * 2)
  end
  return (tostring(v):gsub("U?LL$", ""))
end

--- Unsigned value of `le` as a Lua number, or nil if it doesn't fit exactly in a double
---@param le integer[]
---@return number?
function M.to_number(le)
  local v = load(le, UINT[#le])
  if type(v) == "number" then
    return v
  end
  return v < 2 ^ 53 and tonumber(v) or nil
end

--- Parse user input into `fmt.size` little-endian bytes
---@param fmt dapmem.Format
---@param input string
---@return integer[]? le, string? err
function M.parse(fmt, input)
  input = vim.trim(input)
  if fmt.kind == "float" then
    local v = tonumber(input)
    if not v then
      return nil, "not a number: " .. input
    end
    ffi.cast(fmt.ctype .. "*", SCRATCH)[0] = v
  else
    local base, neg, digits = 10, input:match("^([+-]?)(%d+)$")
    if fmt.kind == "hex" then
      base, neg, digits = 16, "", input:gsub("^0[xX]", ""):gsub("[_%s]", "")
      digits = digits:match("^%x+$")
    end
    if not digits then
      return nil, ("not a valid %s: %s"):format(fmt.label, input)
    end
    if neg == "-" and fmt.kind == "unsigned" then
      return nil, "unsigned value cannot be negative"
    end
    -- Accumulate in a uint64, checking against the largest magnitude the format allows
    local bits = fmt.size * 8
    local max = fmt.kind == "signed" and ffi.cast("uint64_t", 2 ^ (bits - 1)) - (neg == "-" and 0 or 1)
        or ffi.cast("uint64_t", bits == 64 and -1 or 2 ^ bits - 1)
    local acc = ffi.cast("uint64_t", 0)
    for c in digits:gmatch(".") do
      local d = tonumber(c, 16)
      if acc > (max - d) / base then
        return nil, ("value does not fit in %d byte(s)"):format(fmt.size)
      end
      acc = acc * base + d
    end
    ffi.cast("uint64_t*", SCRATCH)[0] = neg == "-" and -acc or acc
  end
  local le = {}
  for i = 1, fmt.size do
    le[i] = SCRATCH[i - 1]
  end
  return le
end

return M
