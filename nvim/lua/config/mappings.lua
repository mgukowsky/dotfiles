-- Corresponds to ":noremap"
local map = vim.keymap.set

-- Save off the original Ctrl-l binding, which is useful for multicursor
local default_ctrl_l = vim.fn.maparg("<C-l>", "n", false, true)
if default_ctrl_l.rhs then
  map("n", "<M-q>", default_ctrl_l.rhs, { desc = default_ctrl_l.desc })
end

-- Easy buffer navigation
map("n", "<C-h>", vim.cmd.bp, { desc = "Previous buffer" })
map("n", "<C-l>", vim.cmd.bn, { desc = "Next buffer" })

-- Show Lazy UI
map("n", "<leader>z", function() require("lazy").home() end, { desc = "Lazy UI" })

-- Convert file to HTML
map("n", "<leader>qh", function() vim.cmd("TOhtml") end, { desc = "Convert to HTML" })
map("n", "<leader>qu", function() vim.cmd("Undotree") end, { desc = "Undotree" })

-- Use arrows for resizing splits instead of navigation; vim "hard mode" ;)
map("n", "<Up>", function() vim.cmd.resize(-2) end, { desc = "Resize horizontal up" })
-- '+2' needs to be passed as a string, otherwise the vim side will interpret this as setting
-- the size to 2
map("n", "<Down>", function() vim.cmd.resize("+2") end, { desc = "Resize horizontal down" })
map("n", "<Left>",
  function()
    vim.cmd({ cmd = "resize", args = { "-2" }, mods = { vertical = true } })
  end, { desc = "Resize vertical left" })
map("n", "<Right>",
  function()
    vim.cmd({ cmd = "resize", args = { "+2" }, mods = { vertical = true } })
  end, { desc = "Resize vertical right" })
