-- which-key.nvim
-- Shows completions for a command as characters are entered
-- (after vim.o.timeoutlen); can also be manually invoked with
-- :WhichKey <partial command...>
-- Also adds hooks in normal mode: will show marks when ` is pressed, and
-- registers when " is pressed, and will also show a menu for spelling suggestions
-- when z= is pressed
return {
  {
    "folke/which-key.nvim",
    event = "VeryLazy",
    config = function()
      local wk = require("which-key")
      local window_hydra = require("local.window_hydra")
      wk.setup({
        preset = "modern",
        notify = true,
        sort = { "alphanum", "mod" },
        delay = function(ctx)
          -- Never show the popup while <C-w> (window commands) is pending
          if ctx.mode == "n" and vim.startswith(ctx.keys, "<C-W>") then
            return window_hydra.NEVER_MS
          end
          return ctx.plugin and 0 or 200 -- which-key's default
        end,
      })

      -- Group names live in a shared table so the VSCode which-key menu can use them too
      wk.add(require("local.vars").KEY_GROUPS)

      -- Hydra mode for window navigation: after <C-w>h/j/k/l, further window commands can be chained (e.g. `<C-w>hhj`)
      -- until <Esc> or a 2 second timeout; see local/window_hydra.lua
      for dir, name in pairs({ h = "left", j = "below", k = "above", l = "right" }) do
        vim.keymap.set("n", "<C-w>" .. dir, function() require("local.window_hydra").move(dir) end,
          { desc = "Go to the " .. name .. " window (hydra)" })
      end
    end
  }
}
