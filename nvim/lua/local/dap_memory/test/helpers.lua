--[[
  Test harness for the memory view. Test files are standalone scripts run by run.sh as
      nvim --headless -u NONE -i NONE -l <test file> [args]
  They `dofile()` this file, which puts the dotfiles and the needed lazy.nvim plugins on the runtimepath.
  See README.md for conventions and gotchas.
--]]

local H = {}

H.dir = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h") -- absolute: adapters resolve paths differently
H.nvim_dir = vim.fs.normalize(H.dir .. "/../../../..") -- dotfiles/nvim
H.lazy = os.getenv("NVIM_LAZY_DIR") or (vim.fn.stdpath("data") .. "/lazy")
H.fixture = H.dir .. "/fixtures/rust"
H.program = H.fixture .. "/target/debug/fixture"
H.src = H.fixture .. "/src/main.rs"
H.cppdbg = os.getenv("CPPDBG") or "/usr/share/cpptools-debug/bin/OpenDebugAD7"

-- Under `-u NONE`, put the dotfiles and the needed plugins on the runtimepath (lazy.nvim does this when
-- running inside the real config, see test_config.lua)
if not package.loaded["lazy"] then
  vim.opt.rtp:prepend(H.nvim_dir)
  for _, plugin in ipairs({ "nvim-dap", "nvim-dap-view", "snacks.nvim" }) do
    vim.opt.rtp:prepend(H.lazy .. "/" .. plugin)
  end
end

--------------------------------------------------------------------------------
-- Results
--------------------------------------------------------------------------------

local failures, passes, current = 0, 0, "?"

function H.out(...)
  io.stdout:write(table.concat(vim.tbl_map(function(x)
    return type(x) == "string" and x or vim.inspect(x)
  end, { ... }), " ") .. "\n")
end

--- Record a check; `context` (string or function returning one) is printed on failure
function H.check(ok, msg, context)
  if ok then
    passes = passes + 1
    return true
  end
  failures = failures + 1
  H.out(("    FAIL [%s] %s"):format(current, msg))
  local ctx = type(context) == "function" and context() or context
  if ctx then
    H.out("      " .. tostring(ctx):gsub("\n", "\n      "))
  end
  return false
end

function H.eq(got, want, msg)
  return H.check(got == want, ("%s: got %s, want %s"):format(msg or "value", vim.inspect(got), vim.inspect(want)))
end

--- Run one named test; errors are reported as failures and don't stop the file
function H.test(name, fn)
  current = name
  local before = failures
  local ok, err = xpcall(fn, debug.traceback)
  if not ok then
    H.check(false, "error: " .. tostring(err))
  end
  H.out(("  %s %s"):format(failures == before and "ok  " or "FAIL", name))
end

--- Print a summary, end any debug session and exit (non-zero if something failed)
function H.finish()
  local ok, dap = pcall(require, "dap")
  if ok and dap.session() then
    pcall(dap.terminate)
    vim.wait(1000, function() return dap.session() == nil end, 50)
  end
  H.out(("%d checks passed, %d failed"):format(passes, failures))
  os.exit(failures == 0 and 0 or 1)
end

function H.skip(reason)
  H.out("  SKIP " .. reason)
  os.exit(0)
end

--------------------------------------------------------------------------------
-- Debug session
--------------------------------------------------------------------------------

--- Line number of the `nth` (default 1st) line of the fixture containing `text`, and its column
function H.find(text, nth)
  local n = 0
  for i, line in ipairs(vim.fn.readfile(H.src)) do
    local col = line:find(text, 1, true)
    if col then
      n = n + 1
      if n == (nth or 1) then
        return i, col - 1
      end
    end
  end
  error("fixture has no line containing " .. text)
end

local ADAPTERS = {
  codelldb = { exe = "codelldb", adapter = { type = "server", port = "${port}", executable = { command = "codelldb", args = { "--port", "${port}" } } } },
  gdb = { exe = "gdb", adapter = { type = "executable", command = "gdb", args = { "-i", "dap" } } },
  cppdbg = { exe = H.cppdbg, adapter = { id = "cppdbg", type = "executable", command = H.cppdbg } },
}

--- Set up nvim-dap, nvim-dap-view and the memory view; skips the test file if `adapter` is missing
function H.setup(adapter)
  local a = ADAPTERS[adapter] or error("unknown adapter " .. tostring(adapter))
  if vim.fn.executable(a.exe) ~= 1 then
    H.skip(adapter .. " is not installed")
  end
  if vim.fn.executable(H.program) ~= 1 then
    H.skip("fixture not built (run.sh builds it)")
  end
  H.adapter = adapter
  local dap = require("dap")
  dap.adapters[adapter] = a.adapter
  dap.listeners.after.scopes["dap_memory_test"] = function() H.scopes_seen = H.scopes_seen + 1 end
  require("snacks").setup({})
  H.mem = require("local.dap_memory")
  H.mem.setup()
  require("dap-view").setup({
    winbar = { default_section = "scopes", sections = { "scopes", "memory" }, custom_sections = { memory = H.mem.dapview_section() } },
    windows = { size = 0.9 }, -- the view is a viewport, so its window size decides how many rows exist
  })
  H.stub_ui()
end

--- Launch the fixture and wait until it stops at the line containing `text`
function H.start(text)
  local dap = require("dap")
  if H.src_win and vim.api.nvim_win_is_valid(H.src_win) then
    vim.api.nvim_set_current_win(H.src_win) -- the dap-view window has 'winfixbuf'
  end
  vim.cmd.edit(H.src)
  H.src_win = vim.api.nvim_get_current_win()
  require("dap.breakpoints").clear()
  require("dap.breakpoints").set({}, vim.api.nvim_get_current_buf(), (H.find(text)))
  dap.run({ type = H.adapter, request = "launch", name = "test", program = H.program, cwd = H.fixture,
    MIMode = "gdb", miDebuggerPath = "gdb", stopAtEntry = false })
  assert(H.wait_stopped(), "debuggee never stopped at " .. text)
end

function H.wait_stopped(timeout)
  local dap = require("dap")
  return vim.wait(timeout or 20000, function()
    local s = dap.session()
    return s ~= nil and s.stopped_thread_id ~= nil and s.current_frame ~= nil
  end, 50)
end

--- End address of the debuggee's stack mapping (first unmapped byte above it), from /proc
function H.stack_end()
  local pid = vim.trim(vim.fn.system({ "pgrep", "-n", "-x", "fixture" }))
  for _, l in ipairs(vim.fn.readfile("/proc/" .. pid .. "/maps")) do
    local stop = l:match("^%x+%-(%x+) .*%[stack%]")
    if stop then
      return tonumber(stop, 16)
    end
  end
  error("no [stack] mapping for pid " .. pid)
end

--- Wait until the current frame's name contains `name`
function H.wait_frame(name)
  return H.check(vim.wait(10000, function()
    local s = require("dap").session()
    return s ~= nil and s.stopped_thread_id ~= nil and s.current_frame ~= nil and s.current_frame.name:find(name, 1, true) ~= nil
  end, 50), "expected to stop in frame " .. name)
end

H.scopes_seen = 0 -- nvim-dap fetches scopes after every stop, once the new frame is known

--- Run a stepping action (e.g. `dap.step_over`) and wait until the debuggee has stopped again
function H.step(action)
  local seen = H.scopes_seen
  action()
  return H.check(vim.wait(10000, function() return H.scopes_seen > seen end, 20), "debuggee stopped again")
end

--- Synchronous DAP request against the current session
function H.req(command, args)
  local done, e, r = false, nil, nil
  require("dap").session():request(command, args, function(err, res) done, e, r = true, err, res end)
  vim.wait(10000, function() return done end, 10)
  return e, r
end

--- Evaluate `expr` in the current frame (watch context) and return the result string
function H.eval(expr)
  local _, r = H.req("evaluate", { expression = expr, frameId = require("dap").session().current_frame.id, context = "watch" })
  return r and r.result
end

--------------------------------------------------------------------------------
-- UI stubs: vim.ui.select / vim.ui.input / vim.notify
--------------------------------------------------------------------------------

H.notifications = {} ---@type string[]
H.selects = {} ---@type {prompt: string, items: any[]}[]
H.pick = nil ---@type nil|fun(item: any): boolean chooses the first matching item (default: first item)
H.input = nil ---@type string? answer for the next vim.ui.input
H.inputs = {} ---@type {prompt: string, default: string?}[]

function H.stub_ui()
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.ui.select = function(items, opts, cb)
    H.selects[#H.selects + 1] = { prompt = opts.prompt, items = items }
    for _, item in ipairs(items) do
      if not H.pick or H.pick(item) then
        return cb(item)
      end
    end
    cb(nil)
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.ui.input = function(opts, cb)
    H.inputs[#H.inputs + 1] = { prompt = opts.prompt, default = opts.default }
    local answer = H.input
    H.input = nil
    cb(answer)
  end
  ---@diagnostic disable-next-line: duplicate-set-field
  vim.notify = function(msg)
    H.notifications[#H.notifications + 1] = msg
  end
end

--- Wait for a notification containing `text`
function H.expect_notify(text)
  local found = vim.wait(3000, function()
    return vim.iter(H.notifications):any(function(n) return n:find(text, 1, true) ~= nil end)
  end, 20)
  return H.check(found, "expected a notification containing " .. vim.inspect(text),
    function() return "notifications: " .. vim.inspect(H.notifications) end)
end

--------------------------------------------------------------------------------
-- Memory view inspection
--------------------------------------------------------------------------------

function H.buf()
  return vim.fn.bufnr("DAP Memory")
end

function H.win()
  return H.buf() > 0 and vim.fn.bufwinid(H.buf()) or -1
end

--- Buffer lines with their end-of-line virtual text appended (as displayed)
function H.lines()
  local buf = H.buf()
  if buf < 1 then
    return {}
  end
  local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  local ns = vim.api.nvim_get_namespaces()["dap_memory"]
  for _, m in ipairs(vim.api.nvim_buf_get_extmarks(buf, ns, 0, -1, { details = true })) do
    if m[4].virt_text then
      lines[m[2] + 1] = lines[m[2] + 1] .. table.concat(vim.tbl_map(function(c) return c[1] end, m[4].virt_text))
    end
  end
  return lines
end

function H.dump()
  return table.concat(vim.list_slice(H.lines(), 1, 14), "\n")
end

--- First displayed line containing `text` (plain match), waiting for the async refresh
---@param opts? {timeout: integer?, pattern: boolean?}
function H.wait_line(text, opts)
  opts = opts or {}
  local found
  vim.wait(opts.timeout or 5000, function()
    for _, l in ipairs(H.lines()) do
      if l:find(text, 1, not opts.pattern) then
        found = l
        return true
      end
    end
    return false
  end, 20)
  return found
end

--- Assert that some line shows `text`; returns the line
function H.expect(text, opts)
  local line = H.wait_line(text, opts)
  H.check(line ~= nil, "expected a line containing " .. vim.inspect(text), H.dump)
  return line
end

--- Wait until the view stops changing (async refreshes render twice: bytes first, then symbols)
function H.settle()
  local last, stable_since = nil, vim.uv.now()
  vim.wait(5000, function()
    local now = table.concat(H.lines(), "\n")
    if now ~= last then
      last, stable_since = now, vim.uv.now()
    end
    return vim.uv.now() - stable_since >= 300
  end, 20)
end

--- Assert that no line shows `text` once the view has settled
function H.expect_none(text, opts)
  H.settle()
  local line = H.wait_line(text, vim.tbl_extend("force", opts or {}, { timeout = 1 }))
  return H.check(line == nil, "expected no line containing " .. vim.inspect(text), H.dump)
end

--- Memory row (by 0-based index) once rendered
function H.row(i)
  vim.wait(3000, function() return H.lines()[2 + i] ~= nil end, 20)
  return H.lines()[2 + i] or ""
end

--- Highlight groups of the memory view extmarks
function H.highlights()
  local ns = vim.api.nvim_get_namespaces()["dap_memory"]
  return vim.tbl_map(function(m) return { row = m[2], col = m[3], group = m[4].hl_group } end,
    vim.tbl_filter(function(m) return m[4].hl_group end,
      vim.api.nvim_buf_get_extmarks(H.buf(), ns, 0, -1, { details = true })))
end

--- Jump the view to `expr` and wait until its header shows it
function H.show(expr)
  H.mem.goto_expr(expr)
  return H.expect("Memory @ " .. expr)
end

--- Put the source cursor on the nth occurrence of `text` and run goto_cursor()
function H.goto_cursor(text, nth)
  vim.api.nvim_set_current_win(H.src_win)
  local line, col = H.find(text, nth)
  vim.api.nvim_win_set_cursor(0, { line, col })
  H.mem.goto_cursor()
end

--- Focus the memory window and send keys (mappings apply)
function H.keys(keys)
  vim.api.nvim_set_current_win(H.win())
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

--- Move the cursor in the memory window (1-based buffer line, 0-based column)
function H.cursor(line, col)
  vim.api.nvim_set_current_win(H.win())
  vim.api.nvim_win_set_cursor(0, { line, col or 0 })
end

--- Choose a display format through the `f` key
function H.format(id)
  H.pick = function(f) return f.id == id end
  H.keys("f")
  H.pick = nil
  return H.expect(" " .. id .. ", ")
end

function H.floats()
  return vim.tbl_filter(function(w) return vim.api.nvim_win_get_config(w).relative ~= "" end, vim.api.nvim_list_wins())
end

return H
