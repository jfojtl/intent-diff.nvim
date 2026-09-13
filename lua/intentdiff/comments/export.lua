-- Markdown generation: the plugin's contract with whatever agent reads the
-- review. Pure — comments plus a model in, a string out — so it is tested
-- exhaustively without a running review tab.
--
-- Intent membership is computed HERE, never stored, which is what makes
-- re-classification free: the same comments re-file themselves under whatever
-- groups exist now.
local M = {}

local HEADER = "I reviewed your code and have the following comments. Please address them."
local TYPE_LEGEND = "Comment types: ISSUE (problems to fix), SUGGESTION (improvements),\n"
  .. "NOTE (observations), PRAISE (positive feedback)"
local OLD_SIDE_LEGEND = "Lines prefixed with ~ refer to the old (left) side of the diff."
local UNMATCHED = "Unmatched comments"

--- Does `hunk` cover `line` on `side`? Ranges are END-EXCLUSIVE — see
--- hunks.lua's range(): { start_line = s, end_line = s + len }.
local function hunk_covers(hunk, line, side)
  local r = hunk.modified
  if side == "old" then
    r = hunk.original
  end
  if not r then
    return false
  end
  return line >= r.start_line and line < r.end_line
end

--- Index of the group a comment belongs to, or nil.
---
--- A line comment resolves through the hunk containing its line; a file-level
--- comment resolves by file (it has no line to place); an intent comment
--- resolves by title, so a group renamed by re-classification surfaces as
--- unattached rather than being silently misfiled onto whatever group now
--- occupies that position.
local function group_index(comment, model)
  local groups = (model and model.groups) or {}
  if comment.stale then
    return nil
  end
  if comment.side == "old" and comment.base_revision
      and model and model._intentdiff_base_revision
      and comment.base_revision ~= model._intentdiff_base_revision then
    return nil
  end
  if comment.intent_title then
    for gi, g in ipairs(groups) do
      if g.title == comment.intent_title then
        return gi
      end
    end
    return nil
  end
  local side = comment.side or "new"
  for gi, g in ipairs(groups) do
    if (comment.line or 0) == 0 then
      for _, f in ipairs(g.files or {}) do
        if f.path == comment.file then
          return gi
        end
      end
    else
      for _, h in ipairs(g.hunks or {}) do
        if h.file == comment.file and hunk_covers(h, comment.line, side) then
          return gi
        end
      end
    end
  end
  return nil
end

--- `src/a.ts:12`, `src/a.ts:12-18`, `src/a.ts:~12`, `src/a.ts:~12-~18`, or a
--- bare path for a file-level comment.
---
--- Exported because the forge payload builder writes the same coordinates into
--- the PR review body's index, and two spellings of "where is this comment"
--- would drift.
function M.location(c)
  if (c.line or 0) == 0 then
    return c.file
  end
  local mark = (c.side == "old") and "~" or ""
  local suffix = c.stale and " (stale)" or ""
  if c.side == "old" and c.base_revision then
    suffix = suffix .. " @" .. tostring(c.base_revision):sub(1, 8)
  end
  if c.line_end and c.line_end ~= c.line then
    return ("%s:%s%d-%s%d%s"):format(c.file, mark, c.line, mark, c.line_end, suffix)
  end
  return ("%s:%s%d%s"):format(c.file, mark, c.line, suffix)
end

local location = M.location

--- Sort key within a group: file path, then line, with the file-level comment
--- for a file ahead of its line comments, then side as a final tiebreak so an
--- old-side and new-side comment on the same line always order the same way
--- (table.sort is not stable, so without this the output could vary between
--- exports of the same store).
local function before(a, b)
  if a.file ~= b.file then
    return (a.file or "") < (b.file or "")
  end
  if (a.line or 0) ~= (b.line or 0) then
    return (a.line or 0) < (b.line or 0)
  end
  return (a.side or "new") < (b.side or "new")
end

local function entry_lines(index, c, out)
  out[#out + 1] = ("%d. **[%s]** `%s`"):format(index, tostring(c.type):upper(), location(c))
  -- Text on its own indented lines, not after a " - " separator: a comment
  -- containing newlines would otherwise corrupt the numbered list.
  for _, line in ipairs(vim.split(c.text or "", "\n")) do
    out[#out + 1] = "   " .. line
  end
  out[#out + 1] = ""
end

--- Split `comments` into per-intent buckets, exactly as the Markdown export
--- files them.
---
--- Shared with comments/payload.lua so the PR review body groups a comment
--- under the same intent the clipboard export does. Membership is COMPUTED, not
--- stored — see this file's header.
---
--- `flat` is the no-grouping fallback (classification still running, or it
--- failed): every comment lands in `buckets[0]` and `unmatched` stays empty,
--- because with no groups there is nothing for a comment to fail to match.
--- @return { buckets: table, unmatched: table[], groups: table[], flat: boolean }
function M.bucket(comments, model)
  local groups = (model and model.groups) or {}
  local flat = #groups == 0
  local buckets, unmatched = {}, {}
  local function place(key, c)
    buckets[key] = buckets[key] or { intents = {}, items = {} }
    if c.intent_title then
      table.insert(buckets[key].intents, c)
    else
      table.insert(buckets[key].items, c)
    end
  end
  for _, c in ipairs(comments or {}) do
    if flat then
      place(0, c)
    else
      local gi = group_index(c, model)
      if gi then
        place(gi, c)
      else
        unmatched[#unmatched + 1] = c
      end
    end
  end
  return { buckets = buckets, unmatched = unmatched, groups = groups, flat = flat }
end

--- @return string
function M.generate(comments, model)
  comments = comments or {}
  if #comments == 0 then
    return "No comments yet."
  end

  local b = M.bucket(comments, model)
  local groups, buckets, unmatched = b.groups, b.buckets, b.unmatched

  local has_old = false
  for _, c in ipairs(comments) do
    if c.side == "old" and (c.line or 0) ~= 0 then
      has_old = true
      break
    end
  end

  local out = { HEADER, "", TYPE_LEGEND }
  if has_old then
    out[#out + 1] = OLD_SIDE_LEGEND
  end
  out[#out + 1] = ""

  local n = 0
  --- `has_heading` says whether a `## <title>` line for the intent these
  --- comments were attached to is about to sit above them. When one is, the
  --- heading IS the anchor and the comment reads as prose under it. When there
  --- is none, the intent title has to travel WITH the comment: without it, an
  --- intent comment in the flat fallback (`#groups == 0` — classification
  --- failed or is still running) renders exactly where a document preamble
  --- goes, and a consuming agent reads it as part of the instructions; under
  --- `## Unmatched comments` (the group was renamed by re-classification) it is
  --- a floating sentence with nothing saying what it was attached to.
  local function emit(bucket, has_heading)
    for _, c in ipairs(bucket.intents) do
      if not has_heading and c.intent_title then
        out[#out + 1] = ("_Intent: %s_"):format(c.intent_title)
      end
      for _, line in ipairs(vim.split(c.text or "", "\n")) do
        out[#out + 1] = line
      end
      out[#out + 1] = ""
    end
    table.sort(bucket.items, before)
    for _, c in ipairs(bucket.items) do
      n = n + 1
      entry_lines(n, c, out)
    end
  end

  if buckets[0] then
    emit(buckets[0], false) -- flat fallback: no headings
  end
  -- "Ungrouped last" is not enforced here — it holds only because
  -- classify.reconcile appends the synthetic Ungrouped group last. A future
  -- model builder that reorders groups will not break this loop, but will
  -- silently break that ordering guarantee.
  for gi, g in ipairs(groups) do
    local bucket = buckets[gi]
    if bucket then
      out[#out + 1] = "## " .. g.title
      out[#out + 1] = ""
      -- The `## <title>` line above IS the anchor: repeating the title here
      -- would be noise.
      emit(bucket, true)
    end
  end
  if #unmatched > 0 then
    out[#out + 1] = "## " .. UNMATCHED
    out[#out + 1] = ""
    local bucket = { intents = {}, items = {} }
    for _, c in ipairs(unmatched) do
      if c.intent_title then
        table.insert(bucket.intents, c)
      else
        table.insert(bucket.items, c)
      end
    end
    -- "Unmatched" names no intent, so an intent comment here still carries its
    -- own title.
    emit(bucket, false)
  end

  -- Trim the trailing blank line an entry always emits.
  while out[#out] == "" do
    table.remove(out)
  end
  return table.concat(out, "\n")
end

--- @return boolean
function M.to_clipboard(comments, model)
  if #(comments or {}) == 0 then
    vim.notify("intent-diff: no comments to export", vim.log.levels.WARN)
    return false
  end
  local markdown = M.generate(comments, model)
  vim.fn.setreg("+", markdown)
  vim.fn.setreg("*", markdown)
  vim.notify(("intent-diff: copied %d comment(s)"):format(#comments), vim.log.levels.INFO)
  return true
end

--- @return boolean ok, string|nil err
function M.to_file(comments, model, path)
  if #(comments or {}) == 0 then
    return false, "no comments to export"
  end
  if not path or path == "" then
    return false, "no path given"
  end
  local dir = vim.fn.fnamemodify(path, ":h")
  if dir ~= "" and vim.fn.isdirectory(dir) == 0 then
    -- mkdir signals some failures by returning 0 rather than erroring, so a
    -- successful pcall is not enough: check the return value too, or a real
    -- failure here surfaces as a misleading "cannot write <path>" below.
    local ok, made = pcall(vim.fn.mkdir, dir, "p")
    if not (ok and made == 1) then
      return false, "cannot create " .. dir
    end
  end
  local file = io.open(path, "w")
  if not file then
    return false, "cannot write " .. path
  end
  file:write(M.generate(comments, model))
  file:write("\n")
  file:close()
  return true
end

return M
