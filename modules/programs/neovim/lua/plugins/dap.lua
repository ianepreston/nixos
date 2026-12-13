
local PYTHON = require("utils.python").get_python()
local M = {
  "mfussenegger/nvim-dap",
  enabled = true,
  event = "VeryLazy",

  dependencies = {
    "nvim-neotest/nvim-nio",
    require "plugins.dap-conf.nvim-dap-ui",
    {
      "theHamsta/nvim-dap-virtual-text",
      enabled = true,
      opts = {},
    },
  },

  opts = {},
  keys = require "plugins.dap-conf.keys",

  config = function(_, opts)
    vim.api.nvim_set_hl(0, "DapStoppedLine", { default = true, link = "Visual" })

    vim.fn.sign_define("DapBreakpoint", { text = " ", texthl = "DiagnosticSignError" })
    vim.fn.sign_define("DapBreakpointCondition", { text = " ", texthl = "DiagnosticSignError" })
    vim.fn.sign_define("DapBreakpointRejected", { text = " ", texthl = "DiagnosticSignError" })

    local dap = require "dap"

    dap.adapters.python = {
      type = "executable",
      command = PYTHON, -- runs: python3 -m debugpy.adapter
      args = { "-m", "debugpy.adapter" },
    }

    dap.configurations.python = {
      {
        type = "python",
        request = "launch",
        name = "Launch file",
        program = "${file}", -- run the current buffer
        pythonPath = PYTHON,
        console = "integratedTerminal",
        justMyCode = false,
      },
    }
  end,
}

return M
