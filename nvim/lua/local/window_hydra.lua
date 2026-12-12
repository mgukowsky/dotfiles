-- Hydra-style window navigation (replaces hydra.nvim): <C-w>h/j/k/l moves to a window, then keeps the which-key <C-w>
-- popup open in loop mode, so further window commands can be chained (e.g. `<C-w>hhj`) without repeating <C-w>.
-- Exits on <Esc>, or automatically after TIMEOUT_MS without a keypress.
local M = {}

local TIMEOUT_MS = 2000
local ESC = vim.keycode("<Esc>")
local ns = vim.api.nvim_create_namespace("local.window_hydra")
local timer = nil ---@type uv.uv_timer_t?

local function in_hydra()
  return require("which-key.state").state ~= nil
end

local function stop()
  vim.on_key(nil, ns)
  if timer then
    timer:stop()
    timer:close()
    timer = nil
  end
end

--- (Re)start the countdown until the hydra exits
local function arm()
  if not timer then
    return
  end
  timer:start(TIMEOUT_MS, 0, vim.schedule_wrap(function()
    stop()
    if in_hydra() then
      -- Sent as typed input, so the which-key loop (blocked waiting for a key) receives it
      vim.api.nvim_input("<Esc>")
    end
  end))
end

---@param dir "h"|"j"|"k"|"l"
function M.move(dir)
  vim.cmd.wincmd(dir)
  -- While the hydra is active, which-key executes this same mapping for each key pressed in the loop
  if in_hydra() then
    return
  end

  stop()
  timer = assert(vim.uv.new_timer())
  arm()
  -- Any key restarts the countdown; <Esc> ends the hydra
  vim.on_key(function(key)
    if key == ESC then
      vim.schedule(stop)
    else
      arm()
    end
  end, ns)
  require("which-key").show({ keys = "<C-w>", loop = true })
end

return M
