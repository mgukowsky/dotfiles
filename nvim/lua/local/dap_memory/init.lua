--[[
  Visual Studio-style memory view for nvim-dap, shown as the "Memory" tab of nvim-dap-view
  (registered through `M.dapview_section()`).

  - Two layouts, toggled with `t`:
      * hex:     `address | units in the selected format | ASCII`. Bytes belonging to variables are
                 highlighted; variable names, symbols living in the row (codelldb only) and symbols
                 that pointer-sized words point to are shown at the end of the line.
      * symbols: one pointer-sized word per line (like WinDbg's `dps`), labeled with the variable/field
                 stored there and the symbol its value points to.
  - The buffer is a viewport: it holds exactly the rows that fit in the window, and any scrolling scrolls
    memory instead, so the legend on line 1 stays visible.
  - Bytes that changed since the previous stop are highlighted.
  - The view is anchored to an expression that is re-evaluated on every stop (toggle with `=`).

  Files: values.lua (byte <-> value conversion), backends.lua (DAP requests and per-adapter symbol
  lookup), codelldb.py (LLDB Python helpers used by the codelldb backend).
--]]

local backends = require("local.dap_memory.backends")
local values = require("local.dap_memory.values")

local M = {}

local api = vim.api
local log = vim.log.levels
local hex, key = backends.hex, backends.key

local ns = api.nvim_create_namespace("dap_memory")
local ns_cursor = api.nvim_create_namespace("dap_memory_cursor")
local HEADER_LINES = 1 -- buffer lines above the first memory row

M.config = {
  layout = "symbols",      -- initial layout: "symbols" (one pointer-sized word per row) or "hex"
  cols = 16,               -- default bytes per row in the hex layout
  col_choices = { 8, 16, 32 },
  pointer_size = 8,
  hex_symbols = true,      -- show what pointer-like words point to in the hex layout (toggle with `p`)
  var_depth = 5,           -- limits for the variable map (locals, args, statics and their fields)
  max_vars = 400,
  min_pointer = 0x10000,   -- smaller values are never symbolized
}

local S = {
  bufnr = nil, ---@type integer?
  base = nil, ---@type number? address of the first displayed byte
  expr = nil, ---@type string? expression the view is anchored to
  expr_addr = nil, ---@type number? last value of `expr`
  reeval = true,
  mode = "symbols", ---@type "hex"|"symbols"
  fmt = "x1",
  cols = nil, ---@type integer?
  hex_symbols = true,
  bytes = {}, ---@type table<integer, integer|false> offset from `base` -> byte (false: unreadable)
  count = 0,
  -- Change highlighting: bytes read during the current/previous stop (rotated on every stop). A byte is
  -- red iff it was read at both stops with different values.
  cur = {}, ---@type table<number, integer> address -> byte
  prev = {}, ---@type table<number, integer> address -> byte
  stop_id = 0, -- bumped on every stop
  vars = {}, ---@type dapmem.Var[]
  vars_valid = false,
  syms = {}, ---@type table<string, dapmem.Symbol> address key -> symbol (per session)
  locs = {}, ---@type {addr: number, name: string}[] symbols starting inside the displayed range
  loc_first = nil, ---@type string? symbol containing the first displayed byte
  locs_key = nil, ---@type string?
  status = nil, ---@type string? message shown instead of memory
  running = false,
  pending = false, -- a stop happened while the view was hidden
  gen = 0, -- bumped on every refresh so stale async results are dropped
  hist = {}, ---@type {base: number, expr: string?, expr_addr: number?}[]
  hist_idx = 0,
  layout = nil, ---@type {row_bytes: integer, unit: integer, cells: {cs: integer, ce: integer, off: integer}[], ascii_col: integer, empty: boolean?}?
}

--------------------------------------------------------------------------------
-- Helpers
--------------------------------------------------------------------------------

local function session()
  return require("dap").session()
end

local function fmt_addr(n)
  return string.format("0x%016x", n)
end

local function cell_format()
  return S.mode == "symbols" and values.by_id["x" .. M.config.pointer_size] or values.by_id[S.fmt]
end

local function row_bytes()
  local unit, cols = cell_format().size, S.cols or M.config.cols
  return S.mode == "symbols" and unit or math.max(unit, cols - cols % unit)
end

--- Bytes of the (little-endian) value at `off`, or nil if any is unreadable
local function value_bytes(off, size)
  local le = {}
  for i = 0, size - 1 do
    local b = S.bytes[off + i]
    if not b then
      return nil
    end
    le[i + 1] = b
  end
  return le
end

--- Whether any byte at `off` differs from its value at the previous stop (unknown counts as unchanged)
local function changed(off, size)
  for i = 0, size - 1 do
    local p, b = S.prev[S.base + off + i], S.bytes[off + i]
    if p ~= nil and b and p ~= b then
      return true
    end
  end
  return false
end

local function win_of_buf()
  return S.bufnr and vim.fn.bufwinid(S.bufnr) or -1
end

local function is_visible()
  return win_of_buf() ~= -1
end

--- Memory rows that fit in the window (`winheight()` excludes dap-view's winbar)
local function visible_rows()
  local win = win_of_buf()
  return math.max(1, (win ~= -1 and vim.fn.winheight(win) or 16) - HEADER_LINES)
end

--- Innermost (or outermost) variable containing `addr`
---@return dapmem.Var?
local function var_at(addr, outermost)
  local best
  for _, v in ipairs(S.vars) do
    if addr >= v.addr and addr < v.addr + v.size and (not best
          or (outermost and v.depth < best.depth)
          or (not outermost and (v.depth > best.depth or (v.depth == best.depth and v.size < best.size)))) then
      best = v
    end
  end
  return best
end

---@param v dapmem.Var?
local function var_label(v, addr)
  return v and (addr == v.addr and v.name or string.format("%s+0x%x", v.name, addr - v.addr))
end

--- Value of the pointer-sized word at `off`, if it's worth symbolizing
local function pointer_at(off)
  local le = value_bytes(off, M.config.pointer_size)
  local n = le and values.to_number(le)
  return n and n >= M.config.min_pointer and n or nil
end

--- Whether the word at `off` gets a "points to" annotation
local function is_pointer_word(off)
  local ps, rb = M.config.pointer_size, row_bytes()
  if S.mode == "symbols" then
    return off % rb == 0
  end
  return S.hex_symbols and (S.base + off) % ps == 0 and off % rb <= rb - ps
end

--- What a pointer value points to: a symbol, a variable, or (weakly) a module section
---@return string? text, string? hl_group
local function pointer_annotation(n)
  local sym = S.syms[key(n)]
  if sym and sym.is_symbol then
    return sym.text, "DapMemSymbol"
  end
  local outer = var_at(n, true)
  local v = (outer and outer.addr == n) and outer or var_at(n) -- `&cat` rather than `&cat.name.data_ptr`
  if v then
    return "&" .. var_label(v, n), "DapMemPointsToVar"
  end
  if sym then
    return "[" .. sym.text .. "]", "DapMemSection"
  end
end

--- Names of symbols starting in [addr, addr + len); the first row also names the symbol containing it
local function loc_names(addr, len, first_row)
  local out, starts_here = {}, false
  for _, l in ipairs(S.locs) do
    starts_here = starts_here or l.addr == addr
  end
  if first_row and S.loc_first and not starts_here then
    out[1] = (S.loc_first:find("+0x", 1, true) and "…" or "") .. S.loc_first
  end
  for _, l in ipairs(S.locs) do
    local v = var_at(l.addr, true)
    local is_var = v and v.addr == l.addr and v.name == l.name -- already shown as a variable
    if not is_var and l.addr >= addr and l.addr < addr + len then
      out[#out + 1] = l.addr == addr and l.name or string.format("%s (+%d)", l.name, l.addr - addr)
    end
  end
  return out
end

--------------------------------------------------------------------------------
-- Rendering
--------------------------------------------------------------------------------

local VAR_HLS = { "DapMemVarA", "DapMemVarB" }
local PRIORITY = { DapMemAscii = 80, DapMemVarA = 90, DapMemVarB = 90, DapMemZero = 110, DapMemChanged = 120 }

local function header_text()
  local s = session()
  local anchor = S.base and (S.expr and S.expr ~= hex(S.base)
    and ("%s = %s"):format(S.expr, hex(S.expr_addr or S.base)) or hex(S.base))
  local parts = { " Memory" .. (anchor and (" @ " .. anchor) or "") }
  local function add(cond, text)
    if cond then
      parts[#parts + 1] = text
    end
  end
  add(true, S.mode == "hex" and ("%s, %d B/row"):format(S.fmt, row_bytes())
    or ("symbols, %d B/word"):format(M.config.pointer_size))
  add(S.expr, S.reeval and "auto-reeval" or "no reeval")
  add(s, s and backends.get(s).name)
  add(S.running, "RUNNING")
  return table.concat(parts, " │ ") .. "   (g? help)"
end

--- End-of-line annotations for a row
---@param tops dapmem.Var[] top-level variables, sorted by address
local function annotations(r, addr0, off0, rb, tops)
  local chunks = {}
  local function add(text, group)
    vim.list_extend(chunks, { { "  ", "" }, { text, group } })
  end
  if S.mode == "symbols" then
    local label = var_label(var_at(addr0), addr0)
    local syms = label and {} or loc_names(addr0, rb, r == 0)
    if label then
      add(label, "DapMemVarName")
    elseif #syms > 0 then
      add(table.concat(syms, ", "), "DapMemSymbol")
    end
  else
    local names = {}
    for _, v in ipairs(tops) do
      if v.addr >= addr0 and v.addr < addr0 + rb then
        names[#names + 1] = v.name
      elseif r == 0 and v.addr < addr0 and addr0 < v.addr + v.size then
        names[#names + 1] = string.format("…%s+0x%x", v.name, addr0 - v.addr)
      end
    end
    local syms = loc_names(addr0, rb, r == 0)
    if #names > 0 then
      add("◂ " .. table.concat(names, ", "), "DapMemVarName")
    end
    if #syms > 0 then
      add("◂ " .. table.concat(syms, ", "), "DapMemSymbol")
    end
  end
  for i = 0, rb - 1 do
    local n = is_pointer_word(off0 + i) and pointer_at(off0 + i)
    local text, group
    if n then
      text, group = pointer_annotation(n)
    end
    if text and (S.mode == "symbols" or group ~= "DapMemSection") then
      add("→ " .. text, group)
    end
  end
  return chunks
end

local function render()
  local buf = S.bufnr
  if not buf or not api.nvim_buf_is_valid(buf) then
    return
  end
  local lines, marks, eol = { header_text() }, {}, {}
  local function hl(row, cs, ce, group)
    marks[#marks + 1] = { row, cs, ce, group }
  end
  local fmt, rb = cell_format(), row_bytes()
  local L = { row_bytes = rb, unit = fmt.size, cells = {}, ascii_col = 0 }
  S.layout = L

  if S.status or not S.base then
    L.empty = true
    vim.list_extend(lines, { "", "  " .. (S.status or "No address selected."), "",
      "  Press `a` (or <leader>dM anywhere) to enter an address or expression,",
      "  or <leader>dm on a variable/function name in a source buffer." })
  else
    -- Alternate highlight colors between top-level variables, in address order
    local tops = vim.tbl_filter(function(v) return v.depth == 0 end, S.vars)
    table.sort(tops, function(a, b) return a.addr < b.addr end)
    local var_hl = {}
    for i, v in ipairs(tops) do
      var_hl[v] = VAR_HLS[(i - 1) % 2 + 1]
    end
    local addr_w = #fmt_addr(0) + 2
    for u = 0, rb / fmt.size - 1 do
      local cs = addr_w + u * (fmt.width + 1)
      L.cells[u + 1] = { cs = cs, ce = cs + fmt.width, off = u * fmt.size }
    end
    L.ascii_col = addr_w + #L.cells * (fmt.width + 1) + 1

    for r = 0, math.floor(S.count / rb) - 1 do
      local row, off0 = HEADER_LINES + r, r * rb
      local addr0 = S.base + off0
      local cells, ascii = {}, {}
      for _, cell in ipairs(L.cells) do
        local off = off0 + cell.off
        local le = value_bytes(off, fmt.size)
        local text = le and values.format(fmt, le) or ("?"):rep(fmt.width)
        cells[#cells + 1] = (" "):rep(fmt.width - #text) .. text
        local group = "DapMemUnreadable" ---@type string|false
        if le then
          group = (changed(off, fmt.size) and "DapMemChanged") or (math.max(unpack(le)) == 0 and "DapMemZero")
        end
        for _, g in ipairs({ group or false, le and var_hl[var_at(S.base + off, true)] or false }) do
          if g then
            hl(row, cell.cs, cell.ce, g)
          end
        end
      end
      for i = 0, rb - 1 do
        local b = S.bytes[off0 + i]
        ascii[i + 1] = b == false and "?" or (b and b >= 0x20 and b < 0x7f and string.char(b) or ".")
        if changed(off0 + i, 1) then
          hl(row, L.ascii_col + i, L.ascii_col + i + 1, "DapMemChanged")
        end
      end
      lines[#lines + 1] = fmt_addr(addr0) .. "  " .. table.concat(cells, " ") .. "  " .. table.concat(ascii)
      hl(row, 0, addr_w - 2, "DapMemAddress")
      hl(row, L.ascii_col, L.ascii_col + rb, "DapMemAscii")
      eol[row] = annotations(r, addr0, off0, rb, tops)
    end
  end

  local win = win_of_buf()
  local cursor = win ~= -1 and api.nvim_win_get_cursor(win)
  require("dap-view.util").set_lines(buf, 0, -1, false, lines)
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  hl(0, 0, #lines[1], "DapMemHeader")
  for _, m in ipairs(marks) do
    pcall(api.nvim_buf_set_extmark, buf, ns, m[1], m[2], { end_col = m[3], hl_group = m[4], priority = PRIORITY[m[4]] or 100 })
  end
  for row, chunks in pairs(eol) do
    if #chunks > 0 then
      pcall(api.nvim_buf_set_extmark, buf, ns, row, 0, { virt_text = chunks, virt_text_pos = "eol", hl_mode = "combine" })
    end
  end
  if cursor then
    pcall(api.nvim_win_set_cursor, win, { math.min(cursor[1], #lines), cursor[2] })
  end
  M.update_cursor_info()
end

--------------------------------------------------------------------------------
-- Refreshing
--------------------------------------------------------------------------------

local function run_async(fn)
  coroutine.wrap(function()
    local ok, err = xpcall(fn, debug.traceback)
    if not ok then
      vim.schedule(function() vim.notify("dap-memory: " .. tostring(err), log.ERROR) end)
    end
  end)()
end

--- Resolve `expr` through the backend, with a fallback for `<expr> +/- <bytes>` arithmetic
---@return dapmem.Candidate[]?, string?
local function resolve(s, expr, mode)
  local cands, err = backends.call(s, "resolve", expr, mode)
  if (not cands or #cands == 0) and mode == "value" then
    local lhs, op, rhs = expr:match("^(.-)%s*([+-])%s*(0?[xX]?%x+)$")
    local delta = rhs and backends.parse_number(rhs)
    local base = delta and lhs ~= "" and backends.call(s, "resolve", lhs, mode)
    if base and base[1] then
      return { { label = expr, addr = base[1].addr + (op == "+" and delta or -delta) } }
    end
  end
  return cands, err
end

--- Symbolize the addresses that aren't cached yet
local function symbolize_cached(s, addrs)
  local want, seen = {}, {}
  for _, a in ipairs(addrs) do
    if S.syms[key(a)] == nil and not seen[a] then
      seen[a] = true
      want[#want + 1] = a
    end
  end
  if #want > 0 then
    for k, v in pairs(backends.call(s, "symbolize", want) or {}) do
      S.syms[k] = v
    end
  end
end

--- Re-read memory and redraw. Must run inside a coroutine.
---@param opts {reeval: boolean?, vars: boolean?}?
local function do_refresh(opts)
  opts = opts or {}
  S.gen = S.gen + 1
  local gen, stop, s = S.gen, S.stop_id, session()
  S.running = s ~= nil and not s.stopped_thread_id
  if not s or S.running then
    -- Memory can't be read while the target runs, so keep showing the last contents
    S.status = s and S.status or "No active debug session."
    return render()
  end

  if opts.reeval and S.reeval and S.expr and not backends.parse_number(S.expr) then
    local cands = resolve(s, S.expr, "value")
    if gen ~= S.gen then
      return
    end
    if cands and cands[1] then
      local scroll = (S.base and S.expr_addr) and S.base - S.expr_addr or 0
      S.expr_addr = cands[1].addr
      S.base = math.max(0, S.expr_addr + scroll)
    end
  end
  if opts.vars or not S.vars_valid then
    S.vars = backends.call(s, "variables", M.config.var_depth, M.config.max_vars) or {}
    S.vars_valid = true
    if gen ~= S.gen then
      return
    end
  end
  if not S.base then
    S.status = nil
    return render()
  end

  local count = visible_rows() * row_bytes()
  local bytes = backends.read_memory(s, S.base, count)
  if gen ~= S.gen or stop ~= S.stop_id then
    return -- superseded (or the program stopped again mid-read; that stop refreshes the view)
  end
  for off, b in pairs(bytes) do
    if b then
      S.cur[S.base + off] = b
    end
  end
  local range = S.base .. ":" .. count
  S.bytes, S.count, S.status = bytes, count, nil
  if S.locs_key ~= range then
    S.locs, S.loc_first = {}, nil
  end
  render()

  -- Then fill in symbols: those living in the range (only backends with a symbol table, i.e. codelldb,
  -- can answer that cheaply), and those that pointer-like words point to
  local locs, first = backends.call(s, "locations", S.base, count)
  local ptrs = {}
  for off = 0, count - M.config.pointer_size do
    local n = is_pointer_word(off) and pointer_at(off)
    if n and not var_at(n) then
      ptrs[#ptrs + 1] = n
    end
  end
  symbolize_cached(s, ptrs)
  if gen == S.gen then
    S.locs, S.loc_first, S.locs_key = locs or {}, first, range
    render()
  end
end

---@param opts {reeval: boolean?, vars: boolean?}?
function M.refresh(opts)
  if not S.bufnr or not api.nvim_buf_is_valid(S.bufnr) then
    return
  end
  if not is_visible() then
    S.pending = true
    return
  end
  run_async(function() do_refresh(opts) end)
end

--------------------------------------------------------------------------------
-- Navigation
--------------------------------------------------------------------------------

--- Remember the current position (including scrolling) in its history slot
local function save_position()
  if S.base and S.hist_idx > 0 then
    S.hist[S.hist_idx] = { base = S.base, expr = S.expr, expr_addr = S.expr_addr }
  end
end

--- Point the view at `addr`, anchored to `expr`, and record it in the jump history
local function set_target(addr, expr)
  save_position()
  for i = #S.hist, S.hist_idx + 1, -1 do
    S.hist[i] = nil
  end
  S.base, S.expr, S.expr_addr, S.status = addr, expr, addr, nil
  S.hist[#S.hist + 1] = { base = addr, expr = expr, expr_addr = addr }
  S.hist_idx = #S.hist
end

local function history_go(delta)
  local h = S.hist[S.hist_idx + delta]
  if h then
    save_position()
    S.hist_idx = S.hist_idx + delta
    S.base, S.expr, S.expr_addr = h.base, h.expr, h.expr_addr
    M.refresh()
  end
end

--- Make sure the dap-view window is open on the memory section, without stealing focus
local function show_view()
  local dv, state = require("dap-view"), require("dap-view.state")
  if not (state.winnr and api.nvim_win_is_valid(state.winnr)) then
    local cur = api.nvim_get_current_win()
    dv.open()
    pcall(api.nvim_set_current_win, cur)
  end
  if not is_visible() and state.current_section ~= "memory" then
    dv.show_view("memory")
  end
end

--- Scroll by `nrows` rows (negative: towards lower addresses)
local function shift(nrows)
  local new = S.base and math.max(0, S.base + nrows * row_bytes())
  if new and new ~= S.base then
    S.base = new
    M.refresh()
  end
end

--- Cursor movement that scrolls memory when moving past the first/last loaded row
local function move(dir)
  if not S.layout or S.layout.empty then
    return
  end
  local pos = api.nvim_win_get_cursor(0)
  local first, last = HEADER_LINES + 1, api.nvim_buf_line_count(0)
  local target = pos[1] + dir * vim.v.count1
  if target < first or target > last then
    shift(target < first and target - first or target - last)
  end
  api.nvim_win_set_cursor(0, { math.min(math.max(target, first), last), pos[2] })
end

--- Undo buffer scrolling (mouse wheel, `zt`, `<C-e>`...) and scroll memory by the same amount instead, so
--- the legend on line 1 stays in view
local function pin_legend()
  local win = win_of_buf()
  local top = win ~= -1 and vim.fn.line("w0", win) or 1
  if top > 1 then
    api.nvim_win_call(win, function() vim.fn.winrestview({ topline = 1 }) end)
    shift(top - 1)
  end
end

local function page(frac)
  local n = math.max(1, math.floor(api.nvim_win_get_height(0) * math.abs(frac)))
  shift(frac < 0 and -n or n)
end

--------------------------------------------------------------------------------
-- Cursor
--------------------------------------------------------------------------------

--- Byte offset (from S.base) and size of the cell under the cursor
---@return integer? off, integer? size
local function cursor_cell()
  local win, L = win_of_buf(), S.layout
  if win == -1 or not L or L.empty then
    return nil
  end
  local pos = api.nvim_win_get_cursor(win)
  local r = pos[1] - 1 - HEADER_LINES
  if r < 0 or r >= math.floor(S.count / L.row_bytes) then
    return nil
  end
  local in_row = 0
  if pos[2] >= L.ascii_col then
    local i = math.min(pos[2] - L.ascii_col, L.row_bytes - 1)
    in_row = i - i % L.unit
  else
    for _, c in ipairs(L.cells) do
      if pos[2] >= c.cs - 1 then
        in_row = c.off
      end
    end
  end
  return r * L.row_bytes + in_row, L.unit
end

--- Highlight the cell (and its ASCII) under the cursor, and show its address/variable in the header
function M.update_cursor_info()
  local buf, L = S.bufnr, S.layout
  if not buf or not api.nvim_buf_is_valid(buf) then
    return
  end
  api.nvim_buf_clear_namespace(buf, ns_cursor, 0, -1)
  local off, size = cursor_cell()
  if not off or not size or not L then
    return
  end
  local row, in_row = HEADER_LINES + math.floor(off / L.row_bytes), off % L.row_bytes
  local function mark(line, col, opts)
    pcall(api.nvim_buf_set_extmark, buf, ns_cursor, line, col, vim.tbl_extend("force", { priority = 200 }, opts))
  end
  for _, c in ipairs(L.cells) do
    if c.off == in_row then
      mark(row, c.cs, { end_col = c.ce, hl_group = "DapMemCursor" })
    end
  end
  mark(row, L.ascii_col + in_row, { end_col = L.ascii_col + in_row + size, hl_group = "DapMemCursor" })
  local addr = S.base + off
  local label = var_label(var_at(addr), addr)
  mark(0, 0, {
    virt_text = { { "  " .. hex(addr), "DapMemAddress" }, label and { " " .. label, "DapMemVarName" } or nil },
    virt_text_pos = "right_align",
  })
end

--- Identifier chain under the cursor (e.g. `cat.name`, `crate::FOO`, `p->x`) or the visual selection,
--- most specific first
---@return string[]
local function exprs_under_cursor()
  local mode = api.nvim_get_mode().mode
  if mode:match("^[vV\22]") then
    local text = vim.trim(table.concat(vim.fn.getregion(vim.fn.getpos("v"), vim.fn.getpos("."), { type = mode }), " "))
    vim.cmd("normal! \27")
    return text ~= "" and { text } or {}
  end
  local line, col = api.nvim_get_current_line(), api.nvim_win_get_cursor(0)[2] + 1
  if not line:sub(col, col):match("[%w_]") then
    return {}
  end
  local s, e = col, col
  while s > 1 and line:sub(s - 1, s - 1):match("[%w_]") do
    s = s - 1
  end
  while line:sub(e + 1, e + 1):match("[%w_]") do
    e = e + 1
  end
  local word = line:sub(s, e)
  local is_field = line:sub(1, s - 1):match("%.$") or line:sub(1, s - 1):match("%->$")
  -- Extend left over `.`, `::` and `->` separated identifiers
  local start = s
  while true do
    local before = line:sub(1, start - 1)
    local sep = before:match("%.$") or before:match("::$") or before:match("%->$")
    local ident = sep and before:sub(1, #before - #sep):match("([%w_]+)$")
    if not ident then
      break
    end
    start = start - #sep - #ident
  end
  local chain = line:sub(start, e)
  -- After `.`/`->` the word is a field, so looking it up on its own would find unrelated symbols
  return (chain ~= word and not is_field) and { chain, word } or { chain }
end

--------------------------------------------------------------------------------
-- Actions
--------------------------------------------------------------------------------

local function require_session()
  local s = session()
  if not s or not s.stopped_thread_id then
    vim.notify(s and "dap-memory: the debuggee is running; pause it first" or "dap-memory: no active debug session",
      log.WARN)
    return nil
  end
  return s
end

--- Let the user choose among `cands` (candidates declared in the project first), then call `fn`
---@param cands dapmem.Candidate[]
local function pick(cands, prompt, fn)
  if #cands == 1 then
    return fn(cands[1])
  end
  local s, cwd = session(), vim.fn.getcwd()
  local proj = s and s.config and s.config.cwd or cwd
  local function rank(c)
    local f = c.file or ""
    return (f ~= "" and (vim.startswith(f, proj) or vim.startswith(f, cwd))) and 0 or 1
  end
  local sorted = vim.iter(ipairs(cands)):map(function(i, c) return { c, rank(c), i } end):totable()
  table.sort(sorted, function(a, b) return a[2] ~= b[2] and a[2] < b[2] or a[3] < b[3] end)
  vim.ui.select(vim.tbl_map(function(x) return x[1] end, sorted), {
    prompt = prompt,
    format_item = function(c)
      return ("%s  %s%s"):format(fmt_addr(c.addr), c.label, c.file and ("  " .. vim.fn.fnamemodify(c.file, ":~:.")) or "")
    end,
  }, function(c)
    if c then
      fn(c)
    end
  end)
end

--- Show the first of `exprs` that resolves. `mode` "value": pointers/integers jump to the address they
--- hold; "location": jump to where the variable/function itself lives.
local function jump(exprs, mode)
  local s = require_session()
  if not s then
    return
  end
  run_async(function()
    local cands, used, err
    for _, e in ipairs(exprs) do
      cands, err = resolve(s, e, mode)
      if cands and #cands > 0 then
        used = e
        break
      end
    end
    vim.schedule(function()
      if not used or not cands then
        return vim.notify(("dap-memory: couldn't resolve `%s`%s"):format(exprs[1], err and (": " .. err) or ""), log.WARN)
      end
      pick(cands, "Multiple matches for " .. used, function(c)
        -- A unique match stays anchored to its expression, so it's re-evaluated on every stop
        set_target(c.addr, #cands > 1 and hex(c.addr) or (mode == "location" and "&" .. used or used))
        show_view()
        M.refresh()
      end)
    end)
  end)
end

--- Show `expr`: a raw address, a register (`$rsp`) or an expression (`&x`, `ptr`, `arr`, `p + 0x10`...)
function M.goto_expr(expr)
  expr = vim.trim(expr or "")
  local direct = backends.parse_number(expr)
  if direct then
    set_target(direct, expr)
    show_view()
    M.refresh({ vars = not S.vars_valid })
  elseif expr ~= "" then
    jump({ expr }, "value")
  end
end

--- Prompt for an address/expression to show
function M.goto_prompt()
  vim.ui.input({
    prompt = "Memory address/expression: ",
    default = S.expr,
    completion = "customlist,v:lua.require'dap-view'.complete",
  }, function(input)
    if input then
      M.goto_expr(input)
    end
  end)
end

--- Show where the variable/function under the cursor (or the visual selection) lives
function M.goto_cursor()
  local exprs = exprs_under_cursor()
  if #exprs == 0 then
    return vim.notify("dap-memory: no identifier under the cursor", log.WARN)
  end
  jump(exprs, "location")
end

function M.follow_pointer()
  local off = cursor_cell()
  local le = off and value_bytes(off, M.config.pointer_size)
  local n = le and values.to_number(le)
  if not n or n == 0 then
    return vim.notify("dap-memory: no valid pointer under the cursor", log.WARN)
  end
  set_target(n, hex(n))
  M.refresh()
  pcall(api.nvim_win_set_cursor, win_of_buf(), { HEADER_LINES + 1, 0 })
end

function M.toggle_mode()
  -- Keep the cell under the cursor at the top (pointer-aligned when entering the symbols layout)
  local off = cursor_cell()
  if off then
    local addr = S.base + off
    S.base = addr - (S.mode == "hex" and addr % M.config.pointer_size or 0)
  end
  S.mode = S.mode == "hex" and "symbols" or "hex"
  M.refresh()
  pcall(api.nvim_win_set_cursor, win_of_buf(), { HEADER_LINES + 1, 0 })
end

function M.select_format()
  vim.ui.select(values.list, {
    prompt = "Memory display format",
    format_item = function(f) return (f.id == S.fmt and "● " or "  ") .. f.label end,
  }, function(f)
    if f then
      S.fmt, S.mode = f.id, "hex"
      M.refresh()
    end
  end)
end

function M.cycle_cols()
  local choices = M.config.col_choices
  local idx = vim.iter(ipairs(choices)):find(function(_, c) return c == (S.cols or M.config.cols) end) or 0
  S.cols = choices[idx % #choices + 1]
  M.refresh()
end

function M.edit_value()
  local s = require_session()
  if not s then
    return
  end
  if not (s.capabilities or {}).supportsWriteMemoryRequest then
    return vim.notify("dap-memory: this debug adapter doesn't support writing memory", log.WARN)
  end
  local off, size = cursor_cell()
  local le = off and size and value_bytes(off, size)
  if not le then
    return
  end
  local fmt, addr = cell_format(), S.base + off
  vim.ui.input({
    prompt = ("Set %d byte(s) at %s (%s): "):format(fmt.size, hex(addr), fmt.label),
    default = values.format(fmt, le),
  }, function(input)
    if not input or vim.trim(input) == "" then
      return
    end
    local new, err = values.parse(fmt, input)
    if not new then
      return vim.notify("dap-memory: " .. err, log.ERROR)
    end
    local data = vim.base64.encode(string.char(unpack(new)))
    run_async(function()
      local e = backends.request(s, "writeMemory", { memoryReference = hex(addr), offset = 0, data = data })
      if e then
        return vim.schedule(function() vim.notify("dap-memory: write failed: " .. tostring(e.message), log.ERROR) end)
      end
      do_refresh({ vars = true })
    end)
  end)
end

--- Yank the address (or, with `value`, the formatted value) under the cursor
local function yank(value)
  return function()
    local off, size = cursor_cell()
    local le = off and size and value and value_bytes(off, size)
    local fmt = cell_format()
    local text = (not value and off and hex(S.base + off))
        or (le and (fmt.kind == "hex" and "0x" or "") .. values.format(fmt, le))
    if text then
      vim.fn.setreg('"', text)
      pcall(vim.fn.setreg, "+", text)
      vim.notify("Yanked " .. text)
    end
  end
end

--------------------------------------------------------------------------------
-- Buffer, keymaps and setup
--------------------------------------------------------------------------------

local function toggle(field)
  return function()
    S[field] = not S[field]
    M.refresh()
  end
end

-- { lhs (or list of lhs), action, description }; also used to generate the help window
local KEYMAPS = {
  { "a",                       M.goto_prompt,                           "Go to address/expression (also <leader>dM)" },
  { "<CR>",                    M.follow_pointer,                        "Follow the pointer under the cursor" },
  { { "<BS>", "<C-o>" },       function() history_go(-1) end,           "Back in jump history" },
  { "<C-i>",                   function() history_go(1) end,            "Forward in jump history" },
  { "t",                       M.toggle_mode,                           "Toggle hex / symbols layout" },
  { "f",                       M.select_format,                         "Select display format" },
  { "c",                       M.cycle_cols,                            "Cycle bytes per row (hex layout)" },
  { "p",                       toggle("hex_symbols"),                   "Toggle pointer symbols (hex layout)" },
  { "=",                       toggle("reeval"),                        "Toggle re-evaluating the expression on stop" },
  { "s",                       M.edit_value,                            "Set the value under the cursor" },
  { "y",                       yank(false),                             "Yank the address under the cursor" },
  { "Y",                       yank(true),                              "Yank the value under the cursor" },
  { "r",                       function() M.refresh({ reeval = true, vars = true }) end, "Refresh" },
  { { "j", "<Down>" },         function() move(1) end,                  "Down (scrolls memory on the last row)" },
  { { "k", "<Up>" },           function() move(-1) end,                 "Up (scrolls memory on the first row)" },
  { "<C-e>",                   function() shift(1) end,                 "Scroll down a row" },
  { "<C-y>",                   function() shift(-1) end,                "Scroll up a row" },
  { "<C-d>",                   function() page(0.5) end,                "Scroll down half a page" },
  { "<C-u>",                   function() page(-0.5) end,               "Scroll up half a page" },
  { { "<C-f>", "<PageDown>" }, function() page(1) end,                  "Scroll down a page" },
  { { "<C-b>", "<PageUp>" },   function() page(-1) end,                 "Scroll up a page" },
  { "g?",                      function() M.help() end,                 "Show this help" },
}

local function lhs_list(k)
  return type(k[1]) == "table" and k[1] or { k[1] }
end

--- Modal keymap help, centered on the editor (closes on q / <Esc> / g? or when focus leaves it)
function M.help()
  local lines = vim.tbl_map(function(k)
    return (" %-20s %s "):format(table.concat(lhs_list(k), " / "), k[3])
  end, KEYMAPS)
  lines[#lines + 1] = (" %-20s %s "):format("<leader>dm", "(source buffer) show the variable/function under the cursor")
  require("snacks").win({
    text = lines,
    width = math.max(unpack(vim.tbl_map(vim.fn.strdisplaywidth, lines))),
    height = #lines,
    border = "rounded",
    title = " Memory view keymaps ",
    backdrop = 60,
    enter = true,
    bo = { modifiable = false },
    keys = { q = "close", ["<Esc>"] = "close", ["g?"] = "close" },
    on_win = function(win)
      win:on("BufLeave", function() win:close() end, { buf = true })
    end,
  })
end

--- Buffer factory for nvim-dap-view
function M.create_buffer()
  if S.bufnr and api.nvim_buf_is_valid(S.bufnr) then
    return S.bufnr
  end
  local buf = api.nvim_create_buf(false, true)
  S.bufnr = buf
  pcall(api.nvim_buf_set_name, buf, "DAP Memory")
  for opt, val in pairs({ buftype = "nofile", bufhidden = "hide", swapfile = false, modifiable = false, filetype = "dap-memory" }) do
    vim.bo[buf][opt] = val
  end
  for _, k in ipairs(KEYMAPS) do
    for _, lhs in ipairs(lhs_list(k)) do
      vim.keymap.set("n", lhs, k[2], { buffer = buf, desc = "Memory: " .. k[3], nowait = true })
    end
  end
  local group = api.nvim_create_augroup("DapMemoryBuf", { clear = true })
  api.nvim_create_autocmd("BufWinEnter", {
    group = group,
    buffer = buf,
    callback = function()
      local win = vim.fn.bufwinid(buf)
      local opts = { wrap = false, number = false, relativenumber = false, list = false, cursorline = true,
        signcolumn = "no", foldcolumn = "0", spell = false }
      for opt, val in pairs(win ~= -1 and opts or {}) do
        vim.wo[win][0][opt] = val
      end
    end,
  })
  api.nvim_create_autocmd("CursorMoved", { group = group, buffer = buf, callback = M.update_cursor_info })
  api.nvim_create_autocmd("WinScrolled", { group = group, callback = pin_legend })
  api.nvim_create_autocmd("WinResized", { -- re-fit the viewport
    group = group,
    callback = function()
      if vim.tbl_contains(vim.v.event.windows or {}, win_of_buf()) then
        M.refresh()
      end
    end,
  })
  render()
  return buf
end

--- Section spec for nvim-dap-view's `winbar.custom_sections`
function M.dapview_section()
  return {
    label = "Memory",
    keymap = "M",
    buffer = M.create_buffer,
    action = function()
      local pending = S.pending
      S.pending = false
      M.refresh({ reeval = pending, vars = pending })
    end,
  }
end

local did_setup = false

---@param opts table? overrides for M.config
function M.setup(opts)
  M.config = vim.tbl_deep_extend("force", M.config, opts or {})
  S.hex_symbols, S.mode = M.config.hex_symbols, M.config.layout
  if did_setup then
    return
  end
  did_setup = true
  -- Linked by default (so colorschemes can override them) and re-applied after `:colorscheme`
  require("snacks").util.set_hl({
    Header = "Title", Address = "LineNr", Zero = "Comment", Changed = "DiagnosticError", Unreadable = "NonText",
    Ascii = "String", VarA = "DiffAdd", VarB = "DiffChange", VarName = "Identifier", Symbol = "Function",
    PointsToVar = "Type", Section = "Comment", Cursor = "Visual",
  }, { prefix = "DapMem", default = true })

  local dap, ID = require("dap"), "dap_memory"
  dap.listeners.before.event_stopped[ID] = function()
    S.stop_id, S.prev, S.cur, S.running = S.stop_id + 1, S.cur, {}, false
  end
  -- `scopes` follows every stop and every frame switch
  dap.listeners.after.scopes[ID] = function(_, _, _, req)
    if req and backends.own_requests[req] then
      return
    end
    S.vars_valid = false
    if is_visible() then
      M.refresh({ reeval = true, vars = true })
    else
      S.pending = true
    end
  end
  dap.listeners.after.event_continued[ID] = function()
    S.running = true
    if is_visible() then
      render()
    end
  end
  dap.listeners.after.event_memory[ID] = function() M.refresh() end
  dap.listeners.on_session[ID] = function(old, new)
    if old and old.id then
      backends.forget(old.id)
    end
    if new then
      S.syms, S.prev, S.cur, S.vars, S.vars_valid, S.pending = {}, {}, {}, {}, false, true
    end
  end
  local function on_end()
    S.syms, S.vars, S.vars_valid, S.running = {}, {}, false, false
    vim.schedule(function()
      if is_visible() and not session() then
        S.status = "Debug session ended."
        render()
      end
    end)
  end
  for _, ev in ipairs({ "event_terminated", "event_exited", "disconnect" }) do
    dap.listeners.after[ev][ID] = on_end
  end
end

return M
