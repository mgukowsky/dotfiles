-- Floating terminals, backed by snacks.terminal
local M = {}

M.WIN_OPTS = { position = "float", border = "double" }

--- snacks.terminal closes its window on ExitPre, but closing a window there aborts the quit, so `:qa!` with a visible
--- terminal would take two tries. Drop that handler (it's re-registered from `events` whenever the window is shown).
---@param term snacks.win
---@return snacks.win
local function fix_exit(term)
  term.events = vim.tbl_filter(function(e) return e.event ~= "ExitPre" end, term.events or {})
  if term.augroup then
    for _, au in ipairs(vim.api.nvim_get_autocmds({ group = term.augroup, event = "ExitPre" })) do
      vim.api.nvim_del_autocmd(au.id)
    end
  end
  return term
end

--- Returns the snacks terminal displaying the current buffer, if any
---@return snacks.win?
local function current_term()
  local buf = vim.api.nvim_get_current_buf()
  for _, term in ipairs(Snacks.terminal.list()) do
    if term.buf == buf then
      return term
    end
  end
end

--- Toggle a floating terminal. A count (e.g. `2<leader>``) selects/creates the Nth terminal.
--- When invoked from inside a terminal, hides that terminal.
function M.toggle()
  local term = current_term()
  if term then
    term:hide()
    return
  end
  -- Equivalent to Snacks.terminal.toggle(), but with access to newly-created terminals
  local created
  term, created = Snacks.terminal.get(nil, { win = M.WIN_OPTS })
  if not term then
    return
  elseif created then
    fix_exit(term)
  else
    term:toggle()
  end
end

--- Pick one of the existing terminals and show it
function M.select()
  local terms = Snacks.terminal.list()
  if #terms == 0 then
    vim.notify("No terminals", vim.log.levels.WARN)
    return
  end
  table.sort(terms, function(a, b) return a.buf < b.buf end)
  vim.ui.select(terms, {
    prompt = "Select terminal",
    format_item = function(term)
      local info = vim.b[term.buf].snacks_terminal or {}
      return ("%d: %s"):format(info.id or 0, vim.b[term.buf].term_title or vim.api.nvim_buf_get_name(term.buf))
    end,
  }, function(term)
    if term then
      term:show():focus()
    end
  end)
end

--- rustaceanvim executor that runs commands in a floating snacks terminal. Like rustaceanvim's toggleterm executor,
--- the terminal stays open after the command exits, starts in normal mode, and `q` closes it.
---@type rustaceanvim.Executor
M.rustaceanvim_executor = {
  execute_command = function(command, args, cwd, opts)
    fix_exit(Snacks.terminal.open(require("rustaceanvim.shell").make_command_from_args(command, args), {
      cwd = cwd,
      env = opts and opts.env,
      interactive = false,
      win = M.WIN_OPTS,
    }))
  end,
}

return M
