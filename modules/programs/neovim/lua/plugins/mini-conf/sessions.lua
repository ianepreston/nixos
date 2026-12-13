local M = {
  autoread = false,

  autowrite = true,

  directory = vim.fn.stdpath "data" .. "/sessions/",

  -- tmux-resurrect expects this filename.
  file = "Session.vim",

  force = { read = false, write = true, delete = false },

  hooks = {
    pre = { read = nil, write = nil, delete = nil },
    post = { read = nil, write = nil, delete = nil },
  },

  verbose = { read = false, write = true, delete = true },
}
return M
