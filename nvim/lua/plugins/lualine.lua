return {
  {
    'nvim-lualine/lualine.nvim',
    dependencies = {
      'nvim-mini/mini.icons',
      'Mofiqul/dracula.nvim',
      'Mofiqul/vscode.nvim',
    },
    config = function()
      local vscPalette = require("vscode.colors").get_colors()
      local lualine_theme = require("lualine.themes.vscode")

      lualine_theme.insert.a.bg = vscPalette.vscRed
      lualine_theme.insert.b.fg = vscPalette.vscRed

      -- Custom lualine component to show DAP status
      local dap_status_comp = require("lualine.component"):extend()
      function dap_status_comp:init(options)
        dap_status_comp.super.init(self, options)
      end

      function dap_status_comp:update_status()
        -- Don't force nvim-dap to load just to render the statusline; there's no session until it's loaded anyway
        return package.loaded["dap"] and require("dap").status() or ""
      end

      -- If there's a lualine theme available for the colorscheme, use it
      local lualine_colorschemes = { "fluoromachine", "lackluster", "tokyonight" }

      local themestr = "auto"
      if G_COLORSCHEME == "dracula" then
        themestr = "dracula-nvim"
      elseif G_COLORSCHEME == "vscode" then
        themestr = lualine_theme
      elseif vim.list_contains(lualine_colorschemes, G_COLORSCHEME) then
        themestr = G_COLORSCHEME
      end

      require("lualine").setup({
        extensions = {
          "fugitive",
          "fzf",
          "man",
          "nvim-tree",
          -- "nvim-dap-ui",
          "quickfix",
          "trouble",
        },
        options = {
          theme = themestr
        },
        sections = {
          lualine_b = {
            "branch",
            "diff",
            {
              "diagnostics",
              sources = { "nvim_lsp", "nvim_diagnostic" },
              symbols = { error = "E", warn = "W", info = "I", hint = "H" },
              -- update_in_insert = true,
            },
          },
          lualine_c = {
            {
              "filename",
              file_status = true,
              newfile_status = true,
              path = 1,
              symbols = {
                modified = "[+]",
                readonly = "",
                unnamed = "[No Name]",
                newfile = "[New]",
              },
            },
            {
              dap_status_comp,
              color = { fg = vscPalette.vscDarkYellow },
            },
          },
          lualine_x = { "encoding", "fileformat", "filetype" },
        },
        tabline = {
          lualine_a = {
            {
              "buffers",
              show_filename_only = true,
              hide_filename_extension = false,
              show_modified_status = true,
              mode = 2, -- show buffer name + index
              max_length = vim.o.columns,
              filetype_names = {
                fugitiveblame = " ",
                NvimTree = "🌲",
                TelescopePrompt = "🔭",
              },
              use_mode_colors = true,
            },
          },
        },
      })
    end
  }
}
