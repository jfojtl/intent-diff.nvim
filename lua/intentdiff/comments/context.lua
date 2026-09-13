-- Resolve ordinary source buffers into the same repository coordinates used
-- by painted diff panes. Review-pane context remains in comments/init.lua
-- during the action-layer migration; this module is the source-side seam.
local M = {}

function M.source(opts)
  opts = opts or {}
  if not require("intentdiff.config").comments_source_enabled() then
    return nil, "source comments are disabled"
  end
  local bufnr = opts.bufnr or vim.api.nvim_get_current_buf()
  local ws, path, err = require("intentdiff.comments.workspaces").source_for_buffer(bufnr)
  if not ws then return nil, err end
  local first = opts.line or vim.api.nvim_win_get_cursor(0)[1]
  local last = opts.line_end
  if last then
    first, last = math.min(first, last), math.max(first, last)
    if first == last then last = nil end
  end
  return {
    workspace = ws,
    surface = "source",
    bufnr = bufnr,
    location = {
      file = path,
      side = "new",
      line = opts.file_level and 0 or first,
      line_end = opts.file_level and nil or last,
    },
  }
end

return M
