-- Clone lazy.nvim if not found in system
local lazypath = vim.fn.stdpath "data" .. "/lazy/lazy.nvim"
if not vim.loop.fs_stat(lazypath) then
  vim.fn.system {
    "git",
    "clone",
    "--filter=blob:none",
    "https://github.com/folke/lazy.nvim.git",
    "--branch=stable",
    lazypath,
  }
end
vim.opt.rtp:prepend(lazypath)

local opts = {
  install = {
    missing = true,
    -- try to load one of these colorschemes when starting an installation during startup
    colorscheme = { require("colorschemes.gruvbox").name },
  },
  defaults = {
    lazy = true,
  },
  change_detection = {
    enabled = true,
    notify = true,
  },
  checker = {
    enabled = true,
    concurrency = nil, ---@type number?
    notify = true,
    frequency = 3600, -- check for updates every hour
    check_pinned = false,
  },
  debug = false,
  performance = {
    cache = {
      enabled = true,
    },
    reset_packpath = true,
    rtp = {
      -- Keep the nixpkgs-vendored tree-sitter parsers + queries on the
      -- runtimepath. lazy resets the rtp (`reset = true`), so this explicit
      -- entry is what keeps `parser/` and `queries/` discoverable. Placed by
      -- home-manager (see modules/programs/neovim.nix).
      paths = {
        vim.fn.stdpath "data" .. "/site/pack/nix-ts/start/nvim-treesitter-vendored",
      },
      disabled_plugins = {
        -- Keep netrw available for scp:// editing over SSH.
        "gzip",
        "tarPlugin",
        "zipPlugin",
        "tohtml",
      },
    },
  },
}

-- all *.lua files within each directory specified here are considered plugin files
-- Note: if you want to include plugins/subfolder/*.lua files, add { import = "plugins/subfolder" }
local import_dirs = {
  { import = "colorschemes" },
  { import = "plugins" },
}

require("lazy").setup(import_dirs, opts)
