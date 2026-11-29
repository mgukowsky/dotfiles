-- Integration tests for the generic backend against gdb's native DAP or cppdbg (gdb via MI).
-- Usage: nvim --headless -u NONE -i NONE -l test_adapters.lua gdb|cppdbg
local H = dofile(vim.fs.dirname(debug.getinfo(1, "S").source:sub(2)) .. "/helpers.lua")
local adapter = _G.arg[1] or "gdb"
H.setup(adapter)
H.start("speak(anim);")
local CELL0 = 20

H.test(adapter .. ": variables and pointer symbols", function()
  H.show("&cat")
  H.expect("symbols, 8 B/word") -- default layout
  H.keys("t")
  H.expect("x1, 16 B/row")
  H.expect("│ " .. adapter)
  H.expect("◂ cat")
  H.expect("◂ fptr  → fixture::speak")
  H.expect("◂ anim  → &cat")
end)

H.test(adapter .. ": symbols layout", function()
  H.show("&anim")
  H.keys("t")
  H.expect("anim  → &cat")
  H.show("anim.vtable")
  H.expect("→ <fixture::Cat as fixture::Animal>::say_hi")
  H.keys("t")
  H.expect("x1, 16 B/row")
end)

H.test(adapter .. ": go to the variable/function under the cursor", function()
  H.goto_cursor("speak(anim)")
  H.expect("Memory @ &speak")
  H.goto_cursor("COUNTER: u64")
  H.expect("ef be ad de")
end)

H.test(adapter .. ": unreadable memory and page boundaries", function()
  H.show("0x10")
  H.check(H.row(0):find("^0x0000000000000010  %?%? %?%?"), "unmapped memory shows ??", H.dump)
  -- gdb fails whole requests that touch unmapped memory (retried page by page); cppdbg returns one bogus
  -- byte before the unmapped page (trimmed to the page boundary)
  local stop = H.stack_end()
  H.show(("0x%x"):format(stop - 0x20))
  H.check(not H.row(1):find("??", 1, true), "last stack row is readable", H.dump)
  H.check(H.row(2):find(("^0x%016x  %%?%%? %%?%%?"):format(stop)), "first byte past the stack is unreadable", H.dump)
end)

H.test(adapter .. ": editing memory", function()
  H.show("&nums")
  H.cursor(2, CELL0)
  H.input = "7f"
  H.keys("s")
  if require("dap").session().capabilities.supportsWriteMemoryRequest then
    H.expect("  7f 00 00 00 02")
    H.eq(H.eval("nums[0]"), "127", "debugger sees the write") -- (gdb shows aggregates as "")
  else
    H.expect_notify("doesn't support writing memory")
  end
end)

H.finish()
