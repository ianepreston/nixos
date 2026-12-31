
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

    -- `debugpy-adapter` (neovim.nix) bundles its own python with debugpy; PYTHON
    -- below is only the debuggee interpreter. Fall back to PYTHON for hosts
    -- without the wrapper.
    local adapter = vim.fn.exepath "debugpy-adapter"
    dap.adapters.python = adapter ~= "" and {
      type = "executable",
      command = adapter,
    } or {
      type = "executable",
      command = PYTHON,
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
