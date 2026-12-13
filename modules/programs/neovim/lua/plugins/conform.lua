return {
  "stevearc/conform.nvim",
  event = { "BufWritePre" },
  cmd = { "ConformInfo" },
  ---@module "conform"
  opts = {
    formatters_by_ft = {
      lua = { "stylua" },
      python = { "ruff_fix", "ruff_format" },
      nix = { "nixfmt" },
      yaml = { "yamlfmt" },
      tf = { "tfmt" },
      terraform = { "tfmt" },
      tfvars = { "tfmt" },
      javascript = { "prettierd" },
      sh = { "shfmt" },
      bash = { "shfmt" },
      markdown = { "prettier" },
    },
    default_format_opts = {
      lsp_format = "fallback",
    },
    format_on_save = { timeout_ms = 1000 },
    formatters = {
      prettier = {
        prepend_args = {
          "--prose-wrap",
          "always",
          "--print-width",
          "80",
        },
      },

      shfmt = {
        -- Keep in lockstep with the shfmt pre-commit hook
        -- (modules/flake/git-hooks.nix): 2-space indent, indented case
        -- bodies (-ci). Without -ci the editor would de-indent case bodies
        -- that the `task check` gate then rejects.
        prepend_args = { "-i", "2", "-ci" },
      },
      tfmt = {
        command = "tofu",
        args = { "fmt", "-" },
        stdin = true,
      },
    },
  },
  init = function()
    vim.o.formatexpr = "v:lua.require'conform'.formatexpr()"
  end,
}
