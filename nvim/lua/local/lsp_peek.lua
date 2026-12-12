-- Peek an LSP location (e.g. a definition) in a floating window, in the spirit of lspsaga's peek_definition.
-- The float shows the real buffer, so it can be scrolled/searched/edited. Inside the float:
--   q / <Esc>  close the peek window
--   <CR>       open the location in the window the peek was started from
-- The float also closes as soon as focus leaves it.
local M = {}

local KEYS = { "q", "<Esc>", "<CR>" }

---@param item vim.quickfix.entry
---@param origin_win integer window the peek was started from
local function open(item, origin_win)
  local existed = vim.fn.bufexists(item.filename) == 1
  local bufnr = item.bufnr or vim.fn.bufadd(item.filename)
  local was_loaded = vim.api.nvim_buf_is_loaded(bufnr)
  vim.fn.bufload(bufnr)

  local width = math.floor(vim.o.columns * 0.8)
  local height = math.floor(vim.o.lines * 0.5)
  local win = vim.api.nvim_open_win(bufnr, true, {
    relative = "editor",
    row = math.floor((vim.o.lines - height) / 2) - 1,
    col = math.floor((vim.o.columns - width) / 2),
    width = width,
    height = height,
    border = "rounded",
    title = " " .. vim.fn.fnamemodify(vim.api.nvim_buf_get_name(bufnr), ":~:.") .. " ",
    title_pos = "center",
  })
  vim.api.nvim_win_set_cursor(win, { item.lnum, math.max(item.col - 1, 0) })
  vim.cmd.normal({ "zz", bang = true })

  -- Temporarily override buffer-local mappings for our keys, restoring any pre-existing ones afterwards
  local saved_maps = {}
  for _, lhs in ipairs(KEYS) do
    local m = vim.fn.maparg(lhs, "n", false, true)
    if m.buffer == 1 then
      saved_maps[lhs] = m
    end
  end

  -- When true, the buffer is kept around after the float closes (i.e. we're jumping to it)
  local keep_buf = false
  local group = vim.api.nvim_create_augroup("local.lsp_peek." .. win, { clear = true })

  local function cleanup()
    pcall(vim.api.nvim_del_augroup_by_id, group)
    for _, lhs in ipairs(KEYS) do
      pcall(vim.keymap.del, "n", lhs, { buffer = bufnr })
      if saved_maps[lhs] then
        vim.fn.mapset(saved_maps[lhs])
      end
    end
    -- Don't leave behind buffers that only existed for the peek
    if keep_buf or was_loaded then
      return
    end
    vim.schedule(function()
      if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].modified or #vim.fn.win_findbuf(bufnr) > 0 then
        return
      end
      pcall(vim.api.nvim_buf_delete, bufnr, { unload = existed })
    end)
  end

  local function close()
    if vim.api.nvim_win_is_valid(win) then
      vim.api.nvim_win_close(win, true)
    end
  end

  local function jump()
    local pos = vim.api.nvim_win_get_cursor(win)
    keep_buf = true
    close()
    if vim.api.nvim_win_is_valid(origin_win) then
      vim.api.nvim_set_current_win(origin_win)
    end
    vim.cmd.normal({ "m'", bang = true }) -- Add the jump origin to the jumplist
    vim.bo[bufnr].buflisted = true
    vim.api.nvim_win_set_buf(0, bufnr)
    vim.api.nvim_win_set_cursor(0, pos)
  end

  local map_opts = { buffer = bufnr, nowait = true }
  vim.keymap.set("n", "q", close, vim.tbl_extend("force", map_opts, { desc = "Close peek window" }))
  vim.keymap.set("n", "<Esc>", close, vim.tbl_extend("force", map_opts, { desc = "Close peek window" }))
  vim.keymap.set("n", "<CR>", jump, vim.tbl_extend("force", map_opts, { desc = "Open peeked location" }))

  vim.api.nvim_create_autocmd("WinClosed", { group = group, pattern = tostring(win), once = true, callback = cleanup })
  vim.api.nvim_create_autocmd("WinLeave", {
    group = group,
    callback = function()
      if vim.api.nvim_get_current_win() == win then
        vim.schedule(close)
      end
    end,
  })
end

--- Peek the result of an LSP location request for the symbol under the cursor
---@param method "definition"|"type_definition"|"declaration"|"implementation"
function M.peek(method)
  local origin_win = vim.api.nvim_get_current_win()
  vim.lsp.buf[method]({
    on_list = function(list)
      local item = list.items[1]
      if item then
        open(item, origin_win)
      else
        vim.notify("No " .. method:gsub("_", " ") .. " found", vim.log.levels.WARN)
      end
    end,
  })
end

return M
