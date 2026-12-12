-- Task runner for tasks.json; also provides preLaunchTask/postDebugTask support for launch.json (see `dap = true`,
-- which is the default)
return {
  "stevearc/overseer.nvim",
  opts = {
    component_aliases = {
      -- The builtin default components, plus opening the task output in a float when a task starts
      default = {
        { "open_output", direction = "float", on_start = "always" },
        "on_exit_set_status",
        "on_complete_notify",
        { "on_complete_dispose", require_view = { "SUCCESS", "FAILURE" } },
      },
    },
  },
  keys = {
    { "<leader>oc", function() require("overseer").close() end, desc = "Close" },
    { "<leader>oo", function() require("overseer").open() end,  desc = "Open" },
    {
      "<leader>or",
      function()
        local overseer = require("overseer")
        overseer.open()
        overseer.run_template()
      end,
      desc = "Run"
    },
    { "<leader>ot", function() require("overseer").toggle() end, desc = "Toggle" },
  }
}
