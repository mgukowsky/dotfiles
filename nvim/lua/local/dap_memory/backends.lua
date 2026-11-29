--[[
  DAP plumbing for the memory view. All functions here must run inside a coroutine.

  DAP only standardizes reading/writing bytes; there is no request for "address -> symbol" or
  "variable -> address", so those go through a per-adapter backend:
    * codelldb:      LLDB's Python API via codelldb's `/py` expression prefix (see codelldb.py)
    * gdb / cppdbg:  `&(expr)` / `sizeof(expr)` evaluation plus `info symbol` in the REPL context
    * anything else: `&(expr)` evaluation plus `disassemble { resolveSymbols = true }`
--]]

local M = {}

local PAGE = 4096

---@class dapmem.Candidate
---@field label string
---@field addr number
---@field file string? declaration site, "path:line"

---@class dapmem.Var
---@field addr number
---@field size integer
---@field name string
---@field depth integer 0 for top-level variables, >0 for fields/elements

---@alias dapmem.Symbol {text: string, is_symbol: boolean}|false

---@class dapmem.Backend
---@field name string
---@field broken boolean? set when the backend discovers it can't work (e.g. codelldb without Python)
---@field resolve fun(self, s: dap.Session, expr: string, mode: "value"|"location"): dapmem.Candidate[]?, string?
---@field symbolize fun(self, s: dap.Session, addrs: number[]): table<string, dapmem.Symbol>
---@field variables fun(self, s: dap.Session, depth: integer, max: integer): dapmem.Var[]
---@field locations? fun(self, s: dap.Session, start: number, len: integer): {addr: number, name: string}[], string?

-- Argument tables of requests issued here, so the view's listeners can ignore them
M.own_requests = setmetatable({}, { __mode = "k" })

function M.hex(n)
  return string.format("0x%x", n)
end

--- Key for per-address caches
function M.key(n)
  return string.format("%x", n)
end

--- "0x..." or decimal -> number; nil if malformed or not exactly representable as a double
function M.parse_number(s)
  s = vim.trim(s or "")
  local h = s:match("^0[xX](%x+)$")
  local n = h and #h:gsub("^0+", "") <= 13 and tonumber(h, 16) or (s:match("^%d+$") and tonumber(s))
  return n and n < 2 ^ 53 and n or nil
end

function M.request(s, command, args)
  return s:request(command, args)
end

local function evaluate(s, expression, context)
  local fid = s.current_frame and s.current_frame.id
  return M.request(s, "evaluate", { expression = expression, frameId = fid, context = context or "watch" })
end

--- Address in an evaluate response: memoryReference, the first hex number (gdb prints `0x5555 <sym>`),
--- or a plain integer
local function result_number(res)
  if not res or type(res.result) ~= "string" then
    return nil
  end
  local h = res.result:match("0[xX]%x+")
  return M.parse_number(res.memoryReference) or (h and M.parse_number(h))
      or M.parse_number(res.result:match("^%s*(%d+)%s*$"))
end

--------------------------------------------------------------------------------
-- codelldb
--------------------------------------------------------------------------------

local CHUNK = 1000
local PY_SOURCE = vim.fs.joinpath(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)), "codelldb.py")

---@class dapmem.LldbBackend : dapmem.Backend
---@field installed boolean
local Lldb = { name = "codelldb" }
Lldb.__index = Lldb

--- Call `lldb._nvmem.<call>` and decode its JSON result
---@return any? result, string? err
function Lldb:py(s, call)
  if not self.installed then
    local code = vim.base64.encode(table.concat(vim.fn.readfile(PY_SOURCE), "\n"))
    local err = evaluate(s, ("/py exec(__import__('base64').b64decode('%s').decode(), globals())"):format(code))
    if err then
      self.broken = true
      return nil, "codelldb Python unavailable: " .. tostring(err.message)
    end
    self.installed = true
  end
  local err, res = evaluate(s, "/py lldb._nvmem." .. call)
  local token, n = (not err and res.result or ""):match("(%d+):(%d+)") -- results look like `"token:length"`
  if not token then
    return nil, err and err.message or res.result
  end
  local parts = {}
  for i = 0, tonumber(n) - 1, CHUNK do
    local e, r = evaluate(s, ("/py lldb._nvmem.chunk(%s, %d, %d)"):format(token, i, CHUNK))
    if e then
      return nil, e.message
    end
    parts[#parts + 1] = r.result:match('^"?B([%w+/=]*)"?$') or "" -- results look like `"B<base64>"`
  end
  local ok, decoded = pcall(vim.json.decode, vim.base64.decode(table.concat(parts)))
  return ok and decoded or nil, not ok and "failed to decode codelldb result" or nil
end

function Lldb:resolve(s, expr, mode)
  local res, err = self:py(s, ("resolve('%s', '%s')"):format(vim.base64.encode(expr), mode))
  return res and vim.tbl_map(function(c)
    return { label = c[1], addr = tonumber(c[2], 16), file = c[3] ~= "" and c[3] or nil }
  end, res), err
end

function Lldb:symbolize(s, addrs)
  local keys = vim.tbl_map(M.key, addrs)
  local res = self:py(s, ("symbolize('%s')"):format(table.concat(keys, ","))) or {}
  local out = {}
  for _, k in ipairs(keys) do
    local r = res[k]
    out[k] = (r and r[1] ~= "") and { text = r[1], is_symbol = r[2] } or false
  end
  return out
end

function Lldb:locations(s, start, len)
  local res = self:py(s, ("locations(%d, %d)"):format(start, len))
  if not res then
    return nil
  end
  local locs = vim.tbl_map(function(e) return { addr = tonumber(e[1], 16), name = e[2] } end, res.s)
  return locs, res.first ~= "" and res.first or nil
end

function Lldb:variables(s, depth, max)
  return vim.tbl_map(function(v)
    return { addr = tonumber(v[1], 16), size = v[2], name = v[3], depth = v[4] }
  end, self:py(s, ("variables(%d, %d)"):format(depth, max)) or {})
end

--------------------------------------------------------------------------------
-- gdb, cppdbg and everything else
--------------------------------------------------------------------------------

---@class dapmem.GenericBackend : dapmem.Backend
---@field info_symbol boolean use `info symbol` (gdb) instead of `disassemble` to symbolize
---@field repl_prefix string prefix for REPL commands ("-exec " for cppdbg)
local Generic = {}
Generic.__index = Generic

function Generic:resolve(s, expr, mode)
  local direct = M.parse_number(expr)
  if direct then
    return { { label = expr, addr = direct } }
  end
  local inner = expr:match("^&%s*(.+)$")
  local target = inner or expr
  local function looks_like_fn(res)
    return (res.type or ""):match("fn") or (res.result or ""):match("^{.-}%s*0x")
  end
  -- Value semantics try the expression itself first; location semantics want `&(expr)`, except for
  -- functions, whose value is their address
  local attempts = { { target }, { "&(" .. target .. ")" } }
  if mode == "location" or inner then
    attempts = { attempts[2], { target, looks_like_fn } }
  end
  local last_err
  for _, a in ipairs(attempts) do
    local err, res = evaluate(s, a[1])
    local n = not err and (not a[2] or a[2](res)) and result_number(res)
    if n then
      return { { label = target, addr = n } }
    end
    last_err = last_err or (err and err.message)
  end
  return nil, last_err or ("could not resolve: " .. expr)
end

function Generic:symbolize(s, addrs)
  local out = {}
  for _, a in ipairs(addrs) do
    local sym = false ---@type dapmem.Symbol
    if self.info_symbol then
      local err, res = evaluate(s, self.repl_prefix .. "info symbol " .. M.hex(a), "repl")
      local name, section = (not err and res.result or ""):match("^(.-) in section (%S+)")
      if name and name ~= "" then
        name = name:gsub("%s*%+%s*(%d+)$", function(d) return string.format("+0x%x", tonumber(d)) end)
        sym = { text = name, is_symbol = true }
      elseif section then
        sym = { text = section, is_symbol = false }
      end
    else
      local err, res = M.request(s, "disassemble", { memoryReference = M.hex(a), instructionCount = 1, resolveSymbols = true })
      local ins = not err and res.instructions and res.instructions[1]
      if ins and (ins.symbol or "") ~= "" then
        sym = { text = ins.symbol, is_symbol = true }
      end
    end
    out[M.key(a)] = sym
  end
  return out
end

function Generic:variables(s, _, max)
  local frame = s.current_frame
  if not frame then
    return {}
  end
  -- Prefer the scopes nvim-dap already fetched; our own `scopes` request would re-trigger every
  -- `after.scopes` listener (including the view's, and dap-view's watch refresh)
  local scopes = frame.scopes
  if not scopes then
    local args = { frameId = frame.id }
    M.own_requests[args] = true
    local err, res = M.request(s, "scopes", args)
    scopes = not err and res.scopes or {}
  end
  local vars = {}
  for _, scope in ipairs(scopes) do
    if not scope.name:lower():match("regist") and not scope.expensive then
      local scope_vars = scope.variables
      if not scope_vars then
        local err, res = M.request(s, "variables", { variablesReference = scope.variablesReference })
        scope_vars = not err and res.variables or {}
      end
      for _, v in ipairs(scope_vars) do
        local name = v.evaluateName or v.name
        if #vars < math.min(max, 64) and name and not name:match("[<{ ]") then
          local _, ra = evaluate(s, "&(" .. name .. ")")
          local addr = result_number(ra)
          if addr then
            local _, rs = evaluate(s, "sizeof(" .. name .. ")")
            local size = tonumber((rs and rs.result or ""):match("^%s*(%d+)")) or 1
            vars[#vars + 1] = { addr = addr, size = math.max(size, 1), name = v.name, depth = 0 }
          end
        end
      end
    end
  end
  return vars
end

--------------------------------------------------------------------------------
-- Backend selection
--------------------------------------------------------------------------------

local cache = {} ---@type table<integer, dapmem.Backend>

---@param s dap.Session
---@return dapmem.Backend
function M.get(s)
  local b = cache[s.id]
  if b and not b.broken then
    return b
  end
  local cfg = s.config or {}
  ---@diagnostic disable-next-line: undefined-field
  local cmd = s.adapter and (s.adapter.command or (s.adapter.executable or {}).command) or ""
  local mi = cfg.MIMode or (cfg.linux or {}).MIMode or "gdb"
  local function generic(name, info_symbol, prefix)
    return setmetatable({ name = name, info_symbol = info_symbol, repl_prefix = prefix or "" }, Generic)
  end
  if b then -- broken codelldb
    b = generic("codelldb (no python)", false)
  elseif cfg.type == "codelldb" or cmd:match("codelldb") then
    b = setmetatable({ installed = false }, Lldb)
  elseif cfg.type == "cppdbg" and mi == "gdb" then
    b = generic("cppdbg", true, "-exec ")
  elseif cfg.type == "gdb" or cmd:match("gdb$") then
    b = generic("gdb", true)
  else
    b = generic(cfg.type or "generic", false)
  end
  cache[s.id] = b
  return b
end

function M.forget(session_id)
  cache[session_id] = nil
end

--- Call `method` on the session's backend (nil if unsupported), falling back to the generic backend
--- if codelldb's Python turns out to be unavailable
function M.call(s, method, ...)
  local b = M.get(s)
  if not b[method] then
    return nil
  end
  local r1, r2 = b[method](b, s, ...)
  if b.broken then
    return M.call(s, method, ...)
  end
  return r1, r2
end

--------------------------------------------------------------------------------
-- Memory reading
--------------------------------------------------------------------------------

--- Read `count` bytes at `addr`: a 0-based table of bytes, false for unreadable ones
---@return table<integer, integer|false>
function M.read_memory(s, addr, count)
  local bytes = {}
  local function unreadable(from, to)
    for i = from, to - 1 do
      bytes[i] = false
    end
  end
  local function page_end(off) -- offset of the end of the page containing `off`
    return (math.floor((addr + off) / PAGE) + 1) * PAGE - addr
  end

  local function read_range(off, len, depth)
    local err, res = M.request(s, "readMemory", { memoryReference = M.hex(addr + off), offset = 0, count = len })
    if err or not res then
      -- Some adapters (gdb) fail the whole request if any byte is unreadable: retry page by page
      if depth == 0 and page_end(off) < off + len then
        local o = off
        while o < off + len do
          local e = math.min(off + len, page_end(o))
          read_range(o, e - o, 1)
          o = e
        end
      else
        unreadable(off, off + len)
      end
      return
    end
    local start = M.parse_number(res.address) or (addr + off)
    local data = res.data and vim.base64.decode(res.data) or ""
    local skip = res.unreadableBytes or 0
    -- Memory protection is page-granular, so readable data followed by unreadable bytes must end on a
    -- page boundary; cppdbg returns one bogus extra byte in that case
    local boundary = math.floor((start + #data) / PAGE) * PAGE
    if skip > 0 and boundary >= start and boundary < start + #data then
      data = data:sub(1, boundary - start)
    end
    local rel = start - addr
    unreadable(off, math.min(rel, off + len))
    for i = 1, #data do
      if rel + i - 1 < off + len then
        bytes[rel + i - 1] = data:byte(i)
      end
    end
    local next_off = rel + #data
    if next_off < off + len then
      unreadable(next_off, math.min(off + len, next_off + skip))
      next_off = next_off + skip
      if next_off < off + len and (#data > 0 or skip > 0) and depth < 8 then
        read_range(next_off, off + len - next_off, depth + 1)
      else
        unreadable(next_off, off + len)
      end
    end
  end

  read_range(0, count, 0)
  return bytes
end

return M
