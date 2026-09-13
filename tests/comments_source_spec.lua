local comments = require("intentdiff.comments")
local config = require("intentdiff.config")
local popup = require("intentdiff.comments.popup")
local source_marks = require("intentdiff.comments.source_marks")
local workspaces = require("intentdiff.comments.workspaces")
local helpers = require("tests.intentdiff_helpers")

describe("source-buffer comments", function()
  local repo, real_popup

  before_each(function()
    config.setup({ cache_dir = vim.fn.tempname() })
    workspaces._reset()
    repo = helpers.make_repo({ ["src/a.lua"] = "one\ntwo\nthree\nfour" })
    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/src/a.lua"))
    real_popup = popup.open
    popup.open = function(opts, cb) cb(opts.type or "note", "from source") end
  end)

  after_each(function()
    popup.open = real_popup
    source_marks.clear_buffer(vim.api.nvim_get_current_buf())
    workspaces._reset()
    vim.cmd("silent! enew!")
  end)

  it("adds the cursor line as a new-side repository coordinate", function()
    vim.api.nvim_win_set_cursor(0, { 2, 0 })
    comments.add(nil, "issue")
    local ws = workspaces.source_for_buffer(0)
    local c = ws.store.get_all()[1]
    assert.equals("src/a.lua", c.file)
    assert.equals(2, c.line)
    assert.equals("new", c.side)
    assert.equals("issue", c.type)
    assert.is_string(c.id)
  end)

  it("adds a normalized source range", function()
    comments.add(nil, "note", { line = 4, line_end = 2 })
    local ws = workspaces.source_for_buffer(0)
    local c = ws.store.get_all()[1]
    assert.equals(2, c.line)
    assert.equals(4, c.line_end)
  end)

  it("tracks an insertion before a comment and persists the moved line", function()
    comments.add(nil, "note", { line = 2 })
    local ws = workspaces.source_for_buffer(0)
    vim.api.nvim_buf_set_lines(0, 0, 0, false, { "inserted" })
    source_marks.sync(ws)
    assert.equals(3, ws.store.get_all()[1].line)
    assert.same({ "src/a.lua" }, source_marks.modified_files(ws))
  end)

  it("marks a comment stale when its anchored range is deleted", function()
    comments.add(nil, "note", { line = 2, line_end = 3 })
    local ws = workspaces.source_for_buffer(0)
    vim.api.nvim_buf_set_lines(0, 1, 3, false, {})
    source_marks.sync(ws)
    assert.is_true(ws.store.get_all()[1].stale)
  end)

  it("shows and edits a file-level comment from the source buffer", function()
    comments.add_file(nil, "note")
    local ws = workspaces.source_for_buffer(0)
    local c = ws.store.get_all()[1]
    assert.equals(0, c.line)
    assert.is_true(#vim.api.nvim_buf_get_extmarks(0, source_marks.ns, 0, -1, {}) > 0)

    popup.open = function(_, cb) cb("suggestion", "edited file note") end
    vim.api.nvim_win_set_cursor(0, { 4, 0 })
    comments.edit()
    assert.equals("suggestion", c.type)
    assert.equals("edited file note", c.text)
  end)

  it("exports a flat review without opening intent-diff", function()
    local restore_clipboard = helpers.fake_clipboard()
    comments.add(nil, "note", { line = 3 })
    comments.export_clipboard()
    local copied = vim.fn.getreg("+")
    restore_clipboard()
    assert.is_truthy(copied:match("src/a%.lua:3"))
    assert.is_nil(copied:match("\n## "))
  end)

  it("rejects source actions outside a Git repository", function()
    local notices, real_notify = {}, vim.notify
    vim.cmd("enew!")
    vim.api.nvim_buf_set_name(0, vim.fn.tempname() .. ".lua")
    vim.notify = function(msg) notices[#notices + 1] = msg end
    comments.add(nil, "note")
    vim.notify = real_notify
    assert.is_truthy(notices[1]:match("Git repository"))
  end)

  it("installs only source mappings the user opts into", function()
    config.setup({ cache_dir = vim.fn.tempname(), keymaps = {
      source = { add_issue = "<leader>zi" },
    } })
    comments.install_source_keymaps(0)
    assert.is_truthy(vim.fn.maparg("<leader>zi", "n", false, true).callback)
    assert.equals("", vim.fn.maparg("<localleader>cn", "n"))
  end)

  it("includes an unsaved source buffer in PR submission preflight", function()
    local forges = require("intentdiff.forges")
    local real_collect, real_preflight = forges.collect, forges.preflight
    local real_confirm, real_select = vim.fn.confirm, vim.ui.select
    local seen_state
    local ok, err = pcall(function()
      comments.add(nil, "issue", { line = 2 })
      local ws = workspaces.source_for_buffer(0)
      local c = ws.store.get_all()[1]
      vim.api.nvim_buf_set_lines(0, 0, 0, false, { "unsaved" })

      local forge = {
        capabilities = function() return { verdicts = { "comment" } } end,
        submit = function(_, _, cb) cb({ url = "https://example.test/pr/7" }) end,
      }
      forges.collect = function(git_root, _, cb)
        cb({
          git_root = git_root,
          dirty_files = {},
          target = { service = "github", id = "7", title = "T", base_ref = "master" },
          forge = forge,
        })
      end
      forges.preflight = function(state)
        seen_state = state
        return { mode = "general", reason = "test" }
      end
      vim.fn.confirm = function() return 1 end
      vim.ui.select = function(choices, _, cb) cb(choices[1]) end

      comments.submit()
      assert.is_true(helpers.wait_for(function() return c.posted ~= nil end))
      assert.same({ "src/a.lua" }, seen_state.dirty_files)
      assert.equals("7", c.posted.target)
    end)
    forges.collect, forges.preflight = real_collect, real_preflight
    vim.fn.confirm, vim.ui.select = real_confirm, real_select
    assert.is_true(ok, tostring(err))
  end)
end)
