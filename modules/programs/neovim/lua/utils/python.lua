local M = {}
-- Prefer python3 on PATH, falling back to python.
function M.get_python()
  return (vim.fn.exepath "python3" ~= "" and vim.fn.exepath "python3") or vim.fn.exepath "python"
end
return M
