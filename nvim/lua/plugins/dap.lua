local function install_dap_signs()
  vim.fn.sign_define("DapBreakpoint", { text = "🔴", texthl = "", linehl = "BreakpointSet", numhl = "" })
  vim.fn.sign_define("DapBreakpointCondition", { text = "🛑", texthl = "", linehl = "BreakpointSet", numhl = "" })
  vim.fn.sign_define("DapLogPoint", { text = "🔶", texthl = "", linehl = "BreakpointSet", numhl = "" })
  vim.fn.sign_define("DapStopped", { text = "🟠", texthl = "", linehl = "debugPC", numhl = "" })
  vim.fn.sign_define("DapBreakpointRejected", { text = "🔘", texthl = "", linehl = "", numhl = "" })
end

local function setup_dap()
  install_dap_signs()

  local dap = require("dap")
  local dap_util = require("local.dap_util")
  dap.adapters = {
    -- vscode cpptools DAP, per
    -- https://github.com/mfussenegger/nvim-dap/wiki/C-C---Rust-(gdb-via--vscode-cpptools)
    cppdbg = {
      id = "cppdbg",
      type = "executable",
      command = dap_util.get_cpptools_path(),
    },
    -- Native GDB DAP; doesn't seem to be quite as good as the vscode cpptools
    gdb = {
      id = "gdb",
      type = "executable",
      command = "gdb",
      args = { "-i", "dap" },
    },
    lldb = {
      id = "lldb",
      type = "executable",
      command = "lldb",
    },
    codelldb = {
      executable = {
        command = "codelldb",
        args = { "--port", "${port}" },
        -- On windows you may have to uncomment this:
        -- detached = false,
      },
      id = "codelldb",
      port = "${port}",
      type = "server",
    },
    -- We let nvim-dap-python handle this configuration
    -- python = {
    --   id = 'python',
    --   type = 'executable',
    --   command = '/tmp/venv/bin/python',
    --   args = { '-m', 'debugpy.adapter' },
    --   options = {
    --     source_filetype = 'python',
    --   },
    -- }
  }

  -- N.B. nvim-dap's default launch.json decoder (vim.json.decode) already skips comments
  local dap_vscode = require("dap.ext.vscode")
  -- N.B. that this will cause multiple "cppdbg: <cfg name>" entries to show up in the
  -- list of configurations
  dap_vscode.type_to_filetypes.cppdbg = { "c", "cpp", "rust" }

  -- Per https://github.com/mfussenegger/nvim-dap/wiki/Debug-Adapter-installation#ccrust-via-lldb-vscode
  dap.configurations.c = dap.configurations.cpp
  dap.configurations.rust = dap.configurations.cpp
end

-- Step to the next instruction, bringing the Disassembly view into focus
local function step_instruction()
  require("dap-view").open()
  require("dap").step_into({ granularity = "instruction" })

  -- Can't unconditionally call this, since `show_view` will focus the disassembly
  -- window if it's already being shown
  if require("dap-view.state").current_section ~= "disassembly" then
    require("dap-view").show_view("disassembly")
  end
end

return {
  {
    "mfussenegger/nvim-dap",
    dependencies = {
      -- Specs listed below
      "igorlfs/nvim-dap-view",
      {
        "theHamsta/nvim-dap-virtual-text",
        opts = {
          all_frames = true,
          all_references = true,
          highlight_new_as_changed = true,
          only_first_definition = false,
        }
      },
      -- Loaded with DAP (not telescope), since the extension requires nvim-dap at load time. Telescope loads the
      -- extension on first access of `require("telescope").extensions.dap`, i.e. from the <leader>dq* mappings below.
      "nvim-telescope/telescope-dap.nvim",
      -- Runs launch.json preLaunchTask/postDebugTask (from tasks.json) when starting a debug session
      "stevearc/overseer.nvim",
    },
    keys = {
      { "<F5>",        function() require("dap").continue() end,          desc = "Continue (DAP)" },
      {
        "<F7>",
        function()
          local overseer = require("overseer")
          overseer.open()
          overseer.run_template()
        end,
        desc = "Run overseer template"
      },
      { "<F9>",        function() require("dap").toggle_breakpoint() end, desc = "Toggle breakpoint" },
      { "<F10>",       function() require("dap").step_over() end,         desc = "Step over" },
      { "<F11>",       function() require("dap").step_into() end,         desc = "Step into" },
      -- This is the keysym for Shift+F11 (i.e. F12 + 11)
      { "<F23>",       function() require("dap").step_out() end,          desc = "Step out" },
      -- This is the keysym for Alt+F11
      { "<F59>",       step_instruction,                                  desc = "Step instruction" },

      { "<leader>dbb", function() require("dap").toggle_breakpoint() end, desc = "Toggle breakpoint" },

      -- Per https://www.reddit.com/r/neovim/comments/15dtb8l/comment/ju4u4j7
      -- Seems like variables can be referenced directly and don't need the {} wrapping
      --  e.g. `i > 5` is OK;
      {
        "<leader>dbc",
        function()
          vim.ui.input({ prompt = "Breakpoint condition" }, function(input)
            if input then
              require("dap").set_breakpoint(input)
            else
              vim.notify("Breakpoint condition: No input!", vim.log.levels.ERROR)
            end
          end)
        end,
        desc = "Conditional breakpoint"
      },
      {
        "<leader>dbh",
        function()
          vim.ui.input({ prompt = "Hit condition (e.g. how many hits before stopping)" }, function(input)
            if input then
              require("dap").set_breakpoint(nil, input)
            else
              vim.notify("Hit condition: No input!", vim.log.levels.ERROR)
            end
          end)
        end,
        desc = "Hit conditional breakpoint"
      },

      -- Requires the {} dereferencing syntax
      --  e.g. `num is {num}` is necessary
      {
        "<leader>dbl",
        function()
          vim.ui.input({ prompt = "Trace log message" }, function(input)
            if input then
              require("dap").set_breakpoint(nil, nil, input)
            else
              vim.notify("Trace log: No input!", vim.log.levels.ERROR)
            end
          end)
        end,
        desc = "Set breakpoint with log message"
      },

      { "<leader>dc",  function() require("dap").continue() end,      desc = "Start/Continue execution" },

      { "<leader>dfc", function() require("dap").focus_frame() end,   desc = "Go to current (active) frame" },
      -- Alias
      { "<leader>dff", function() require("dap").focus_frame() end,   desc = "Go to current (active) frame" },
      { "<leader>dfd", function() require("dap").down() end,          desc = "Go down one frame" },
      { "<leader>dfr", function() require("dap").restart_frame() end, desc = "Restart execution of the current frame" },
      { "<leader>dfu", function() require("dap").up() end,            desc = "Go up one frame" },
      { "<leader>di",  step_instruction,                              desc = "Step instruction" },

      { "<leader>dK",  function() require("dap-view").hover() end,    desc = "Evaluate expression under cursor" },                            -- "next"
      -- Memory view (nvim-dap-memory, spec below); press `g?` inside the view for its keymaps
      {
        "<leader>dm",
        function() require("dap-memory").goto_cursor() end,
        mode = { "n", "x" },
        desc = "Memory view: go to variable/function under cursor"
      },
      { "<leader>dM",  function() require("dap-memory").goto_prompt() end,                    desc = "Memory view: go to address/expression" },
      { "<leader>dn",  function() require("dap").step_over() end,                             desc = "Step Over" }, -- "next"
      { "<leader>do",  function() require("dap").step_out() end,                              desc = "Step Out" },  -- "finish"
      { "<leader>dp",  function() require("dap").pause() end,                                 desc = "Pause execution" },
      { "<leader>ds",  function() require("dap").step_into() end,                             desc = "Step Into" },
      { "<leader>dv",  function() require("nvim-dap-virtual-text").toggle() end,              desc = "Toggle Virtual Text" },
      { "<leader>du",  function() require("dap").run_to_cursor() end,                         desc = "Run until current line" }, -- this will temporarily disable breakpoints
      { "<leader>dw",  function() require("dap-view").add_expr() end,                         desc = "Watch the current expression" },
      { "<leader>dx",  function() require("dap").terminate() end,                             desc = "Terminate running program" },

      { "<leader>dqq", function() require("telescope").extensions.dap.commands() end,         desc = "Command search" },
      { "<leader>dqb", function() require("telescope").extensions.dap.list_breakpoints() end, desc = "List breakpoints" },
      { "<leader>dqc", function() require("telescope").extensions.dap.configurations() end,   desc = "Select configuration" },
      { "<leader>dqf", function() require("telescope").extensions.dap.frames() end,           desc = "List frames" },
      { "<leader>dqv", function() require("telescope").extensions.dap.variables() end,        desc = "List variables" },
    },
    config = function()
      install_dap_signs()
      setup_dap()
    end
  },
  {
    "igorlfs/nvim-dap-view",
    dependencies = {
      {
        "mfussenegger/nvim-dap",
      },
      -- Memory view, registered as a dap-view section below. Add `dev = true` to load it from a local checkout in
      -- ~/Workspace/nvim-dap-memory instead (see `dev` in config/lazy.lua).
      "mgukowsky/nvim-dap-memory",
    },
    keys = {
      -- `true` here also hides the terminal window
      { "<leader>dt", function() require("dap-view").toggle(true) end, desc = "Toggle DAP UI" },
    },
    config = function()
      local dap_memory = require("dap-memory")
      dap_memory.setup()
      require("dap-view").setup({
        winbar = {
          default_section = "scopes",
          sections = { "console", "watches", "scopes", "exceptions", "breakpoints", "disassembly", "memory", "threads", "repl", "sessions" },
          custom_sections = {
            -- Visual Studio-style memory viewer, on the "M" tab
            memory = dap_memory.dapview_section(),
          },
          controls = { enabled = false },
        },
        help = { border = "rounded" },
      })
      -- nvim-dap-disasm must be set up after nvim-dap-view
      require("lazy").load({ plugins = { "nvim-dap-disasm" } })
    end,
  },
  {
    -- Loaded by nvim-dap-view's config; would otherwise load at startup and pull in the whole DAP stack
    "Jorenar/nvim-dap-disasm",
    lazy = true,
    config = true,
  },
  -- {
  --   "rcarriga/nvim-dap-ui",
  --   dependencies = { "nvim-neotest/nvim-nio" },
  --   keys = {
  --     { "<leader>dt", function() require("dapui").toggle() end,                    desc = "Toggle DAP UI" },
  --     { "<leader>d]", function() require("dapui").eval(nil, { enter = true }) end, desc = "Evaluate variable under cursor/highlight" },
  --   },
  --   config = function()
  --     setup_dap()
  --
  --     local dapui = require("dapui")
  --     dapui.setup()
  --
  --     -- Setup listeners to trigger/close the UI on debugging events
  --     local dap = require("dap")
  --     dap.listeners.before.attach.dapui_config = function()
  --       dapui.open()
  --     end
  --     dap.listeners.before.launch.dapui_config = function()
  --       dapui.open()
  --     end
  --     dap.listeners.before.event_terminated.dapui_config = function()
  --       dapui.close()
  --     end
  --     dap.listeners.before.event_exited.dapui_config = function()
  --       dapui.close()
  --     end
  --   end
  -- },
  {
    -- N.B. that the `debugpy` pip package needs to be installed for this to work
    "mfussenegger/nvim-dap-python",
    ft = "python",
    keys = {
      { "<leader>dqd", function() require("dap-python").test_class() end,  desc = "Test class under cursor" },
      { "<leader>drr", function() require("dap-python").test_class() end,  desc = "Test class under cursor" },
      { "<leader>dqD", function() require("dap-python").test_method() end, desc = "Test method under cursor" },
      { "<leader>drR", function() require("dap-python").test_method() end, desc = "Test method under cursor" },
    },
    config = function()
      local pypath = require("local.util").stdout_exec("which python3")
      require("dap-python").setup(pypath)
    end,
  },
}
