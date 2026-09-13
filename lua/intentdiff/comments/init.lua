-- The action layer: everything the keymaps call. Turns a cursor position into
-- a comment, and drives popup → store → marks.
--
-- Review sessions and source buffers resolve through a shared review
-- workspace. The painted pane remains the coordinate system for a review tab;
-- an ordinary file buffer supplies the same real file/line coordinates
-- directly.
--
-- The pure decision functions (visual_range, list_entries) are separated from
-- the Neovim plumbing so they can be tested without a review tab. Everything
-- that used to reason about WHICH SIDE a window shows is gone: the painted
-- plan's row map answers that, for every surface.
local M = {}

local marks = require("intentdiff.comments.marks")
local popup = require("intentdiff.comments.popup")
local export = require("intentdiff.comments.export")
local config = require("intentdiff.config")
local workspaces = require("intentdiff.comments.workspaces")
local source_marks = require("intentdiff.comments.source_marks")

--- The painted pane `win` displays, or nil when it shows something else.
---
--- Every surface resolves through this: the SIDE of a row comes from the plan's
--- map, never from which window the cursor is in. Window identity said nothing
--- useful even before the unification (inline puts both sides in one buffer),
--- and says nothing at all now.
--- @return table|nil pane, integer|nil row
local function pane_for_win(tabpage, win)
  local ok, bufnr = pcall(vim.api.nvim_win_get_buf, win)
  if not ok then
    return nil
  end
  local pane = require("intentdiff.view").pane_for_buf(tabpage, bufnr)
  if not pane then
    return nil
  end
  return pane, vim.api.nvim_win_get_cursor(win)[1]
end

--- `pane_for_win` for the window the cursor is actually in.
--- @return table|nil pane, integer|nil row
local function pane_at_cursor(tabpage)
  return pane_for_win(tabpage, vim.api.nvim_get_current_win())
end

--- Normalize a visual selection into (line, line_end). A single-line selection
--- has no end, so it stores as a plain line comment.
--- @return integer first, integer|nil last
function M.visual_range(a, b)
  local first, last = math.min(a, b), math.max(a, b)
  if first == last then
    return first, nil
  end
  return first, last
end

--- Human-readable label for one comment: `[TYPE] where — first text line`.
--- Shared by the list picker (`list_entries`, every comment in the review)
--- and the intent-disambiguation picker (`at_cursor`, comments within ONE
--- intent) so the two read alike.
local function label_for(c)
  local first_line = vim.split(c.text or "", "\n")[1] or ""
  local where
  if c.intent_title then
    where = "intent: " .. c.intent_title
  elseif (c.line or 0) == 0 then
    where = c.file
  elseif c.line_end then
    where = ("%s:%d-%d"):format(c.file, c.line, c.line_end)
  else
    where = ("%s:%d"):format(c.file, c.line)
  end
  return ("[%s] %s — %s"):format(tostring(c.type):upper(), where, first_line)
end

--- One selectable row per comment, for the list picker.
function M.list_entries(st)
  local out = {}
  for _, c in ipairs(st.get_all()) do
    out[#out + 1] = { comment = c, label = label_for(c) }
  end
  return out
end

--- The intent-diff session entry for a tabpage, via the plugin's own registry.
local function entry_for(tabpage)
  return require("intentdiff")._session(tabpage or vim.api.nvim_get_current_tabpage())
end

--- The comment store of the review shown in `tabpage`, or nil when that tab is
--- not a review tab, its review has been torn down, or comments are disabled
--- (in which case attach_session never ran and no store was ever created — so
--- `comments.enabled = false` stays a genuine no-op here too).
---
--- Not written as `entry and entry.comment_store or nil`: `and/or` collapses a
--- legitimately-nil middle term, and this codebase has already paid for that
--- idiom three times.
--- @return table|nil
function M.store_for(tabpage)
  local entry = entry_for(tabpage)
  if not entry then
    return nil
  end
  return entry.comment_store
end

--- Attach this review to its workspace store. Live-target reviews on one
--- branch share a store; explicit target revisions keep separate stores.
---
--- Called after init.lua assigns base_revision/target_revision, because
--- is_worktree reads exactly those two fields.
--- @return table|nil store
function M.attach_session(entry)
  local ws = workspaces.attach_session(entry)
  return ws and ws.store or nil
end

--- Detach one review surface. The workspace and its source marks remain alive.
function M.detach_session(entry)
  local ws = entry and entry.comment_workspace
  local st = entry and entry.comment_store
  local tabpage = entry and entry.sess and entry.sess.tabpage
  if tabpage then
    for _, win in ipairs(require("intentdiff.view").diff_wins(tabpage)) do
      local ok, bufnr = pcall(vim.api.nvim_win_get_buf, win)
      if ok then marks.clear_buffer(bufnr) end
    end
  end
  workspaces.detach_session(entry)
  if ws and workspaces.session_count(ws) == 0 and st then marks.clear_for(st) end
end

local function source_action(opts)
  local ctx, err = require("intentdiff.comments.context").source(opts)
  if not ctx then return nil, err end
  source_marks.ensure(ctx.bufnr, ctx.workspace, ctx.location.file)
  return ctx
end

local function refresh_workspace(ws)
  if not ws then return end
  source_marks.refresh(ws)
  workspaces.each_session(ws, function(entry)
    local tabpage = entry.sess and entry.sess.tabpage
    if tabpage then
      marks.refresh(tabpage)
      M.refresh_sidebar(tabpage)
    end
  end)
end

M.refresh_workspace = refresh_workspace

--- Refusals. Each names the fix, not just the failure: a row that shows no line
--- of any file cannot carry a comment, and a comment records ONE file.
local NOT_A_LINE =
  "nothing to comment on here — put the cursor on an added, removed or context "
  .. "line (file separators and filler rows show no line)"
local SPANS_FILES =
  "a comment records one file — select lines inside a single file's diff"
local NOT_A_PANE =
  "put the cursor in a diff pane to comment"

--- The file a row belongs to even when the row itself addresses no line.
---
--- Scans FORWARD first: the row that most often needs this is a file
--- separator, and a separator introduces the file BELOW it — a backward scan
--- would answer with the previous file, which is the wrong file to hang a
--- file-level comment on.
--- @return string|nil path
local function file_at(pane, row)
  for r = row, #pane.lines do
    local t = pane.map[r]
    if t then
      return t.file
    end
  end
  for r = row - 1, 1, -1 do
    local t = pane.map[r]
    if t then
      return t.file
    end
  end
  return nil
end

--- What the cursor is pointing at: a line in a painted pane, or an intent in
--- the sidebar.
---
--- ONE pane branch for every surface. The painted plan is a COORDINATE SYSTEM,
--- never a storage concept: a row resolves to the real (file, line, side) it
--- displays, so the record a comment made over a whole intent produces is
--- indistinguishable from one made in that file's own diff. `side` comes from
--- the map rather than from window identity — in inline layout one buffer
--- interleaves both sides, so the window could never have answered it.
---
--- A visual range resolves through the rows it actually covers, so an
--- unaddressed row inside it (a separator, a filler) is skipped rather than
--- refusing a selection that is otherwise fine — but a range covering rows of
--- TWO files refuses, because no single record can express it. Its side is the
--- side of its first addressed row.
--- @return table|nil ctx, string|nil err
function M.context(tabpage, opts)
  opts = opts or {}
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  local entry = entry_for(tabpage)
  if not entry then
    return nil, "not in a review tab"
  end
  local win = vim.api.nvim_get_current_win()

  -- Sidebar: an intent comment from a group row, a file comment from a file row.
  if entry.sidebar and entry.sidebar.winid == win then
    local meta = entry.sidebar.meta_at(vim.api.nvim_win_get_cursor(win)[1]) or {}
    local group = entry.model and entry.model.groups and entry.model.groups[meta.group_i]
    if meta.kind == "file" then
      local file = group and group.files and group.files[meta.file_i]
      if file then
        return { file = file.path, line = 0 }
      end
    end
    if group then
      return { intent_title = group.title }
    end
    return nil, "no intent under the cursor"
  end

  local pane, cursor_row = pane_for_win(tabpage, win)
  if not pane then
    return nil, NOT_A_PANE
  end

  local first_row, last_row
  if opts.visual then
    local mark_start, mark_end = vim.fn.line("'<"), vim.fn.line("'>")
    -- An unset visual mark reports line 0 (not the cursor line, not an error).
    -- Taking that at face value falls straight into visual_range and produces
    -- line = 0 — silently creating a FILE-LEVEL comment instead of a line one.
    if mark_start == 0 or mark_end == 0 then
      return nil, "no visual selection"
    end
    local a, b = M.visual_range(mark_start, mark_end)
    first_row = a
    if b then
      last_row = b
    else
      last_row = a
    end
  else
    first_row, last_row = cursor_row, cursor_row
  end

  local plan = require("intentdiff.render.plan")
  local targets = {}
  for row = first_row, last_row do
    local t = plan.target_at(pane, row)
    if t then
      targets[#targets + 1] = t
    end
  end

  if opts.file_level then
    -- A file-level comment addresses no line, so it does not need an addressed
    -- row — only a file. The separator is the most natural place to put one.
    local file
    if targets[1] then
      file = targets[1].file
    else
      file = file_at(pane, first_row)
    end
    if not file then
      return nil, NOT_A_LINE
    end
    return { file = file, line = 0 }
  end

  if #targets == 0 then
    return nil, NOT_A_LINE
  end
  local file = targets[1].file
  for _, t in ipairs(targets) do
    if t.file ~= file then
      return nil, SPANS_FILES
    end
  end
  local side = targets[1].side
  local first, last
  for _, t in ipairs(targets) do
    if t.side == side then
      if not first or t.line < first then first = t.line end
      if not last or t.line > last then last = t.line end
    end
  end
  local ctx = { file = file, side = side, line = first }
  if last > first then
    ctx.line_end = last
  end
  return ctx
end

local function notify(msg, level)
  vim.notify("intent-diff: " .. msg, level or vim.log.levels.INFO)
end

--- Every action needs the review's store; there is no global one to fall back
--- on, and inventing one would be the singleton again. A tab with no store is
--- one that is not a review tab, whose review has been torn down, or whose
--- review has not attached yet (comments are attached the moment the revisions
--- resolve, just before the first render).
local NO_STORE = "no comments available here"

local function resolved(tabpage, opts)
  local entry = entry_for(tabpage)
  if entry and (entry.comment_workspace or entry.comment_store) then
    local ws = entry.comment_workspace or {
      store = entry.comment_store,
      scope = { git_root = entry.sess and entry.sess.git_root or vim.fn.getcwd() },
    }
    if entry.comment_workspace then workspaces.touch(entry) end
    return { workspace = ws, entry = entry, surface = "review" }
  end
  local ctx, err = source_action(opts)
  if not ctx then return nil, err end
  return ctx
end

--- Add a comment at the cursor. `comment_type` nil opens the type picker.
function M.add(tabpage, comment_type, opts)
  opts = opts or {}
  if comment_type then
    local known = false
    for _, t in ipairs((config.options.comments or {}).types or {}) do
      if t.key == comment_type then known = true break end
    end
    if not known then
      local keys = {}
      for _, t in ipairs((config.options.comments or {}).types or {}) do
        keys[#keys + 1] = t.key
      end
      return notify(("unknown comment type '%s' (use %s)")
        :format(comment_type, table.concat(keys, ", ")), vim.log.levels.WARN)
    end
  end
  local action, err = resolved(tabpage, opts)
  if not action then return notify(err or NO_STORE, vim.log.levels.WARN) end
  local ctx
  if action.surface == "review" then
    ctx, err = M.context(tabpage, opts)
    if not ctx then return notify(err, vim.log.levels.WARN) end
    if ctx.side == "old" then
      ctx.base_revision = action.entry.sess and action.entry.sess.base_revision
    end
  else
    ctx = action.location
  end
  local st = action.workspace.store
  popup.open({ type = comment_type }, function(chosen, text)
    if not (chosen and text) then
      return
    end
    ctx.type = chosen
    ctx.text = text
    local added, add_err = st.add(ctx)
    if not added then
      return notify(add_err, vim.log.levels.WARN)
    end
    refresh_workspace(action.workspace)
    notify(("added %s comment"):format(chosen))
  end)
end

function M.add_file(tabpage, comment_type)
  return M.add(tabpage, comment_type, { file_level = true })
end

--- The buffer the cursor is in, or nil. The same window `M.context` read the
--- cursor line from, so a clamped lookup measures against exactly the buffer
--- the user is looking at.
--- @return integer|nil
local function current_buf()
  local ok, bufnr = pcall(vim.api.nvim_win_get_buf, vim.api.nvim_get_current_win())
  if not ok then
    return nil
  end
  return bufnr
end

--- The comment whose RENDERED box covers the cursor's ROW — the fallback for a
--- comment whose lines this render no longer shows.
---
--- `store.get_at_line` matches on the RAW stored line, while the renderer clamps
--- such a comment onto the last row of its file so it stays visible. Without
--- this, a comment stored at line 500 of a file that is now 5 lines long draws a
--- box the user can see and reports "no comment here" for every edit/delete on
--- it — visible, but unreachable. The clamp is `marks.rows_for_comment`, the very
--- function the renderer places the box with, so the two answers cannot
--- disagree.
---
--- Only DRIFTED comments are considered: an undrifted one is already found by
--- `get_at_line` on the exact coordinate the map gave, and matching it again by
--- row would let a row shared with another file's comment answer for it.
--- @return intentdiff.Comment|nil
local function drifted_at_row(st, tabpage)
  local pane, row = pane_at_cursor(tabpage)
  if not (pane and row) then
    return nil
  end
  local entry = entry_for(tabpage)
  local base = entry and entry.sess and entry.sess.base_revision
  for _, c in ipairs(st.get_all()) do
    local compatible = c.side ~= "old" or not c.base_revision or not base
      or c.base_revision == base
    if compatible and not c.intent_title and (c.line or 0) ~= 0 then
      local rows, drifted = marks.rows_for_comment(pane, c)
      if drifted then
        for _, r in ipairs(rows) do
          if r == row then
            return c
          end
        end
      end
    end
  end
  return nil
end

--- The comment under the cursor, for edit/delete. Calls `cb(comment|nil)` —
--- an intent can carry SEVERAL comments (the design spec's "a group can have
--- several; they are emitted in creation order"), and disambiguating among
--- them needs a `vim.ui.select` round-trip, so this resolves asynchronously
--- even though every other branch answers synchronously (cb is still called
--- before returning in those cases). A file-level comment never needs
--- disambiguation: `store.collides` enforces exactly one per file.
local function at_cursor(tabpage, st, cb)
  -- Resolved here, not left nil for M.context to default internally: the
  -- drifted fallback below resolves the pane from it.
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  local ctx = M.context(tabpage)
  if not ctx then
    return cb(nil)
  end
  if ctx.intent_title then
    local candidates = st.get_for_intent(ctx.intent_title)
    if #candidates == 0 then
      return cb(nil)
    end
    if #candidates == 1 then
      return cb(candidates[1])
    end
    local entries = {}
    for _, c in ipairs(candidates) do
      entries[#entries + 1] = { comment = c, label = label_for(c) }
    end
    return vim.ui.select(entries, {
      prompt = "intent-diff: which comment?",
      format_item = function(e) return e.label end,
    }, function(choice)
      cb(choice and choice.comment or nil)
    end)
  end
  if (ctx.line or 0) == 0 then
    for _, c in ipairs(st.get_for_file(ctx.file)) do
      if (c.line or 0) == 0 then
        return cb(c)
      end
    end
    return cb(nil)
  end
  local entry = entry_for(tabpage)
  local found = st.get_at_line(ctx.file, ctx.line, ctx.side,
    entry and entry.sess and entry.sess.base_revision)
  if not found then
    found = drifted_at_row(st, tabpage)
  end
  return cb(found)
end

function M.edit(tabpage)
  local action, err = resolved(tabpage)
  if not action then return notify(err or NO_STORE, vim.log.levels.WARN) end
  local st = action.workspace.store
  local function found(cb)
    if action.surface == "review" then return at_cursor(tabpage, st, cb) end
    local loc = action.location
    cb(source_marks.comment_at(action.bufnr, action.workspace, loc.file, loc.line))
  end
  found(function(comment)
    if not comment then
      return notify("no comment here", vim.log.levels.WARN)
    end
    popup.open({ type = comment.type, text = comment.text }, function(chosen, text)
      if not (chosen and text) then
        return
      end
      st.update(comment, chosen, text)
      refresh_workspace(action.workspace)
    end)
  end)
end

function M.delete(tabpage)
  local action, err = resolved(tabpage)
  if not action then return notify(err or NO_STORE, vim.log.levels.WARN) end
  local st = action.workspace.store
  local function found(cb)
    if action.surface == "review" then return at_cursor(tabpage, st, cb) end
    local loc = action.location
    cb(source_marks.comment_at(action.bufnr, action.workspace, loc.file, loc.line))
  end
  found(function(comment)
    if not comment then
      return notify("no comment here", vim.log.levels.WARN)
    end
    st.delete(comment)
    refresh_workspace(action.workspace)
    notify("deleted comment")
  end)
end

--- Is `win` one of this review's diff panes? `]n`/`[n` are installed on the
--- SIDEBAR as well (every comment key is, so the export keys are reachable from
--- either surface), and a sidebar row number is not a diff line — jumping on it
--- would move the sidebar cursor to an arbitrary row, which hovering then
--- re-renders the panes to whatever intent that row belongs to.
local function in_diff_pane(tabpage, win)
  for _, w in ipairs(require("intentdiff.view").diff_wins(tabpage)) do
    if w == win then
      return true
    end
  end
  return false
end

--- The rows of `pane` that carry a comment box, ascending and de-duplicated.
---
--- Rows, not stored line numbers: the panes hold a render plan, so `]n` walks
--- what is actually drawn. It therefore reaches every comment on screen —
--- including, in an intent view, comments in the OTHER files the render shows,
--- which the old file-scoped walk could not express at all.
local function comment_rows(st, pane, base_revision)
  local seen, rows = {}, {}
  for _, c in ipairs(st.get_all()) do
    local compatible = c.side ~= "old" or not c.base_revision or not base_revision
      or c.base_revision == base_revision
    if compatible and not c.intent_title and (c.line or 0) ~= 0 then
      for _, row in ipairs(marks.rows_for_comment(pane, c)) do
        if not seen[row] then
          seen[row] = true
          rows[#rows + 1] = row
        end
      end
    end
  end
  table.sort(rows)
  return rows
end

--- `]n` / `[n`: move to the next/previous comment box in this pane.
---
--- Refuses outside a diff pane. `]n`/`[n` are installed on the SIDEBAR as well
--- (every comment key is, so the export keys are reachable from either
--- surface), and a sidebar row is not a pane row — jumping on it moved the
--- sidebar cursor to an arbitrary row, which then re-rendered the panes to
--- whatever intent that row belongs to.
local function jump(tabpage, forward)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  local action, err = resolved(tabpage)
  if not action then return notify(err or NO_STORE, vim.log.levels.WARN) end
  if action.surface == "source" then
    local loc = action.location
    if not source_marks.jump(action.bufnr, action.workspace, loc.file, forward) then
      notify("no more comments")
    end
    return
  end
  local st = action.workspace.store
  local win = vim.api.nvim_get_current_win()
  local pane, cur = pane_for_win(tabpage, win)
  if not (in_diff_pane(tabpage, win) and pane) then
    return notify("comment navigation only works in a diff pane", vim.log.levels.WARN)
  end
  local entry = entry_for(tabpage)
  local rows = comment_rows(st, pane, entry and entry.sess and entry.sess.base_revision)
  local target
  if forward then
    for _, row in ipairs(rows) do
      if row > cur then
        target = row
        break
      end
    end
  else
    for i = #rows, 1, -1 do
      if rows[i] < cur then
        target = rows[i]
        break
      end
    end
  end
  if not target then
    return notify("no more comments")
  end
  pcall(vim.api.nvim_win_set_cursor, win, { target, 0 })
end

function M.next(tabpage)
  jump(tabpage, true)
end

function M.prev(tabpage)
  jump(tabpage, false)
end

--- Put the cursor on the row `c`'s box is drawn on, in every pane that draws it.
---
--- Which pane that is falls out of the map: an old-side comment has rows only
--- in the original pane of a side-by-side render, and in an inline render — one
--- buffer interleaving both sides — it has rows there. No side/window
--- comparison is needed, or possible.
---
--- `zv` afterwards opens just enough of the fold filter for the line — and the
--- comment box hanging off it — to be visible, instead of leaving the cursor
--- buried in a closed fold.
local function place_cursor(tabpage, c)
  local view = require("intentdiff.view")
  for _, win in ipairs(view.diff_wins(tabpage)) do
    local pane = pane_for_win(tabpage, win)
    if pane then
      local rows = marks.rows_for_comment(pane, c)
      if #rows > 0 then
        pcall(vim.api.nvim_win_set_cursor, win, { rows[1], 0 })
        pcall(vim.api.nvim_win_call, win, function()
          vim.cmd("normal! zv")
        end)
      end
    end
  end
end

--- Does the painted plan of `tabpage` render `path` at all?
local function plan_shows(tabpage, path)
  local plan = require("intentdiff.view").current_plan(tabpage)
  if not plan then
    return false
  end
  for _, f in ipairs(plan.files or {}) do
    if f.path == path then
      return true
    end
  end
  return false
end

--- Show every comment in the review; picking one jumps the cursor to it,
--- opening its file first when that file is not the one on screen.
---
--- Opening goes through `intentdiff.open_path` — the same select_file/open_file
--- route the sidebar's <CR> takes — so the file arrives folded to its intent
--- before the cursor is placed. Jumping straight to `c.line` in whatever
--- happens to be on screen would land on the wrong line of the WRONG file, so
--- when the review has no such file to open this still refuses rather than
--- guessing.
function M.list(tabpage)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  local action, err = resolved(tabpage)
  if not action then return notify(err or NO_STORE, vim.log.levels.WARN) end
  local st = action.workspace.store
  source_marks.sync(action.workspace)
  local entries = M.list_entries(st)
  if #entries == 0 then
    return notify("no comments yet")
  end
  vim.ui.select(entries, {
    prompt = "intent-diff comments",
    format_item = function(e) return e.label end,
  }, function(choice)
    if not choice then
      return
    end
    local c = choice.comment
    -- An intent comment lives on a sidebar row and a file-level comment hangs
    -- above line 1: neither addresses a line to jump to.
    if c.intent_title or (c.line or 0) == 0 then
      return
    end
    if action.surface == "source" then
      if c.side == "old" then
        return notify("old-side comments open from a review with the matching base",
          vim.log.levels.WARN)
      end
      local path = action.workspace.scope.git_root .. "/" .. c.file
      vim.cmd("edit " .. vim.fn.fnameescape(path))
      pcall(vim.api.nvim_win_set_cursor, 0, { math.max(1, c.line), 0 })
      source_marks.attach_current(vim.api.nvim_get_current_buf())
      return
    end
    -- The painted plan is the authority on what is on screen, and it answers
    -- for an intent view as readily as for a single file: if this render draws
    -- the comment's file, the cursor can go straight to it. Anything else falls
    -- through to open_path, which renders the real file first rather than
    -- jumping to a line of whatever happens to be showing.
    if plan_shows(tabpage, c.file) then
      return place_cursor(tabpage, c)
    end
    local opened = require("intentdiff").open_path(tabpage, c.file, function()
      place_cursor(tabpage, c)
    end)
    if not opened then
      notify(("comment is in %s, which this review does not show"):format(c.file),
        vim.log.levels.WARN)
    end
  end)
end

local function model_of(tabpage)
  local entry = entry_for(tabpage)
  if entry and entry.comment_workspace then
    local model, base = workspaces.model(entry.comment_workspace, entry)
    if base then
      model = vim.tbl_extend("force", {}, model, { _intentdiff_base_revision = base })
    end
    return model
  end
  if entry then return entry.model or { groups = {} } end
  local action = resolved(tabpage)
  if action then
    local model, base = workspaces.model(action.workspace)
    if base then
      model = vim.tbl_extend("force", {}, model, { _intentdiff_base_revision = base })
    end
    return model
  end
  return { groups = {} }
end

function M.export_clipboard(tabpage)
  local action, err = resolved(tabpage)
  if not action then return notify(err or NO_STORE, vim.log.levels.WARN) end
  source_marks.sync(action.workspace)
  export.to_clipboard(action.workspace.store.get_all(), model_of(tabpage))
end

--- Path last used this session, so the prompt is pre-filled with it.
local last_path = nil

function M.export_file(tabpage, path)
  local action, err = resolved(tabpage)
  if not action then return notify(err or NO_STORE, vim.log.levels.WARN) end
  local st = action.workspace.store
  source_marks.sync(action.workspace)
  if st.count() == 0 then
    return notify("no comments to export", vim.log.levels.WARN)
  end
  local root = action.workspace.scope.git_root
  local function write(chosen)
    if not chosen or chosen == "" then
      return
    end
    -- expand() resolves "~/…" (and $VAR-style env references) before the
    -- absolute/relative check below — without it, "~/review.md" is treated
    -- as a literal relative path and creates a directory named "~" under the
    -- git root instead of writing under the user's home.
    local expanded = vim.fn.expand(chosen)
    local abs = expanded:sub(1, 1) == "/" and expanded or (root .. "/" .. expanded)
    local ok, err = export.to_file(st.get_all(), model_of(tabpage), abs)
    if not ok then
      return notify(err, vim.log.levels.ERROR)
    end
    last_path = chosen
    notify(("wrote %d comment(s) to %s"):format(st.count(), abs))
  end
  if path and path ~= "" then
    return write(path)
  end
  local default = last_path or (config.options.comments or {}).export_path or ".intentdiff-review.md"
  vim.ui.input({ prompt = "Write review to: ", default = default }, write)
end

function M.clear(tabpage)
  local action, err = resolved(tabpage)
  if not action then return notify(err or NO_STORE, vim.log.levels.WARN) end
  local st = action.workspace.store
  if st.count() == 0 then
    return notify("no comments to clear")
  end
  local answer = vim.fn.confirm(
    ("Delete all %d comment(s) in this review?"):format(st.count()), "&Yes\n&No", 2)
  if answer ~= 1 then
    return
  end
  st.clear()
  refresh_workspace(action.workspace)
  notify("cleared all comments")
end

--- Copy the Markdown, then close the review tab. The review.nvim end-of-review
--- flow. Closes even with no comments — refusing to close would be worse than
--- an empty export.
function M.export_and_close(tabpage)
  tabpage = tabpage or vim.api.nvim_get_current_tabpage()
  local st = M.store_for(tabpage)
  -- No store (comments disabled, or a review that never attached) still
  -- closes: refusing to close would be worse than a missing export.
  if st and st.count() > 0 then
    M.export_clipboard(tabpage)
  else
    notify("no comments to export")
  end
  require("intentdiff").close(tabpage)
end

--- Submit the review to the service hosting it — a GitHub PR today. The flow
--- lives in comments/submit.lua; this is the name the keymap and command bind
--- to.
function M.submit(tabpage)
  local action, err = resolved(tabpage)
  if not action then return notify(err or NO_STORE, vim.log.levels.WARN) end
  require("intentdiff.comments.submit").run(tabpage, action)
end

--- Re-sign the sidebar's group rows. The row list comes from the sidebar
--- handle, which knows its own layout.
function M.refresh_sidebar(tabpage)
  local entry = entry_for(tabpage)
  if entry and entry.comment_store and entry.sidebar and entry.sidebar.comment_rows then
    marks.render_sidebar(entry.comment_store, entry.sidebar.bufnr, entry.sidebar.comment_rows())
  end
end

local SOURCE_DESCS = {
  add_comment = "intent-diff: add a source comment",
  add_note = "intent-diff: add a source note",
  add_suggestion = "intent-diff: add a source suggestion",
  add_issue = "intent-diff: add a source issue",
  add_praise = "intent-diff: add source praise",
  add_file_comment = "intent-diff: comment on the source file",
  edit_comment = "intent-diff: edit the source comment",
  delete_comment = "intent-diff: delete the source comment",
  list_comments = "intent-diff: list branch comments",
  next_comment = "intent-diff: next source comment",
  prev_comment = "intent-diff: previous source comment",
  export_clipboard = "intent-diff: copy branch comments as Markdown",
  export_file = "intent-diff: write branch comments to a file",
  clear_comments = "intent-diff: delete every branch comment",
  submit_review = "intent-diff: submit branch comments to the pull request",
  open_review = "intent-diff: open the branch review",
}

function M.install_source_keymaps(bufnr)
  if not config.comments_source_enabled() then return end
  require("intentdiff.keymaps").install(bufnr, "source", {
    add_comment = function() M.add() end,
    add_note = function() M.add(nil, "note") end,
    add_suggestion = function() M.add(nil, "suggestion") end,
    add_issue = function() M.add(nil, "issue") end,
    add_praise = function() M.add(nil, "praise") end,
    add_file_comment = function() M.add_file() end,
    edit_comment = function() M.edit() end,
    delete_comment = function() M.delete() end,
    list_comments = function() M.list() end,
    next_comment = function() M.next() end,
    prev_comment = function() M.prev() end,
    export_clipboard = function() M.export_clipboard() end,
    export_file = function() M.export_file() end,
    clear_comments = function() M.clear() end,
    submit_review = function() M.submit() end,
    open_review = function() require("intentdiff").open("") end,
  }, SOURCE_DESCS)
  local km = (config.options.keymaps or {}).source or {}
  for _, record in ipairs({
    { "add_comment", nil }, { "add_note", "note" },
    { "add_suggestion", "suggestion" }, { "add_issue", "issue" },
    { "add_praise", "praise" },
  }) do
    require("intentdiff.keymaps").each(km[record[1]], function(lhs)
      pcall(vim.keymap.set, "x", lhs, function()
        vim.cmd("normal! \27")
        local first, last = M.visual_range(vim.fn.line("'<"), vim.fn.line("'>"))
        M.add(nil, record[2], { line = first, line_end = last })
      end, { buffer = bufnr, nowait = true, desc = SOURCE_DESCS[record[1]] })
    end)
  end
end

local source_setup = false
function M.setup_source()
  if source_setup then return end
  source_setup = true
  local group = vim.api.nvim_create_augroup("IntentDiffSourceComments", { clear = true })
  vim.api.nvim_create_autocmd({ "BufEnter", "BufFilePost" }, {
    group = group,
    callback = function(args)
      if not config.comments_source_enabled() then return end
      if args.event == "BufFilePost" then workspaces.invalidate_source(args.buf) end
      local ok, ws, file = pcall(function()
        local a, b = workspaces.source_for_buffer(args.buf)
        return a, b
      end)
      if ok and ws then
        source_marks.attach(args.buf, ws, file)
        M.install_source_keymaps(args.buf)
      else
        source_marks.clear_buffer(args.buf)
      end
    end,
  })
  vim.api.nvim_create_autocmd("BufWritePost", {
    group = group,
    callback = function(args) source_marks.sync_buffer(args.buf) end,
  })
  vim.api.nvim_create_autocmd({ "BufUnload", "BufWipeout" }, {
    group = group,
    callback = function(args)
      source_marks.sync_buffer(args.buf)
      source_marks.clear_buffer(args.buf)
    end,
  })
  vim.api.nvim_create_autocmd("TabEnter", {
    group = group,
    callback = function()
      local entry = entry_for(vim.api.nvim_get_current_tabpage())
      if entry and entry.comment_workspace then workspaces.touch(entry) end
    end,
  })
end

return M
