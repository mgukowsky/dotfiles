return {
  'nvim-mini/mini.icons',
  lazy = true,
  opts = {},
  version = false,
  init = function()
    -- Serve mini.icons to any plugin that requires nvim-web-devicons (e.g. lualine, nvim-tree, telescope)
    package.preload["nvim-web-devicons"] = function()
      require("mini.icons").mock_nvim_web_devicons()
      return package.loaded["nvim-web-devicons"]
    end
  end,
}
