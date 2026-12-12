-- IDE-like breadcrumbs of LSP symbols in the winbar; replaces lspsaga's symbol_in_winbar.
-- N.B. no lazy-loading triggers needed, since the plugin already lazy-loads itself
return {
  "Bekaboo/dropbar.nvim",
  opts = {
    bar = {
      -- Only attach to windows whose buffer has a language server that provides document symbols (re-checked on
      -- LspAttach), so buffers without one don't get an empty winbar
      enable = function(buf, win, _)
        buf = buf == 0 and vim.api.nvim_get_current_buf() or buf
        if
            not vim.api.nvim_buf_is_valid(buf)
            or not vim.api.nvim_win_is_valid(win)
            or vim.fn.win_gettype(win) ~= ""
            or vim.wo[win].winbar ~= ""
        then
          return false
        end
        return not vim.tbl_isempty(vim.lsp.get_clients({ bufnr = buf, method = "textDocument/documentSymbol" }))
      end,
      -- Only show LSP symbols; the file path is already shown elsewhere in the UI
      sources = function(_, _)
        return { require("dropbar.sources").lsp }
      end,
    },
  },
}
