-- Enable settings.toolset servers with native lsp/<server>.lua overrides.
local M = {
  "neovim/nvim-lspconfig",
  enabled = true,
  event = { "BufReadPre", "BufNewFile" },
  dependencies = {
    "hrsh7th/cmp-nvim-lsp",
    "b0o/schemastore.nvim",
  },
  opts = {
    inlay_hints = { enabled = true }, -- we'll wire this via LspAttach below
  },
}

function M.config(_, opts)
  vim.lsp.config("*", {
    capabilities = require("cmp_nvim_lsp").default_capabilities(), -- snippet & cmp support
  })

  local servers = {}
  for _, s in ipairs(require("settings.toolset").lsp_servers) do
    local name = vim.split(s, "@")[1] -- strip optional version suffix
    table.insert(servers, name)
  end
  vim.lsp.enable(servers)

  local signs = {
    { name = "DiagnosticSignError", text = "" },
    { name = "DiagnosticSignWarn", text = "" },
    { name = "DiagnosticSignHint", text = "" },
    { name = "DiagnosticSignInfo", text = "" },
  }
  for _, sign in ipairs(signs) do
    vim.fn.sign_define(sign.name, { texthl = sign.name, text = sign.text, numhl = "" })
  end

  vim.diagnostic.config {
    virtual_text = true, -- consider turning off if you prefer floating only
    signs = { active = signs },
    update_in_insert = false, -- reduces redraw/CPU while typing
    underline = true,
    severity_sort = true,
    float = {
      focusable = false,
      style = "minimal",
      border = "rounded",
      source = "if_many",
      header = "",
      prefix = "",
      suffix = "",
    },
  }

  if opts.inlay_hints and opts.inlay_hints.enabled then
    vim.api.nvim_create_autocmd("LspAttach", {
      group = vim.api.nvim_create_augroup("UserInlayHints", { clear = true }),
      callback = function(ev)
        local client = vim.lsp.get_client_by_id(ev.data.client_id)
        if client and client.server_capabilities.inlayHintProvider then
          vim.lsp.inlay_hint.enable(true, { bufnr = ev.buf })
        end
      end,
    })
  end
end

return M
