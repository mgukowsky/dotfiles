return {
  "folke/snacks.nvim",
  -- snacks must load eagerly: it defines the global `Snacks` and hooks startup events
  lazy = false,
  priority = 1000,
  opts = {
    dim = {
      animate = { enabled = false },
    },
    -- Vertical lines for each indent level
    indent = {
      indent = { char = "¦" },
      scope = { enabled = false },
    },
    -- Replaces vim.ui.input (vim.ui.select is handled by telescope-ui-select)
    input = { enabled = true },
    -- Replaces vim.notify
    notifier = { enabled = true },
    -- Highlight LSP references of the word under the cursor
    words = { enabled = true },
    zen = {
      toggles = { dim = true },
      center = true,
      show = { statusline = false, tabline = false },
      -- blend = 0 makes the backdrop fully opaque, hiding everything behind the zen window
      win = { style = "zen", backdrop = { blend = 0 } },
    },
  },
  keys = {
    { "<leader>f", function() Snacks.zen() end,           desc = "Toggle Zen mode" },
    { "<M-a>",     function() Snacks.notifier.hide() end, desc = "Dismiss notifications" },
    -- Similar to VSCode Ctrl+`; also mapped in terminal mode so it can hide the terminal
    { "<leader>`", function() require("local.terminal").toggle() end, mode = { "n", "t" }, desc = "Toggle terminal" },
    { "<leader>~", function() require("local.terminal").select() end, desc = "Select terminal" },
  }
}
