# Neovim configuration

Home Manager wiring lives in [../neovim.nix](../neovim.nix). It installs Neovim,
language tools and parser artifacts, links `~/.config/nvim` to this editable
checkout, and runs `Lazy! restore` during activation. Keep the checkout at
`~/src/nixos` for that link to resolve.

Lua edits take effect on the next Neovim start without a rebuild. Changes to
Nix packages or vendored parser languages require a rebuild through the repo's
normal host workflow.

## Where to extend it

| Concern | File |
| --- | --- |
| Editor options and theme selection | [lua/options.lua](lua/options.lua) |
| Shared mappings | [lua/keymaps.lua](lua/keymaps.lua) |
| Plugin declarations and setup | [lua/plugins/](lua/plugins/) |
| Plugin loading and runtimepath | [lua/plugin-loader.lua](lua/plugin-loader.lua) |
| Dashboard | [lua/plugins/snacks.lua](lua/plugins/snacks.lua) |
| Enabled LSP servers and none-ls sources | [lua/settings/toolset.lua](lua/settings/toolset.lua) |
| Per-server LSP overrides | [lsp/](lsp/) |
| Filetype events | [lua/autocommands.lua](lua/autocommands.lua) |
| Highlighting and incremental selection | [lua/treesitter.lua](lua/treesitter.lua) |

Plugin declarations are imported by lazy.nvim from `lua/plugins/` and
`lua/colorschemes/`. Put nested helper modules behind an explicit `require`;
they are not separate top-level plugin declarations. Use `:Lazy` to inspect
plugin state and `:checkhealth` for diagnostics. Mappings also live in plugin
specs; their `desc` fields and which-key provide the current inventory.

## Language tools

Add executable dependencies to `programs.neovim.extraPackages` in
[../neovim.nix](../neovim.nix), then add the corresponding LSP name to
`lsp_servers` in [toolset.lua](lua/settings/toolset.lua). Neovim merges
[lsp/<server>.lua](lsp/) overrides with nvim-lspconfig defaults through its
native `vim.lsp.config` API.

Formatting is configured in [conform.lua](lua/plugins/conform.lua); none-ls
sources come from `toolset.lua`. Keep editor shfmt arguments aligned with
`modules/flake/git-hooks.nix` so saving a file does not fight the lint gate.
The Mason compatibility tables in `toolset.lua` have no consumer here; adding
a tool to them does not install it.

DAP and neotest resolve `python3`, falling back to `python`, from PATH via
[lua/utils/python.lua](lua/utils/python.lua). Make the intended interpreter
available before starting Neovim; the helper does not discover `.venv` itself.

## Tree-sitter

`tsLangs` in [../neovim.nix](../neovim.nix) supplies parsers and queries beyond
those bundled with Neovim. Parser, query and textobject sources follow the
same nixpkgs pin. Avoid duplicating Neovim's core languages because parser ABI
skew can break highlighting.

The artifacts live in `site/pack/nix-ts/start/nvim-treesitter-vendored`.
Keep that directory in lazy.nvim's `performance.rtp.paths`: lazy resets the
runtimepath during startup. [lua/treesitter.lua](lua/treesitter.lua) activates
highlighting through Neovim's native API and registers filetype/parser aliases.
Extend those aliases with `tsLangs` when the names differ, such as `sh`/`bash`
and `terraform`/`hcl`. Parsers are supplied by Nix and do not compile at startup.

## Upstream references

This configuration is derived from [EdenVim](https://github.com/LitRidl/edenvim).
Other design references include [nvim-basic-ide](https://github.com/LunarVim/nvim-basic-ide),
[LazyVim](https://github.com/LazyVim/LazyVim) and [NvChad](https://github.com/NvChad/NvChad).
