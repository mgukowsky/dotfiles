-- Flash a fading highlight at the cursor after big jumps, window switches, and focus changes, so the cursor is easy
-- to find (replaces beacon.nvim).
local M = {}

local CONFIG = {
  width = 40,    -- Initial width of the flash, in columns
  winblend = 70, -- Initial transparency of the flash (0-100)
  step = 2,      -- Columns/blend percentage removed each frame
  frame_ms = 16, -- ~60fps
  min_jump = 10, -- Min number of lines the cursor must move to trigger a flash
}

local buf = nil ---@type integer?
local active = nil ---@type { win: integer, timer: uv.uv_timer_t }?

local function stop()
  if not active then
    return
  end
  active.timer:stop()
  active.timer:close()
  if vim.api.nvim_win_is_valid(active.win) then
    vim.api.nvim_win_close(active.win, true)
  end
  active = nil
end

--- Flash the beacon at the current cursor position
function M.flash()
  -- Ignore floating windows (pickers, popups, etc.) and the cmdline window
  if vim.api.nvim_win_get_config(0).relative ~= "" or vim.fn.getcmdwintype() ~= "" then
    return
  end

  stop()
  if not (buf and vim.api.nvim_buf_is_valid(buf)) then
    buf = vim.api.nvim_create_buf(false, true)
  end

  local width = CONFIG.width
  local blend = CONFIG.winblend
  local win = vim.api.nvim_open_win(buf, false, {
    relative = "cursor",
    row = 0,
    col = 0,
    width = width,
    height = 1,
    style = "minimal",
    focusable = false,
    noautocmd = true,
    zindex = 1, -- Stay below any other floats
  })
  vim.wo[win].winhighlight = "Normal:Beacon"
  vim.wo[win].winblend = blend

  local timer = assert(vim.uv.new_timer())
  active = { win = win, timer = timer }
  timer:start(CONFIG.frame_ms, CONFIG.frame_ms, vim.schedule_wrap(function()
    if not active or active.win ~= win then
      return
    end
    width = width - CONFIG.step
    blend = blend + CONFIG.step
    if width <= 0 or blend >= 100 or not vim.api.nvim_win_is_valid(win) then
      stop()
      return
    end
    vim.api.nvim_win_set_width(win, width)
    vim.wo[win].winblend = blend
  end))
end

function M.setup()
  local group = vim.api.nvim_create_augroup("local.beacon", { clear = true })

  local function set_hl()
    vim.api.nvim_set_hl(0, "Beacon", { bg = "white", ctermbg = 15, default = true })
  end
  set_hl()
  -- Colorschemes clear all highlight groups, so the default needs to be re-applied
  vim.api.nvim_create_autocmd("ColorScheme", { group = group, callback = set_hl })

  vim.api.nvim_create_autocmd({ "WinEnter", "FocusGained" }, {
    group = group,
    desc = "Beacon: flash cursor on window/focus change",
    callback = function() vim.schedule(M.flash) end,
  })

  vim.api.nvim_create_autocmd("CursorMoved", {
    group = group,
    desc = "Beacon: flash cursor after big jumps",
    callback = function()
      -- Track both the line on screen and in the buffer, so scrolling (e.g. <C-d>) doesn't trigger a flash
      local screen_line, buf_line = vim.fn.winline(), vim.fn.line(".")
      local prev = vim.w.beacon_prev
      vim.w.beacon_prev = { screen_line, buf_line }
      if prev and math.abs(screen_line - prev[1]) > CONFIG.min_jump and math.abs(buf_line - prev[2]) > CONFIG.min_jump then
        vim.schedule(M.flash)
      end
    end,
  })
end

return M
