local config = require("intentdiff.config")
local comments = require("intentdiff.comments")
local workspaces = require("intentdiff.comments.workspaces")
local storage = require("intentdiff.comments.storage")
local helpers = require("tests.intentdiff_helpers")

describe("comment workspaces", function()
  local repo

  before_each(function()
    config.setup({ cache_dir = vim.fn.tempname() })
    workspaces._reset()
    repo = helpers.make_repo({ ["src/a.lua"] = "one\ntwo\nthree" })
  end)

  after_each(function()
    workspaces._reset()
    vim.cmd("silent! enew!")
  end)

  it("shares one store between source and every live-target review on the branch", function()
    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/src/a.lua"))
    local ws, path = workspaces.source_for_buffer(0)
    assert.equals("src/a.lua", path)

    local a = { sess = { git_root = repo, base_revision = "aaa", target_revision = "WORKING" } }
    local b = { sess = { git_root = repo, base_revision = "bbb", target_revision = "WORKING" } }
    comments.attach_session(a)
    comments.attach_session(b)

    assert.equals(ws.store, a.comment_store)
    assert.equals(a.comment_store, b.comment_store)
    a.comment_store.add({ file = path, line = 1, side = "new", type = "note", text = "shared" })
    assert.equals("shared", b.comment_store.get_all()[1].text)
  end)

  it("keeps explicit target revisions in independent workspaces", function()
    local a = { sess = { git_root = repo, base_revision = "aaa", target_revision = "111" } }
    local b = { sess = { git_root = repo, base_revision = "aaa", target_revision = "222" } }
    comments.attach_session(a)
    comments.attach_session(b)
    assert.are_not.equals(a.comment_store, b.comment_store)
  end)

  it("keeps a workspace alive after its review session detaches", function()
    local entry = { sess = { git_root = repo, base_revision = "aaa", target_revision = "WORKING" } }
    comments.attach_session(entry)
    local st = entry.comment_store
    st.add({ file = "src/a.lua", line = 1, side = "new", type = "note", text = "kept" })
    comments.detach_session(entry)

    vim.cmd("edit " .. vim.fn.fnameescape(repo .. "/src/a.lua"))
    local ws = workspaces.source_for_buffer(0)
    assert.equals(st, ws.store)
    assert.equals("kept", ws.store.get_all()[1].text)
  end)

  it("copies a legacy live-review store into an empty branch workspace", function()
    local base = vim.trim(helpers.git(repo, "rev-parse", "HEAD"))
    local legacy = storage.key(repo, base, "WORKING", nil)
    storage.save(legacy, {
      { file = "src/a.lua", line = 2, side = "new", type = "note",
        text = "legacy", created_at = 1 },
    })

    local entry = { sess = {
      git_root = repo, base_revision = base, target_revision = "WORKING",
    } }
    comments.attach_session(entry)
    assert.equals("legacy", entry.comment_store.get_all()[1].text)
    assert.equals(1, #storage.load(entry.comment_workspace.key))
    assert.equals(1, #storage.load(legacy), "migration keeps the legacy file as a backup")
  end)
end)
