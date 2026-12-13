local g = vim.g
local opt = vim.opt

g.mason_enabled = false

-- Pre-installed themes and their styles/variants:
--   catppuccin: latte, frappe, macchiato, mocha
--   monokai-pro: classic, octagon, pro, machine, ristretto, spectrum
--   tokyonight: storm, moon, night, day
--   gruvbox: hard, soft, "" (empty line for default contrast)
--   onedark: dark, darker, cool, deep, warm, warmer, light
g.eden_transparent = true
g.eden_theme = "catppuccin"
g.eden_theme_variant = "latte"

g.eden_header = "small"

g.mapleader = " "
g.clipboard = "osc52" --allow copy in ssh and wsl

opt.guifont = "monospace:h12" -- font used in Neovim GUI apps like Neovide

opt.background = "light"
-- Hide '~' shown on every line after EOF by replacing it with ' ', improve fold characters
---@diagnostic disable-next-line: assign-type-mismatch

opt.fillchars = "eob: ,fold: ,foldopen:,foldsep: ,foldclose:"
opt.foldcolumn = "auto"
opt.foldmethod = "expr"
opt.foldexpr = "v:lua.vim.treesitter.foldexpr()"
opt.foldlevel = 99 -- Start with all folds open.
opt.backup = false
opt.clipboard = "" -- Don't use the system clipboard as the default register
opt.cmdheight = 0 -- Use the status line for commands.
opt.completeopt = { "menuone", "noselect" }
opt.conceallevel = 0 -- so that `` is visible in markdown files
opt.fileencoding = "utf-8"
opt.hlsearch = true
opt.ignorecase = true
opt.mouse = "a"
opt.pumheight = 10
opt.showmode = false
opt.showtabline = 0
opt.smartcase = true
opt.smartindent = true
opt.winborder = "rounded"
opt.splitbelow = true
opt.splitright = true
opt.swapfile = false
opt.termguicolors = true
opt.timeout = true
opt.timeoutlen = 300 -- time to wait for a mapped sequence to complete (in milliseconds)
opt.undofile = true
opt.updatetime = 300 -- faster completion (4000ms default)
opt.writebackup = false
opt.expandtab = true
opt.shiftwidth = 2
opt.tabstop = 2
opt.cursorline = true
opt.number = true
opt.relativenumber = true
opt.laststatus = 3 -- only the last window will always have a status line
opt.showcmd = true
opt.ruler = false
opt.numberwidth = 4
opt.signcolumn = "yes" -- always show the sign column, otherwise it would shift the text each time
opt.wrap = false
opt.scrolloff = 8
opt.sidescrolloff = 8
opt.shortmess:append "c" -- hide all the completion messages, e.g. "-- XXX completion (YYY)", "match 1 of 2", "The only match", "Pattern not found"
opt.whichwrap:append "<,>,[,],h,l" -- keys allowed to move to the previous/next line when the beginning/end of line is reached
opt.iskeyword:append "-" -- treats words with `-` as single words
opt.formatoptions:remove { "c", "r", "o" } -- Do not continue comments automatically.
opt.sessionoptions = "blank,buffers,curdir,folds,help,tabpages,winsize,winpos,terminal,localoptions"
vim.lsp.log.set_level "off"

--- Get quarto to work as markdown
vim.filetype.add {
  extension = { qmd = "markdown" },
}
vim.filetype.add {
  extension = { tf = "terraform" },
}
