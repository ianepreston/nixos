local M = {

  use_icons = true,

  content = {
    active = function()
      local MiniStatusline = require "mini.statusline"

      local mode, mode_hl = MiniStatusline.section_mode { trunc_width = 120 }
      local git = MiniStatusline.section_git { trunc_width = 40 }
      local diff = MiniStatusline.section_diff { trunc_width = 75 }
      local diagnostics = MiniStatusline.section_diagnostics { trunc_width = 75 }
      local filename = MiniStatusline.section_filename { trunc_width = 140 }
      local fileinfo = MiniStatusline.section_fileinfo { trunc_width = 120 }
      local location = MiniStatusline.section_location { trunc_width = 200 }
      local search = MiniStatusline.section_searchcount { trunc_width = 75 }

      local function macro_indicator()
        local r = vim.fn.reg_recording()
        return (r ~= "" and (" REC @%s"):format(r)) or ""
      end
      local macro = macro_indicator()

      return MiniStatusline.combine_groups {
        { hl = mode_hl, strings = { mode } },
        { hl = "MiniStatuslineDevinfo", strings = { git, diff, diagnostics } },
        "%<", -- general truncate point on the left
        { hl = "MiniStatuslineFilename", strings = { filename } },

        "%=",

        { hl = mode_hl, strings = { macro } },

        { hl = "MiniStatuslineFileinfo", strings = { fileinfo } },
        { hl = mode_hl, strings = { search, location } },
      }
    end,

    inactive = function()
      local MiniStatusline = require "mini.statusline"
      local filename = MiniStatusline.section_filename { trunc_width = 140 }
      local fileinfo = MiniStatusline.section_fileinfo { trunc_width = 120 }
      return MiniStatusline.combine_groups {
        { hl = "MiniStatuslineInactive", strings = { filename } },
        "%=",
        { hl = "MiniStatuslineInactive", strings = { fileinfo } },
      }
    end,
  },
}
return M
