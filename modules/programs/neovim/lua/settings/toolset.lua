-- Enable these LSP servers with native lsp/<server>.lua overrides.
-- Install binaries through programs.neovim.extraPackages in modules/programs/neovim.nix.
-- Parser/query and runtime contracts: README.md.
local M = {}
M.lsp_servers = {
  "basedpyright",
  "bashls", -- bash-language-server
  "buf_ls", -- buf
  "clangd",
  "cssls",
  "dockerls",
  "emmet_language_server",
  "gopls",
  "html",
  "jsonls",
  "lua_ls",
  "nil_ls",
  -- Edit lsp/nixd.lua for better Nix autocompletion
  "nixd",
  "ruff",
  "rust_analyzer",
  "taplo",
  "terraformls",
  "ts_ls",
  "yamlls",
  "zls",
}

-- Mason compatibility tables have no consumer in this checkout.
M.lsp_with_no_mason = {
  "nixd",
  "nil_ls",
}

if vim.fn.executable "clangd" == 1 then
  table.insert(M.lsp_with_no_mason, "clangd")
end
if vim.fn.executable "gopls" == 1 then
  table.insert(M.lsp_with_no_mason, "gopls")
end

M.lsp_mason_install = vim.tbl_filter(function(server)
  return not vim.tbl_contains(M.lsp_with_no_mason, server)
end, M.lsp_servers)

M.debug_tools = {
  "codelldb", -- c, c++, rust
  "delve", -- golang
  "python", -- technically, it's `debugpy`
  "js", -- js-debug-adapter
}

-- Consumed by lua/plugins/null-ls.lua; external commands must be installed by Nix.
M.null_ls_sources = function(null_ls)
  return {

    null_ls.builtins.code_actions.gitsigns,

    null_ls.builtins.diagnostics.yamllint,

    null_ls.builtins.diagnostics.statix,

    null_ls.builtins.diagnostics.codespell,
    null_ls.builtins.diagnostics.hadolint, -- Dockerfile
    null_ls.builtins.hover.printenv,
  }
end

return M
