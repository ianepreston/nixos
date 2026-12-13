local keymap = require "plugins.mini-conf.keymap"
local M = {
  mappings = {
    left = keymap.left,
    right = keymap.right,
    down = keymap.down,
    up = keymap.up,

    line_left = keymap.left,
    line_right = keymap.right,
    line_down = keymap.down,
    line_up = keymap.up,
  },

  options = {
    reindent_linewise = true,
  },
}
return M
