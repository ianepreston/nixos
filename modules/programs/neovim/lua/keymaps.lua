local function map(mode, lhs, rhs, opts)
  opts = vim.tbl_extend("keep", opts or {}, {
    silent = true,
  })
  vim.keymap.set(mode, lhs, rhs, opts)
end

-- Remap space as leader key
map("", "<Space>", "<Nop>", { desc = "Leader key" })
vim.g.mapleader = " "

map({ "n", "x" }, "gy", '"+y', { desc = "Yank to system clipboard" })
map("n", "gY", '"+Y', { desc = "Yank line to system clipboard" })

-- smart-splits plugin
-- Resizing splits
-- Keymaps accept ranges: `5<leader>rh` will grow left by 5 times the default amount
map("n", "<leader>rh", function()
  require("smart-splits").resize_left()
end, { desc = "Grow split left" })
map("n", "<leader>rj", function()
  require("smart-splits").resize_down()
end, { desc = "Grow split down" })
map("n", "<leader>rk", function()
  require("smart-splits").resize_up()
end, { desc = "Grow split up" })
map("n", "<leader>rl", function()
  require("smart-splits").resize_right()
end, { desc = "Grow split right" })

-- Moving between splits
map("n", "<C-h>", function()
  require("smart-splits").move_cursor_left()
end, { desc = "Switch to the left split" })
map("n", "<C-j>", function()
  require("smart-splits").move_cursor_down()
end, { desc = "Switch to the split below" })
map("n", "<C-k>", function()
  require("smart-splits").move_cursor_up()
end, { desc = "Switch to the split above" })
map("n", "<C-l>", function()
  require("smart-splits").move_cursor_right()
end, { desc = "Switch to the right split" })

-- Note that Ctl+w followed by s or v is the built-in way to do splits, which is just proxied here
map("n", "<leader>-", "<C-W>s", { desc = "Split window below" })
map("n", "<leader>|", "<C-W>v", { desc = "Split window right" })

-- Tab navigation
-- Try using `gt` and `gT` to go to the next/prev tab
-- To go to the tab #N, use `Ngt`. First tab is `1gt`, the second one is `2gt`, etc
map("n", "]<tab>", "<cmd>tabnext<cr>", { desc = "Next tab" })
map("n", "[<tab>", "<cmd>tabprev<cr>", { desc = "Previous tab" })
map("n", "<leader><tab>n", "<cmd>tabnew<cr>", { desc = "New Tab" })
map("n", "<leader><tab>q", "<cmd>tabclose<cr>", { desc = "Close Tab" })

-- Buffer navigation
-- Ise Ctrl+6 and Ctrl+^ for switching alternate buffers (usually it's just last buffer)
map("n", "]b", "<cmd>bnext<cr>", { desc = "Next buffer" })
map("n", "[b", "<cmd>bprev<cr>", { desc = "Previous buffer" })
map("n", "<leader>bn", "<cmd>bnext<cr>", { desc = "Next buffer" })
map("n", "<leader>bp", "<cmd>bprev<cr>", { desc = "Previous buffer" })

map("n", "<leader>,", "<cmd>Telescope buffers<cr>", { desc = "Search buffers (Telescope)" })

-- Close buffer (preserve window layout)
map("n", "<leader>q", function()
  require("snacks").bufdelete.delete()
end, { desc = "Close buffer" })

-- Close buffer (force)
map("n", "<leader>Q", function()
  require("snacks").bufdelete.delete { force = true }
end, { desc = "Close buffer (force)" })

-- Moving buffers between windows (buffer shown in the current window is swapped with the buffer in an adjacent window)
map("n", "<leader>bh", function()
  require("smart-splits").swap_buf_left()
end, { desc = "Swap buffer with left window" })
map("n", "<leader>bj", function()
  require("smart-splits").swap_buf_down()
end, { desc = "Swap buffer with window below" })
map("n", "<leader>bk", function()
  require("smart-splits").swap_buf_up()
end, { desc = "Swap buffer with window above" })
map("n", "<leader>bl", function()
  require("smart-splits").swap_buf_right()
end, { desc = "Swap buffer with right window" })

-- Clear highlights
map("n", "<esc>", "<cmd>noh<cr><esc>", { desc = "Clear highlights and Escape" })

-- Pasting and Deleting without changing the register
map("x", "<leader>p", '"_dP', { desc = "Paste over w/o changing register" })
map("x", "<leader>D", "_d", { desc = "Delete without changing unnamed register" })

map("n", "<leader>w", "<cmd>w<cr>", { desc = "Save file (:w)" })
-- SudaWrite
map("n", "<leader>W", "<cmd>SudaWrite<cr>", { desc = "Save file with Sudo" })

-- Options, UI, Toggles
map("n", "<leader>ow", "<cmd>set wrap!<cr>", { desc = "Toggle word wrapping" })
map("n", "<leader>ot", "<cmd>set expandtab!<cr>", { desc = "Toggle spaces/tab in Insert mode" }) -- codespell:ignore ot
map("n", "<leader>oc", "<cmd>set list!<cr>", { desc = "Toggle hidden character visibility" })
map("n", "<leader>oh", function()
  vim.lsp.inlay_hint.enable(not vim.lsp.inlay_hint.is_enabled())
end, { desc = "Toggle Inlay Hints" })

map("n", "<leader>oo", "<cmd>options<cr>", { desc = "Interactive vim_options explorer" })

-- Add undo break-points (so that `u` will undo up to comma, semicolon, and fullstop
-- <c-g>u = close undo sequence, start new change
map("i", ",", ",<c-g>u")
map("i", ".", ".<c-g>u")
map("i", ";", ";<c-g>u")

-- Visual (remember, it `x`, not `v`) --
-- Stay in indent mode (by default, < and > in Virtual mode result in switch to the Normal mode)
map("x", "<", "<gv", { desc = "Decrease indent and reselect the text" })
map("x", ">", ">gv", { desc = "Increase indent and reselect the text" })

-- (Mainly) Plugins --

-- Telescope
map("n", "<leader>ff", "<cmd>Telescope find_files<cr>", { desc = "Find files by path" })
map("n", "<leader>fr", "<cmd>Telescope oldfiles<cr>", { desc = "Find recently opened files" })
map("n", "<leader>fg", "<cmd>Telescope live_grep<cr>", { desc = "Search text in files (grep)" })
map("n", "<leader>fb", "<cmd>Telescope current_buffer_fuzzy_find <cr>", { desc = "Search in current buffer" })

map("n", "<leader>fR", function()
  require("telescope.builtin").lsp_references()
end, { desc = "Find References Telescope" })
map("n", "<leader>fm", "<cmd>Telescope marks<cr>", { desc = "Find marks" })
map("n", "<leader>fj", "<cmd>Telescope jumplist<cr>", { desc = "Search jumplist" })
map("n", "<leader>fc", "<cmd>Telescope command_history<cr>", { desc = "Search command history" })

-- Todo comments (keywords like TODO, HACK, WARN, WARNING, FIX, FIXME, BUG, NOTE, INFO, TEST, PERF)
map("n", "<leader>ft", "<cmd>TodoTelescope<cr>", { desc = "Find TODO/FIX/etc comments" })

map("n", "<leader>u", "<cmd>Telescope undo<cr>", { desc = "Undo history" })

-- Spectre (find & replace)
map("n", "<leader>rf", function()
  require("spectre").open()
end, { desc = "Replace in files (Spectre)" })
map("n", "<leader>rb", function()
  require("spectre").open_file_search { select_word = true }
end, { desc = "Replace in the buffer (Spectre)" })

-- Lsp
map({ "n", "x" }, "<leader>lf", function()
  vim.lsp.buf.format { async = true }
end, { desc = "Format code (LSP)" })
map("n", "gD", function()
  vim.lsp.buf.declaration()
end, { desc = "Go to declaration (LSP)" })
map("n", "gd", function()
  vim.lsp.buf.definition()
end, { desc = "Go to definition (LSP)" })
map("n", "gI", function()
  vim.lsp.buf.implementation()
end, { desc = "Go to implementation (LSP)" })
map("n", "gr", function()
  vim.lsp.buf.references()
end, { desc = "Go to references (LSP)" })
map("n", "gl", function()
  vim.diagnostic.open_float()
end, { desc = "Open diagnostics window (LSP)" })
map("n", "<leader>li", "<cmd>LspInfo<cr>", { desc = "LSP Information" })
map({ "n", "x" }, "<leader>la", function()
  vim.lsp.buf.code_action()
end, { desc = "Code actions (LSP)" })
map("n", "<leader>ln", function()
  vim.diagnostic.jump {
    count = 1, -- positive moves forward
    float = true, -- show the diagnostic in a floating window
    buf = 0, -- optional: current buffer; omit to use the current buffer implicitly
    wrap = true, -- optional: wrap around file
  }
end, { desc = "Diagnostics: next (with float)" })

-- Previous diagnostic (backward)
map("n", "<leader>lp", function()
  vim.diagnostic.jump {
    count = -1, -- negative moves backward
    float = true,
    buf = 0, -- optional: current buffer; omit to use the current buffer implicitly
    wrap = true, -- optional: wrap around file
  }
end, { desc = "Diagnostics: previous (with float)" })

map("n", "<leader>lr", function()
  vim.lsp.buf.rename()
end, { desc = "Rename (LSP)" })
map("n", "<leader>ls", function()
  vim.lsp.buf.signature_help { border = "rounded" }
end, { desc = "Signature help (LSP)" })
map("n", "<leader>lq", function()
  vim.diagnostic.setloclist()
end, { desc = "Diagnostics loclist (LSP)" })

-- Help and config info
map("n", "<leader>hn", "<cmd>Telescope help_tags<cr>", { desc = "Find NeoVim help pages" })
map("n", "<leader>ho", "<cmd>Telescope vim_options<cr>", { desc = "Find config options" })
map("n", "<leader>hm", "<cmd>Telescope man_pages<cr>", { desc = "Find man pages" })

map("n", "<leader>ha", "<cmd>Telescope autocommands<cr>", { desc = "Find autocommands" })
map("n", "<leader>hc", "<cmd>Telescope commands<cr>", { desc = "Find NeoVim commands" })
map("n", "<leader>hk", "<cmd>Telescope keymaps<cR>", { desc = "Find keymaps" })

-- Overriding `K` to support man and help docs, lsp hover, and popup cargo documentation
local function show_documentation()
  local filetype = vim.bo.filetype
  if vim.tbl_contains({ "vim", "help" }, filetype) then
    vim.cmd("h " .. vim.fn.expand "<cword>")
  elseif vim.tbl_contains({ "man" }, filetype) then
    vim.cmd("Man " .. vim.fn.expand "<cword>")
  elseif vim.fn.expand "%:t" == "Cargo.toml" and require("crates").popup_available() then
    require("crates").show_popup()
  else
    vim.lsp.buf.hover { border = "rounded" }
  end
end

map("n", "K", show_documentation, { desc = "Show man/vim/help/crates docs", silent = true })

-- Trouble.nvim, diagnostics, quickfix/loclist, lsp_references, TODO comments
map("n", "<leader>xx", "<cmd>Trouble diagnostics toggle<cr>", { desc = "Workspace diagnostics (Trouble)" })
map("n", "<leader>xb", "<cmd>Trouble diagnostics toggle filter.buf=0<cr>", { desc = "Buffer diagnostics (Trouble)" })
map(
  "n",
  "<leader>xr",
  "<cmd>Trouble lsp toggle focus=false win.position=right<cr>",
  { desc = "LSP Definitions / references (Trouble)" }
)
map("n", "<leader>xs", "<cmd>Trouble symbols toggle focus=false<cr>", { desc = "Symbols (Trouble)" })
map("n", "<leader>xl", "<cmd>Trouble loclist toggle<cr>", { desc = "Location list (Trouble)" })
map("n", "<leader>xq", "<cmd>Trouble qflist toggle<cr>", { desc = "Quickfix list (Trouble)" })
map("n", "gR", function()
  require("trouble").toggle "lsp_references"
end, { desc = "LSP references (Trouble)" })
map("n", "]q", function()
  require("trouble").next { skip_groups = true, jump = true }
end, { desc = "Next trouble/quickfix item" })
map("n", "[q", function()
  require("trouble").prev { skip_groups = true, jump = true }
end, { desc = "Previous trouble/quickfix item" })

-- todo-comments.nvim (Trouble.nvim integration)
map("n", "<leader>xt", "<cmd>Trouble todo toggle<cr>", { desc = "List TODO/FIX/etc (Trouble)" })
map("n", "]t", function()
  require("todo-comments").jump_next()
end, { desc = "Next todo comment" })
map("n", "[t", function()
  require("todo-comments").jump_prev()
end, { desc = "Previous todo comment" })

map("n", "<leader>ti", function()
  require("snacks").terminal.toggle("ipython", { start_insert = true })
end, { desc = "Toggle iPython terminal" })
map("n", "<leader>tf", function()
  require("snacks").terminal.toggle(vim.o.shell, {
    start_insert = true,
    win = { -- optional visual tweaks; float is chosen because we passed cmd
      style = "terminal", -- style used by Snacks; default is fine
    },
  })
end, { desc = "Toggle floating terminal" })
map("n", "<leader>tt", function()
  vim.cmd.tabnew()
  require("snacks").terminal.open(nil, {
    start_insert = true,
    win = { split = "below", position = "bottom", height = 0.4 },
  })
end, { desc = "Toggle terminal tab" })
map("n", "<leader>th", function()
  require("snacks").terminal.toggle(nil, {
    start_insert = true,
    -- no cmd -> split; configure it to open below
    win = { split = "below", position = "bottom", height = 0.4 },
  })
end, { desc = "Toggle horizontal terminal" })
map("n", "<leader>tv", function()
  require("snacks").terminal.toggle(nil, {
    start_insert = true,
    win = { split = "right", position = "right", width = 50 },
  })
end, { desc = "Toggle vertical terminal" })

map("n", "<leader>sl", function()
  require("mini.sessions").read(nil)
end, { desc = "Load local or latest global session" })
map("n", "<leader>sp", function()
  require("mini.sessions").select "read"
end, { desc = "Pick & load a session" })
map("n", "<leader>sw", function()
  local M = require "mini.sessions"
  M.write(M.config.file)
end, { desc = "Write a local session" })
map("n", "<leader>sW", function()
  require("mini.sessions").select "write"
end, { desc = "Select & write a session" })
map("n", "<leader>sd", function()
  require("mini.sessions").delete(nil)
end, { desc = "Delete current session" })
map("n", "<leader>sD", function()
  require("mini.sessions").select "delete"
end, { desc = "Select & delete a session" })

-- Git
map("n", "<leader>gg", function()
  require("snacks").lazygit.open()
end, { desc = "Toggle LazyGit" })
map("n", "<leader>gs", "<cmd>Telescope git_status<cr>", { desc = "Search through git status" })
map("n", "<leader>gb", "<cmd>Telescope git_branches<cr>", { desc = "Git branches (checkout on <cr>)" })
map("n", "<leader>gc", "<cmd>Telescope git_commits<cr>", { desc = "Git commits (checkout on <cr>)" })
map("n", "<leader>gC", "<cmd>Telescope git_bcommits<cr>", { desc = "Git commits for the buffer (c/o on <cr>)" })

-- Feed a real Escape before invoking the toggle on the saved Visual range.
local esc = vim.api.nvim_replace_termcodes("<ESC>", true, false, true)
map("x", "<leader>/", function()
  -- See https://github.com/neovim/neovim/issues/17735 and https://github.com/neovim/neovim/issues/13781
  vim.api.nvim_feedkeys(esc, "nx", false)
  require("Comment.api").toggle.linewise(vim.fn.visualmode())
end, { desc = "Toggle comment" })
