-- Integration tests against codelldb (the adapter rustaceanvim uses), covering the full feature set
local H = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/helpers.lua")
H.setup("codelldb")
H.start("speak(anim);")
local dap = require("dap")
local VTABLE = "<fixture::Cat as fixture::Animal>::{vtable}"
local CELL0 = 20 -- column of the first value cell ("0x" + 16 hex digits + 2 spaces)

--- Address shown in the header for the current anchor ("... = 0x1234 │ ...")
local function anchor_addr()
  return tonumber(H.lines()[1]:match("= 0x(%x+)"), 16)
end

H.test("defaults to the symbols layout", function()
  H.show("&cat")
  H.expect("symbols, 8 B/word")
  H.settle()
  H.eq(vim.api.nvim_buf_line_count(H.buf()), vim.fn.winheight(H.win()), "the buffer fills the window exactly")
  H.keys("t")
  H.expect("x1, 16 B/row")
end)

H.test("hex layout names variables and what pointers point to", function()
  H.expect("│ codelldb")
  H.expect("◂ cat")
  H.expect("◂ dog")
  H.expect("◂ nums")
  H.expect("◂ fptr  → fixture::speak")
  H.expect("◂ anim  → &cat  → &" .. VTABLE)
end)

H.test("value vs location semantics", function()
  H.show("anim") -- a pointer: jump to what it points to
  H.check(H.row(0):find("◂ cat", 1, true), "`anim` should show the memory of `cat`", H.dump)
  H.show("&anim") -- where the pointer itself lives
  H.check(H.row(0):find("◂ anim", 1, true), "`&anim` should show the fat pointer itself", H.dump)
end)

H.test("symbols layout labels fields and pointer targets", function()
  H.keys("t")
  H.expect("symbols, 8 B/word")
  H.expect("anim.pointer  → &cat")
  H.expect("anim.vtable  → &" .. VTABLE)
  H.show("&cat")
  H.expect("cat.name.data_ptr")
  H.expect("cat.lives")
  H.expect("nums[4]")
  H.show("$rsp") -- registers resolve too
end)

H.test("follow pointer and jump history", function()
  H.show("&anim")
  H.cursor(3, CELL0) -- the vtable word
  H.keys("<CR>")
  H.expect(VTABLE .. ".size")
  H.expect("__method3  → <fixture::Cat as fixture::Animal>::say_hi")
  H.keys("<BS>")
  H.expect("Memory @ &anim")
  H.keys("<C-i>")
  H.expect(VTABLE .. ".drop_in_place")
  H.keys("t")
  H.expect("x1, 16 B/row")
end)

H.test("go to the variable/function under the cursor", function()
  H.goto_cursor("speak(anim)") -- a function
  H.expect("Memory @ &speak")
  H.expect("◂ fixture::speak")
  H.goto_cursor("anim);") -- a local
  H.expect("Memory @ &anim")
  H.goto_cursor("COUNTER: u64") -- a static
  H.expect("ef be ad de")
  H.settle() -- symbol labels arrive in a second render
  local _, n = H.row(0):gsub("fixture::COUNTER", "")
  H.eq(n, 1, "COUNTER labeled once (variable and ELF symbol are deduplicated)")
  -- Ambiguous: two impls; the picker is offered and the chosen one is shown
  local selects = #H.selects
  H.pick = function(c) return c.label:find("Cat", 1, true) ~= nil end
  H.goto_cursor("say_hi(&self) {") -- the Dog impl (first match)
  H.expect("◂ <fixture::Cat as fixture::Animal>::say_hi")
  H.pick = nil
  H.eq(#H.selects, selects + 1, "picker shown")
  H.eq(#(H.selects[#H.selects] or { items = {} }).items, 2, "both impls offered")
  -- A field (`self.name`) isn't looked up on its own, so no unrelated `name` symbols are offered
  H.goto_cursor("name)")
  H.expect_notify("couldn't resolve `self.name`")
  H.eq(#H.selects, selects + 1, "no picker for a field")
  H.goto_cursor("trait")
  H.expect_notify("couldn't resolve `trait`")
end)

H.test("unreadable memory and page boundaries", function()
  H.show("0x10")
  H.check(H.row(0):find("^0x0000000000000010  %?%? %?%?"), "unmapped memory shows ??", H.dump)
  H.expect_none("◂") -- no stale labels from the previous view
  local stop = H.stack_end()
  H.mem.goto_expr(("0x%x - 0x20"):format(stop)) -- also exercises the `expr - offset` fallback
  H.expect(("= 0x%x"):format(stop - 0x20))
  H.check(not H.row(1):find("??", 1, true), "last stack row is readable", H.dump)
  H.check(H.row(2):find(("^0x%016x  %%?%%?"):format(stop)), "first byte past the stack is unreadable", H.dump)
end)

H.test("display formats", function()
  H.show("&nums")
  H.format("x4")
  H.expect("00000001 00000002 00000003 00000004")
  H.expect("41424344 00000006")
  H.format("d4")
  H.expect("1094861636")
  H.format("u8")
  H.expect("8589934593")
  H.format("f4")
  H.expect("12.14142")
  H.format("d1")
  H.expect("68   67   66   65")
  H.format("x1")
end)

H.test("bytes per row", function()
  H.keys("c")
  H.expect("x1, 32 B/row")
  H.keys("c")
  H.expect("x1, 8 B/row")
  H.keys("c")
  H.expect("x1, 16 B/row")
  H.format("x4") -- the next test edits in this layout
  H.expect("41424344 00000006")
end)

H.test("editing memory", function()
  H.cursor(3, CELL0) -- nums[4] in the x4 layout
  H.input = "0xcafebabe"
  H.keys("s")
  H.expect("cafebabe 00000006")
  H.check((H.eval("nums") or ""):find("3405691582", 1, true), "debugger sees the write", function() return H.eval("nums") end)
  H.format("d4")
  H.cursor(2, CELL0) -- nums[0]
  H.input = "-42"
  H.keys("s")
  H.expect("         -42")
  H.check((H.eval("nums") or ""):find("4294967254", 1, true), "debugger sees the signed write")
  H.input = "99999999999"
  H.keys("s")
  H.expect_notify("does not fit")
  H.eq(H.inputs[#H.inputs].default, "-42", "prompt pre-filled with the current value")
  H.format("x1")
end)

H.test("yank address and value", function()
  H.cursor(2, CELL0)
  H.keys("y")
  H.eq(vim.fn.getreg('"'), ("0x%x"):format(anchor_addr()), "address")
  H.keys("Y")
  H.eq(vim.fn.getreg('"'), "0xd6", "value of the first byte of -42")
end)

H.test("scrolling past the loaded rows", function()
  local base = anchor_addr()
  H.cursor(2, 0)
  H.keys("k")
  H.check(H.wait_line(("^0x%016x"):format(base - 16), { pattern = true }), "k on the first row scrolls up a row", H.dump)
  H.keys("<C-e>")
  H.check(H.wait_line(("^0x%016x"):format(base), { pattern = true }), "<C-e> scrolls down a row", H.dump)
  local rows = vim.api.nvim_buf_line_count(H.buf()) - 1
  H.cursor(rows + 1, 0)
  H.keys("j")
  H.check(H.wait_line(("^0x%016x"):format(base + rows * 16), { pattern = true }), "j on the last row loads the next row", H.dump)
end)

H.test("the legend stays visible when the buffer is scrolled", function()
  H.settle()
  local base, win = tonumber(H.row(0):match("^0x(%x+)"), 16), H.win()
  -- Mouse wheel / zt / <C-e> scroll the buffer (the cursor moves along); the WinScrolled handler turns
  -- that into memory scrolling
  vim.api.nvim_win_call(win, function() vim.fn.winrestview({ topline = 3, lnum = 5 }) end)
  vim.api.nvim_exec_autocmds("WinScrolled", {})
  H.eq(vim.fn.line("w0", win), 1, "legend line back at the top")
  H.settle() -- the memory scroll re-renders asynchronously
  H.check(H.row(0):find(("^0x%016x"):format(base + 2 * 16)), "memory scrolled by the same 2 rows", H.dump)
end)

H.test("help is a centered modal popup", function()
  local mem_win = H.win()
  H.keys("g?")
  local cfg = vim.api.nvim_win_get_config(0)
  H.eq(cfg.relative, "editor", "float relative to the editor")
  H.check(vim.inspect(cfg.title):find("Memory view keymaps", 1, true), "titled")
  H.check(vim.api.nvim_buf_get_lines(0, 0, 1, false)[1]:find("also <leader>dM", 1, true), "generated from the keymap table")
  for _, key in ipairs({ "q", "<Esc>", "g?" }) do
    H.keys("g?")
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(key, true, false, true), "mx", false)
    H.eq(#H.floats(), 0, "closed by " .. key)
    H.eq(vim.api.nvim_get_current_win(), mem_win, "focus back in the view after " .. key)
  end
  H.keys("g?")
  vim.cmd("wincmd p")
  vim.wait(200)
  H.eq(#H.floats(), 0, "closed when focus leaves")
end)

--- Whether the first memory row has any red (changed) cell, once the view settled
local function first_row_red()
  H.settle()
  return vim.iter(H.highlights()):any(function(h) return h.group == "DapMemChanged" and h.row == 1 end)
end

H.test("bytes are red only if they changed since the previous stop", function()
  H.show("&fixture::COUNTER")
  H.expect("ef be ad de")
  H.step(dap.step_into)
  H.wait_frame("speak")
  H.check(not first_row_red(), "unchanged across the step: white", H.dump)
  H.step(dap.step_over) -- COUNTER += 1
  H.expect("f0 be ad de")
  H.check(first_row_red(), "changed by the step: red", function() return vim.inspect(H.highlights()) end)
  H.step(dap.step_over)
  H.check(not first_row_red(), "unchanged by the next step: back to white", H.dump)
end)

H.test("frame switching", function()
  H.show("&animal")
  H.expect("◂ animal  → &" .. VTABLE)
  dap.up()
  H.wait_frame("main")
  H.expect("→ &cat  → &" .. VTABLE) -- `cat` is visible from main
  dap.down()
  H.wait_frame("speak")
end)

H.test("a change made while the view was hidden doesn't stay red", function()
  H.show("&fixture::COUNTER")
  H.expect("f0 be ad de")
  require("dap-view").show_view("scopes")
  H.step(dap.step_out)
  local fptr_line = H.find("fptr(&dog)")
  for _ = 1, 5 do -- over `speak(&dog)` (COUNTER += 1 while hidden) to the `fptr(&dog)` line
    if dap.session().current_frame.line == fptr_line then
      break
    end
    H.step(dap.step_over)
  end
  H.eq(dap.session().current_frame.line, fptr_line, "reached fptr(&dog)")
  H.step(dap.step_into) -- into speak again; COUNTER doesn't change at this stop
  H.wait_frame("speak")
  require("dap-view").show_view("memory")
  H.expect("f1 be ad de")
  H.check(not first_row_red(), "not changed since the previous stop: white", H.dump)
end)

H.test("session end and restart re-evaluate the anchor", function()
  dap.up()
  H.wait_frame("main")
  H.show("&cat")
  dap.terminate()
  H.expect("Debug session ended.")
  H.start("speak(anim);")
  H.expect("◂ cat")
end)

H.finish()
