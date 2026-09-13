local sidebar = require("intentdiff.sidebar")

local function mk_model(overrides)
  local model = {
    state = "ready",
    total_hunks = 3,
    grouped_hunks = 3,
    provider_label = "claude:haiku",
    groups = {
      {
        title = "Add retry",
        hunks = { { additions = 2, deletions = 1 }, { additions = 1, deletions = 0 } },
        files = {
          { path = "src/http/client.lua", status = "M",
            hunks = { { additions = 1, deletions = 0 } } },
          { path = "src/http/backoff.lua", status = "A",
            hunks = { { additions = 1, deletions = 0 } } },
        },
      },
      {
        title = "Ungrouped", is_ungrouped = true,
        hunks = { { additions = 1, deletions = 0 } },
        files = { { path = "misc.lua", status = "M",
          hunks = { { additions = 1, deletions = 0 } } } },
      },
    },
  }
  if overrides and overrides.groups then
    -- Merge groups element-wise to preserve array structure
    for i, g_override in ipairs(overrides.groups) do
      if model.groups[i] then
        model.groups[i] = vim.tbl_deep_extend("force", model.groups[i], g_override)
      else
        model.groups[i] = g_override
      end
    end
    overrides.groups = nil
  end
  return vim.tbl_deep_extend("force", model, overrides or {})
end

describe("sidebar.layout", function()
  it("wraps a long group title across lines with shared meta", function()
    local model = mk_model({ groups = { { title =
      "Extract the integration catalog into a shared provider registry" } } })
    local lines, meta = sidebar.layout(model)
    assert.truthy(lines[1]:find("▾ Extract"))
    -- title needs more than one line at the default width
    assert.equals("group", meta[1].kind)
    assert.equals("group", meta[2].kind)
    assert.equals(1, meta[1].group_i)
    assert.equals(1, meta[2].group_i)
    -- the wrap guarantee covers title lines only. File and directory rows are
    -- never wrapped — a long path just runs past the window edge, as in
    -- diffview — so they are excluded here deliberately.
    local title_lines = 0
    for i, line in ipairs(lines) do
      if meta[i].kind == "group" and not line:find("hunks", 1, true) then
        title_lines = title_lines + 1
        assert.is_true(vim.fn.strdisplaywidth(line) <= 40,
          ("title line exceeds sidebar width: %q"):format(line))
      end
    end
    assert.is_true(title_lines >= 2, "long title must occupy more than one line")
  end)

  it("flags only the first title line as group_head, for <Tab>/<S-Tab> navigation", function()
    -- kind == "group" covers every wrapped title line AND the stats line (so
    -- hover/toggle treat the whole header block as one row), but group-to-
    -- group navigation must land on exactly one line per group. Only the
    -- first title line may carry group_head = true.
    local model = mk_model({ groups = { { title =
      "Extract the integration catalog into a shared provider registry" } } })
    local _, meta = sidebar.layout(model)
    local group_head_lines = 0
    for i, m in ipairs(meta) do
      if m.kind == "group" and m.group_i == 1 then
        if m.group_head then
          group_head_lines = group_head_lines + 1
          assert.equals(1, i, "group_head must be the group's first line")
        end
      end
    end
    assert.equals(1, group_head_lines, "exactly one line per group may be group_head")
  end)

  it("renders a stats line with hunk count, file count and +/- totals", function()
    local model = mk_model()
    model.groups[1].hunks = {
      { additions = 10, deletions = 4 },
      { additions = 3, deletions = 0 },
    }
    local lines, meta = sidebar.layout(model)
    local stats_line, stats_i
    for i, line in ipairs(lines) do
      if line:find("hunks", 1, true) and line:find("+13", 1, true) then
        stats_line, stats_i = line, i
      end
    end
    assert.truthy(stats_line, "expected a stats line")
    assert.truthy(stats_line:find("2 hunks", 1, true))
    assert.truthy(stats_line:find("2 files", 1, true))
    assert.truthy(stats_line:find("+13", 1, true))
    assert.truthy(stats_line:find("-4", 1, true))
    -- the stats line belongs to its group, so hover/toggle treat it as one row
    assert.equals("group", meta[stats_i].kind)
    assert.equals(1, meta[stats_i].group_i)
  end)

  it("renders files as a tree with directory rows", function()
    local model = mk_model()
    local lines, meta = sidebar.layout(model)
    local dir_i, file_i
    for i, m in ipairs(meta) do
      if m.kind == "dir" and not dir_i then dir_i = i end
      if m.kind == "file" and not file_i then file_i = i end
    end
    assert.truthy(dir_i, "expected a directory row")
    assert.truthy(lines[dir_i]:find("src/http", 1, true),
      "single-child chain must be compressed")
    assert.equals("src/http", meta[dir_i].dir_path)
    assert.truthy(file_i > dir_i, "files come after their directory")
    assert.truthy(lines[file_i]:find("backoff.lua", 1, true))
  end)

  it("keeps file meta as group_i/file_i indices into the group's files", function()
    local model = mk_model()
    local _, meta = sidebar.layout(model)
    for _, m in ipairs(meta) do
      if m.kind == "file" then
        assert.is_number(m.group_i)
        assert.is_number(m.file_i)
        assert.truthy(model.groups[m.group_i].files[m.file_i])
      end
    end
  end)

  it("puts the status letter in the leading gutter", function()
    local model = mk_model()
    local lines, meta = sidebar.layout(model)
    for i, m in ipairs(meta) do
      if m.kind == "file" then
        local status = model.groups[m.group_i].files[m.file_i].status
        assert.equals(status == "??" and "?" or status, vim.trim(lines[i]:sub(1, 2)))
      end
    end
  end)

  it("returns highlight spans for stats and status letters", function()
    local model = mk_model()
    model.groups[1].hunks = { { additions = 10, deletions = 4 } }
    local lines, _, highlights = sidebar.layout(model)
    assert.is_table(highlights)
    local groups = {}
    for _, span in ipairs(highlights) do
      groups[span.hl] = true
      -- spans must address real byte ranges on their line
      assert.truthy(lines[span.line], "span points at a missing line")
      assert.is_true(span.col_end <= #lines[span.line])
      assert.is_true(span.col_start < span.col_end)
    end
    -- "Added"/"Removed" directly, not IntentDiffAdd/IntentDiffDelete: those
    -- are now background-only diff-pane row tints (see highlight.lua) and
    -- would leave this count text uncoloured.
    assert.is_true(groups.Added, "expected an Added span")
    assert.is_true(groups.Removed, "expected a Removed span")
    assert.is_true(groups.IntentDiffGroupTitle, "expected a title span")
  end)

  it("omits a zero side of the stats", function()
    local model = mk_model()
    model.groups[1].hunks = { { additions = 5, deletions = 0 } }
    local lines = sidebar.layout(model)
    local stats = vim.tbl_filter(function(l) return l:find("hunks", 1, true) end, lines)[1]
    assert.truthy(stats:find("+5", 1, true))
    assert.is_nil(stats:find("-0", 1, true))
  end)

  it("terminates instead of hanging when sidebar_width is non-positive", function()
    -- A pathological config value (<= 0) must not wedge the editor: wrap_text
    -- clamps width to at least 1 before hard-wrapping, so a non-positive
    -- config value can never leave the hard-cut loop with nothing to fit.
    local config = require("intentdiff.config")
    local saved = config.options.sidebar_width
    config.options.sidebar_width = 0
    local model = mk_model({ groups = { { title =
      "a title long enough that it must be wrapped at any sidebar width" } } })
    local lines = sidebar.layout(model)
    config.options.sidebar_width = saved
    assert.is_true(#lines > 0, "layout produced no lines")
  end)

  --- No line contains a byte sequence Vim can't decode as UTF-8 (i.e. no
  --- character was cut mid-byte-sequence).
  local function assert_valid_utf8(lines)
    for _, l in ipairs(lines) do
      assert.is_true(pcall(vim.str_utfindex, l),
        ("line is not valid UTF-8, a character was split: %q"):format(l))
    end
  end

  it("terminates and never splits a character at width == 1 with a CJK title", function()
    -- wrap_text's hard-cut path used to shrink candidates one BYTE at a
    -- time. Slicing a multibyte character in half leaves an invalid UTF-8
    -- prefix, which Vim renders as "<xx>" (display width 4) — that display
    -- width is always > any width being fit, so the byte-wise cut degrades
    -- all the way to "", `word` is never consumed, and the loop spins
    -- forever. sidebar_width == 3 makes the title wrap width (sidebar_width
    -- - 2) exactly 1, which is where this actually bit: an LLM-produced
    -- group title with any CJK character or emoji would wedge the editor.
    local config = require("intentdiff.config")
    local saved = config.options.sidebar_width
    config.options.sidebar_width = 3
    local model = mk_model({ groups = { { title =
      "这是一个很长的中文标题用来测试换行逻辑" } } })
    local lines = sidebar.layout(model)
    config.options.sidebar_width = saved
    assert.is_true(#lines > 0, "layout produced no lines")
    assert_valid_utf8(lines)
  end)

  it("terminates and never splits a character at width == 1 with an emoji title", function()
    local config = require("intentdiff.config")
    local saved = config.options.sidebar_width
    config.options.sidebar_width = 3
    local model = mk_model({ groups = { { title =
      "🎉🎊🎈 celebration party time extravaganza 🥳🎁🎀" } } })
    local lines = sidebar.layout(model)
    config.options.sidebar_width = saved
    assert.is_true(#lines > 0, "layout produced no lines")
    assert_valid_utf8(lines)
  end)

  it("terminates on a single wide character narrower than the smallest fit "
      .. "(one glyph wider than width == 1)", function()
    local config = require("intentdiff.config")
    local saved = config.options.sidebar_width
    config.options.sidebar_width = 3
    local model = mk_model({ groups = { { title = "中" } } })
    local lines = sidebar.layout(model)
    config.options.sidebar_width = saved
    assert.is_true(#lines > 0, "layout produced no lines")
    assert_valid_utf8(lines)
    -- the one character is still emitted whole, not dropped
    assert.truthy(lines[1]:find("中", 1, true))
  end)

  it("terminates on one very long multibyte word with no spaces to wrap on", function()
    local config = require("intentdiff.config")
    local saved = config.options.sidebar_width
    config.options.sidebar_width = 3
    local model = mk_model({ groups = { { title = string.rep("中", 50) } } })
    local lines = sidebar.layout(model)
    config.options.sidebar_width = saved
    assert.is_true(#lines > 0, "layout produced no lines")
    assert_valid_utf8(lines)
  end)

  it("terminates on combining characters at width == 1", function()
    local config = require("intentdiff.config")
    local saved = config.options.sidebar_width
    config.options.sidebar_width = 3
    -- "e" followed by 20 COMBINING ACUTE ACCENT (U+0301) codepoints.
    local combining = "e" .. string.rep("\204\129", 20)
    local model = mk_model({ groups = { { title = combining .. " " .. combining } } })
    local lines = sidebar.layout(model)
    config.options.sidebar_width = saved
    assert.is_true(#lines > 0, "layout produced no lines")
    assert_valid_utf8(lines)
  end)

  it("hides a collapsed directory's files", function()
    local model = mk_model()
    model.groups[1].collapsed_dirs = { ["src/http"] = true }
    local _, meta = sidebar.layout(model)
    for _, m in ipairs(meta) do
      assert.is_false(m.kind == "file" and m.group_i == 1,
        "collapsed directory must hide its files")
    end
  end)

  it("collapses a group: hides its file and dir rows and shows the ▸ marker", function()
    local model = mk_model({ groups = { [1] = { collapsed = true } } })
    local lines, meta = sidebar.layout(model)
    assert.truthy(lines[1]:find("▸ Add retry", 1, true))
    for _, m in ipairs(meta) do
      assert.is_false((m.kind == "file" or m.kind == "dir") and m.group_i == 1,
        "a collapsed group must hide both its file and directory rows")
    end
    -- the other group is unaffected
    local group2_file = false
    for _, m in ipairs(meta) do
      if m.kind == "file" and m.group_i == 2 then group2_file = true end
    end
    assert.is_true(group2_file, "an unrelated group's files must still render")
  end)

  it("shows a warning message line when present", function()
    local lines, meta = sidebar.layout(mk_model({ message = "classification failed: boom" }))
    assert.truthy(lines[1]:find("classification failed: boom", 1, true))
    assert.equals("info", meta[1].kind)
  end)

  it("shows the plain loading line when elapsed_s is absent", function()
    local lines, meta = sidebar.layout({ state = "loading", groups = {} })
    assert.equals("⟳ classifying…", lines[1])
    assert.equals("info", meta[1].kind)
  end)

  it("shows loading state with an elapsed seconds counter when elapsed_s is a number", function()
    local lines, meta = sidebar.layout({ state = "loading", groups = {}, elapsed_s = 7 })
    assert.equals("⟳ classifying… 7s", lines[1])
    assert.equals("info", meta[1].kind)
  end)

  it("renders the footer with hunk accounting and the provider label", function()
    local lines, meta = sidebar.layout(mk_model())
    local footer = lines[#lines]
    assert.truthy(footer:find("3/3 hunks", 1, true))
    assert.truthy(footer:find("claude:haiku", 1, true))
    assert.equals("footer", meta[#lines].kind)
  end)
end)

describe("sidebar.create", function()
  local function callbacks()
    return {
      on_select = function() end, on_fold = function() end,
      on_fold_all = function() end, on_reclassify = function() end,
      on_close = function() end, on_next_group = function() end,
      on_prev_group = function() end, on_goto_file = function() end,
    }
  end

  it("equalizes the diff panes after taking space for the sidebar", function()
    vim.cmd("tabnew")
    local original = vim.api.nvim_get_current_win()
    vim.cmd("rightbelow vsplit")
    local modified = vim.api.nvim_get_current_win()

    local handle = sidebar.create(callbacks())

    assert.equals(vim.api.nvim_win_get_width(original),
      vim.api.nvim_win_get_width(modified))
    assert.equals(require("intentdiff.config").options.sidebar_width,
      vim.api.nvim_win_get_width(handle.winid))
    vim.cmd("tabclose")
  end)

  it("opens a split, renders, and routes <CR> to on_select", function()
    local selected
    local handle = sidebar.create({
      on_select = function(gi, fi) selected = { gi, fi } end,
      on_fold = function() end, on_fold_all = function() end,
      on_reclassify = function() end,
      on_close = function() end, on_next_group = function() end,
      on_prev_group = function() end, on_goto_file = function() end,
    })
    handle.update(mk_model())
    assert.is_true(vim.api.nvim_win_is_valid(handle.winid))
    vim.api.nvim_set_current_win(handle.winid)
    -- line 1: title, line 2: stats, line 3: "src/http" dir row (compressed
    -- single-child chain), line 4+: files sorted alphabetically within the
    -- dir — backoff.lua (file_i = 2) sorts before client.lua (file_i = 1), so
    -- the first file row selected is group 1 / file_i 2. The line number is
    -- looked up dynamically (layout structure isn't this test's concern),
    -- but the expected (group_i, file_i) pair is the literal fixture value
    -- so a wrong index would actually fail this assertion.
    local file_lnum
    for i, m in ipairs(handle.meta) do
      if m.kind == "file" then
        file_lnum = i
        break
      end
    end
    vim.api.nvim_win_set_cursor(handle.winid, { file_lnum, 0 })
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes("<CR>", true, false, true), "x", false)
    assert.same({ 1, 2 }, selected)
    vim.api.nvim_win_close(handle.winid, true)
  end)

  --- A handle with nothing wired up, for the comment-surface tests below.
  local function bare_handle()
    return sidebar.create(callbacks())
  end

  -- comment_rows is what signs an intent that carries a comment. It reports
  -- ONE row per intent — the head row — even though every wrapped title line
  -- and the stats line share kind == "group", and it reads the title off the
  -- rendered meta rather than a retained model, so it can never disagree with
  -- what is on screen.
  it("reports one comment row per intent, with its title", function()
    local handle = bare_handle()
    handle.update(mk_model({ groups = { { title =
      "Extract the integration catalog into a shared provider registry" } } }))
    local rows = handle.comment_rows()
    table.sort(rows, function(a, b) return a.lnum < b.lnum end)
    assert.equals(2, #rows)
    assert.equals("Extract the integration catalog into a shared provider registry", rows[1].title)
    assert.equals("Ungrouped", rows[2].title)
    -- Each lnum must be a head row, not a continuation or the stats line.
    for _, row in ipairs(rows) do
      assert.is_true(handle.meta_at(row.lnum).group_head)
    end
    vim.api.nvim_win_close(handle.winid, true)
  end)

  it("installs the comment keys on the sidebar buffer", function()
    require("intentdiff.config").setup({ keymaps = { comments = { add_comment = "gK" } } })
    local handle = bare_handle()
    local found = false
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(handle.bufnr, "n")) do
      if m.lhs == "gK" then
        found = true
      end
    end
    assert.is_true(found,
      "an intent comment is added from a sidebar group row, so the comment "
        .. "keys must be installed here too")
    vim.api.nvim_win_close(handle.winid, true)
    require("intentdiff.config").setup({})
  end)

  it("installs no comment keys on the sidebar when comments are disabled", function()
    require("intentdiff.config").setup({
      comments = { enabled = false },
      keymaps = { comments = { add_comment = "gK" } },
    })
    local handle = bare_handle()
    for _, m in ipairs(vim.api.nvim_buf_get_keymap(handle.bufnr, "n")) do
      assert.are_not.equals("gK", m.lhs)
    end
    vim.api.nvim_win_close(handle.winid, true)
    require("intentdiff.config").setup({})
  end)
end)

describe("sidebar fold keys", function()
  --- Press `keys` on line 1 (a group title row) of a fresh sidebar and return
  --- what the fold callbacks were called with.
  local function press_on_group(keys, opts)
    require("intentdiff.config").setup(opts or {})
    local folds, alls = {}, {}
    local handle = sidebar.create({
      on_select = function() end,
      on_fold = function(gi, dir_path, action, recursive)
        folds[#folds + 1] = { gi, dir_path, action, recursive }
      end,
      on_fold_all = function(action) alls[#alls + 1] = action end,
      on_reclassify = function() end, on_close = function() end,
      on_next_group = function() end, on_prev_group = function() end,
      on_goto_file = function() end,
    })
    handle.update(mk_model())
    vim.api.nvim_set_current_win(handle.winid)
    vim.api.nvim_win_set_cursor(handle.winid, { 1, 0 })
    vim.api.nvim_feedkeys(vim.api.nvim_replace_termcodes(keys, true, false, true), "x", false)
    pcall(vim.api.nvim_win_close, handle.winid, true)
    return folds, alls
  end

  it("maps the codediff per-node fold set onto the enclosing intent", function()
    -- dir_path nil ⇒ the intent itself; a group title row is not a dir row.
    assert.same({ { 1, nil, "toggle", false } }, (press_on_group("za")))
    assert.same({ { 1, nil, "toggle", true } }, (press_on_group("zA")))
    assert.same({ { 1, nil, "open", false } }, (press_on_group("zo")))
    assert.same({ { 1, nil, "open", true } }, (press_on_group("zO")))
    assert.same({ { 1, nil, "close", false } }, (press_on_group("zc")))
    assert.same({ { 1, nil, "close", true } }, (press_on_group("zC")))
  end)

  it("keeps h/l working as the open/close aliases", function()
    assert.same({ { 1, nil, "open", false } }, (press_on_group("l")))
    assert.same({ { 1, nil, "close", false } }, (press_on_group("h")))
  end)

  it("routes zR/zM to on_fold_all, not on_fold", function()
    local folds, alls = press_on_group("zR")
    assert.same({}, folds)
    assert.same({ "open" }, alls)
    local _, collapse = press_on_group("zM")
    assert.same({ "close" }, collapse)
  end)

  it("leaves fold_toggle_all unbound by default but honours an opt-in", function()
    local _, alls = press_on_group("zA", { keymaps = { sidebar = { fold_toggle_all = "gA" } } })
    assert.same({}, alls) -- zA is fold_toggle_recursive now
    local _, opted = press_on_group("gA", { keymaps = { sidebar = { fold_toggle_all = "gA" } } })
    assert.same({ "toggle" }, opted)
  end)

  it("installs nothing for an action disabled with false", function()
    local folds = press_on_group("za", { keymaps = { sidebar = { fold_toggle = false } } })
    assert.same({}, folds)
  end)
end)
