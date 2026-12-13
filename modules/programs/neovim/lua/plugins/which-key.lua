-- Displays a popup with possible key bindings of the command you started typing
-- https://github.com/folke/which-key.nvim

local M = {
  "folke/which-key.nvim",
  event = "VeryLazy",
  opts = {
    -- which-key popup window style = "classic" | "modern" | "helix"
    -- classic is without borders, modern has them, and helix is aligned to the right
    preset = "modern",
    defaults = {},
    -- All keymaps, no matter how defined, are scanned for the following prefixes (groups)
    -- and if they match, they are considered to be a part of a group in the popup
    spec = {
      {
        mode = { "n", "v" },
        { "<leader><leader>", group = "frequent" },
        { "<leader>d", group = "debug" },
        { "<leader>f", group = "find & files" },
        { "<leader>r", group = "replace text" },
        { "<leader>g", group = "git" },
        { "<leader>h", group = "help, config info" },
        { "<leader>gh", group = "git hunks navigation" },
        { "<leader>l", group = "lsp (code actions)" },
        { "<leader>p", group = "tests (pytest)" },
        { "<leader>s", group = "session" },
        { "<leader>b", group = "buffers" },
        { "<leader>t", group = "terminal" },
        { "<leader>t2", group = "second terminal" },
        { "<leader>o", group = "options, ui" },
        { "<leader>x", group = "diagnostics/trouble" },
        { "<leader><tab>", group = "tabpages" },
        { "[", group = "prev" },
        { "]", group = "next" },
        { "g", group = "goto, surround, comment" },
        { "gb", group = "comment toggle blockwise" },
        { "gc", group = "comment toggle linewise" },
        { "gz", group = "surround" },
        { "z", group = "folds, centering, spelling" },
      },
    },
    icons = {
      rules = {
        { pattern = "lsp", icon = " ", color = "cyan" },
        { pattern = "save", icon = " ", color = "cyan" },
        { pattern = "undo", icon = "󰕌 ", color = "cyan" },
        { pattern = "close", icon = "󰅘 ", color = "cyan" },
        { pattern = "help", icon = "󰋗 ", color = "cyan" },
        { pattern = "replace", icon = "󰛔 ", color = "cyan" },
        { pattern = "file browser", icon = "󰙅 ", color = "cyan" },
      },
    },
    win = {
    },
  },
}

function M.config(_, opts)
  -- Operator-pending overlaps are informational, so suppress the health notice.
  local original_notify = vim.notify
  vim.notify = function(msg, ...)
    if not msg:match "checking for overlapping keymaps" then
      original_notify(msg, ...)
    end
  end

  local wk = require "which-key"
  wk.setup(opts)
  wk.add(opts.defaults)
end

return M
