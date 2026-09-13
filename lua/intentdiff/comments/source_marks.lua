-- Signs and moving anchors for comments in real editable buffers.
local M = {}

local config = require("intentdiff.config")
local highlight = require("intentdiff.highlight")

M.ns = vim.api.nvim_create_namespace("intentdiff_source_comments")

-- bufnr -> { workspace, file, marks = { [comment_id] = extmark_id } }
local attached = {}

local function type_info(key)
  for _, t in ipairs((config.options.comments or {}).types or {}) do
    if t.key == key then return t end
  end
  return { key = key, icon = "●" }
end

local function render(bufnr, ws, file)
  if not vim.api.nvim_buf_is_valid(bufnr) then
    attached[bufnr] = nil
    return
  end
  vim.api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)
  local state = { workspace = ws, file = file, marks = {} }
  attached[bufnr] = state
  if not ((config.options.comments or {}).source or {}).show_marks then return end
  local count = vim.api.nvim_buf_line_count(bufnr)
  for _, c in ipairs(ws.store.get_for_file(file, "new")) do
    if (c.line or 0) == 0 then
      local sign_hl = highlight.comment_groups(c.type)
      pcall(vim.api.nvim_buf_set_extmark, bufnr, M.ns, 0, 0, {
        sign_text = type_info(c.type).icon,
        sign_hl_group = sign_hl,
      })
    elseif not c.stale then
      local first = math.max(1, math.min(c.line, count))
      local last = math.max(first, math.min(c.line_end or first, count))
      local sign_hl, line_hl = highlight.comment_groups(c.type)
      local ok, id = pcall(vim.api.nvim_buf_set_extmark, bufnr, M.ns, first - 1, 0, {
        end_row = last,
        end_col = 0,
        invalidate = true,
        undo_restore = true,
        right_gravity = false,
        end_right_gravity = true,
        sign_text = type_info(c.type).icon,
        sign_hl_group = sign_hl,
        line_hl_group = line_hl,
      })
      if ok then
        state.marks[c.id] = id
        for line = first + 1, last do
          pcall(vim.api.nvim_buf_set_extmark, bufnr, M.ns, line - 1, 0,
            { line_hl_group = line_hl })
        end
      end
    end
  end
end

function M.attach(bufnr, ws, file)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local previous = attached[bufnr]
  if previous then
    M.sync(previous.workspace)
  end
  if previous and previous.workspace ~= ws then
    vim.api.nvim_buf_clear_namespace(bufnr, M.ns, 0, -1)
  end
  render(bufnr, ws, file)
end

function M.ensure(bufnr, ws, file)
  local state = attached[bufnr]
  if state and state.workspace == ws and state.file == file then return end
  M.attach(bufnr, ws, file)
end

function M.attach_current(bufnr)
  if not require("intentdiff.config").comments_source_enabled() then return end
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  local ws, file = require("intentdiff.comments.workspaces").source_for_buffer(bufnr)
  if ws then M.attach(bufnr, ws, file) end
end

function M.refresh(ws)
  for bufnr, state in pairs(attached) do
    if state.workspace == ws then render(bufnr, ws, state.file) end
  end
end

local function mark_position(bufnr, id)
  local pos = vim.api.nvim_buf_get_extmark_by_id(bufnr, M.ns, id, { details = true })
  if not pos or #pos == 0 then return nil end
  local details = pos[3] or {}
  if details.invalid then return { stale = true } end
  local first = pos[1] + 1
  local last = details.end_row or pos[1]
  return { line = first, line_end = last > first and last or nil, stale = false }
end

function M.sync(ws)
  local updates = {}
  for bufnr, state in pairs(attached) do
    if state.workspace == ws and vim.api.nvim_buf_is_valid(bufnr) then
      for id, mark in pairs(state.marks) do
        local pos = mark_position(bufnr, mark)
        local c = ws.store.get_by_id(id)
        if pos and c then
          updates[#updates + 1] = {
            id = id,
            line = pos.line or c.line,
            line_end = pos.line and pos.line_end or c.line_end,
            stale = pos.stale,
          }
        end
      end
    end
  end
  ws.store.update_locations(updates)
end

function M.comment_at(bufnr, ws, file, line)
  M.sync(ws)
  local found = ws.store.get_at_line(file, line, "new")
  if found then return found end
  for _, c in ipairs(ws.store.get_for_file(file, "new")) do
    if c.stale and c.line == line then return c end
  end
  -- A file comment has no source line of its own. Falling back to it lets the
  -- ordinary edit/delete actions manage the file comment from anywhere in
  -- that file while line comments still take precedence at their exact line.
  for _, c in ipairs(ws.store.get_for_file(file, "new")) do
    if (c.line or 0) == 0 then return c end
  end
  return nil
end

function M.jump(bufnr, ws, file, forward)
  M.sync(ws)
  local current = vim.api.nvim_win_get_cursor(0)[1]
  local lines, seen = {}, {}
  for _, c in ipairs(ws.store.get_for_file(file, "new")) do
    if (c.line or 0) > 0 and not seen[c.line] then
      seen[c.line] = true
      lines[#lines + 1] = c.line
    end
  end
  table.sort(lines)
  local target
  if forward then
    for _, line in ipairs(lines) do
      if line > current then target = line break end
    end
  else
    for i = #lines, 1, -1 do
      if lines[i] < current then target = lines[i] break end
    end
  end
  if target then
    vim.api.nvim_win_set_cursor(0, { target, 0 })
    return true
  end
  return false
end

function M.modified_files(ws)
  local seen, out = {}, {}
  for bufnr, state in pairs(attached) do
    if state.workspace == ws and vim.api.nvim_buf_is_valid(bufnr)
        and vim.bo[bufnr].modified and not seen[state.file] then
      seen[state.file] = true
      out[#out + 1] = state.file
    end
  end
  return out
end

function M.clear_buffer(bufnr)
  if vim.api.nvim_buf_is_valid(bufnr) then
    pcall(vim.api.nvim_buf_clear_namespace, bufnr, M.ns, 0, -1)
  end
  attached[bufnr] = nil
end

function M.clear_all()
  for bufnr in pairs(attached) do
    M.clear_buffer(bufnr)
  end
end

function M.sync_buffer(bufnr)
  local state = attached[bufnr]
  if state then M.sync(state.workspace) end
end

return M
