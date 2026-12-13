-- Checks the nvim-dap-memory wiring in this config (nvim/lua/plugins/dap.lua): keymaps, the dap-view section
-- and switching tabs. Reuses the plugin's test harness and Rust fixture. Run inside the full config:
--     nvim --headless -c "luafile nvim/test/dap_memory_config.lua"
local plugin = require("lazy.core.config").plugins["nvim-dap-memory"] or error("nvim-dap-memory is not in the lazy spec")
local H = dofile(plugin.dir .. "/test/helpers.lua")
if vim.fn.executable(H.program) ~= 1 then
  vim.system({ "cargo", "build", "-q" }, { cwd = H.fixture }):wait()
end
local leader = vim.g.mapleader or "\\"

vim.cmd.edit(H.src)
H.src_win = vim.api.nvim_get_current_win()

H.test("global keymaps", function()
  local descs = {}
  for _, m in ipairs(vim.api.nvim_get_keymap("n")) do
    descs[m.lhs] = m.desc
  end
  H.check((descs[leader .. "dm"] or ""):find("under cursor", 1, true), "<leader>dm shows what's under the cursor")
  H.check((descs[leader .. "dM"] or ""):find("address", 1, true), "<leader>dM prompts for an address")
end)

H.test("dap-view section", function()
  require("dap") -- loads nvim-dap and, as its dependency, nvim-dap-view (whose config registers the view)
  local winbar = require("dap-view.setup").config.winbar
  H.check(winbar.custom_sections.memory ~= nil, "memory section registered")
  H.check(vim.tbl_contains(winbar.sections, "memory"), "memory section listed")
end)

H.mem = require("dap-memory")
H.adapter = "codelldb" -- defined by dap.lua
H.stub_ui()
H.start("speak(anim);")

local function feed(keys)
  vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "mx", false)
end

H.test("<leader>dM prompts and opens the view", function()
  H.input = "&anim"
  feed(leader .. "dM")
  H.expect("Memory @ &anim")
  H.expect("symbols, 8 B/word") -- default layout
  H.eq(require("dap-view.state").current_section, "memory", "dap-view switched to the memory tab")
end)

H.test("<leader>dm shows the variable under the cursor", function()
  local line, col = H.find("cat = Cat")
  vim.api.nvim_win_set_cursor(H.src_win, { line, col })
  vim.api.nvim_set_current_win(H.src_win)
  feed(leader .. "dm")
  H.expect("Memory @ &cat")
end)

H.test("switching dap-view tabs", function()
  local state = require("dap-view.state")
  vim.api.nvim_set_current_win(state.winnr)
  feed("S")
  vim.wait(500)
  H.eq(state.current_section, "scopes", "S selects scopes")
  feed("M")
  vim.wait(500)
  H.eq(state.current_section, "memory", "M selects memory")
  H.eq(vim.api.nvim_win_get_buf(state.winnr), H.buf(), "memory buffer shown")
end)

H.test("stepping keeps the view live", function()
  require("dap").step_over()
  vim.wait(500)
  H.wait_stopped()
  H.expect("Memory @ &cat")
  H.expect("cat.name.data_ptr")
  local errors = vim.tbl_filter(function(n) return n:find("dap-memory:", 1, true) end, H.notifications)
  H.eq(#errors, 0, "no dap-memory errors: " .. vim.inspect(errors))
end)

H.finish()
