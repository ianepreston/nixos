-- none-ls exposes non-LSP tools through the null-ls Lua API.
-- https://github.com/nvimtools/none-ls.nvim

local M = {
  "nvimtools/none-ls.nvim",
  enabled = true,
  event = { "BufReadPre", "BufNewFile" },
  dependencies = {
    "nvim-lua/plenary.nvim",
  },
}

function M.config()
  local null_ls = require "null-ls"

  -- Be sure to make all programs listed here available if you have Mason disabled
  null_ls.setup {
    debug = false,
    sources = require("settings.toolset").null_ls_sources(null_ls),
  }
end

return M
