-- Review workspaces own comment stores independently of UI sessions. A live
-- review tab and ordinary source buffers on the same branch resolve the same
-- workspace, so there is exactly one in-memory writer for each persistence
-- key in this Neovim process.
local M = {}

local storage = require("intentdiff.comments.storage")
local store = require("intentdiff.comments.store")
local git = require("intentdiff.git")

local registry = {}
local focus_serial = 0
local source_paths = {}

local function canonical_root(path)
  local real = path and (vim.uv or vim.loop).fs_realpath(path)
  return vim.fs.normalize(real or path)
end

local function branch_of(git_root)
  return git.first(git_root, "rev-parse", "--abbrev-ref", "HEAD")
end

function M.scope_for_session(sess)
  if not (sess and sess.git_root) then
    return nil, "review has no repository"
  end
  local git_root = canonical_root(sess.git_root)
  if not sess.target_revision or sess.target_revision == "WORKING" then
    local branch = branch_of(git_root)
    if not branch then
      return nil, "cannot determine the current branch"
    end
    return { kind = "branch", git_root = git_root, branch = branch }
  end
  if not sess.base_revision then
    return nil, "review has no base revision"
  end
  return {
    kind = "revision",
    git_root = git_root,
    base_revision = sess.base_revision,
    target_revision = sess.target_revision,
  }
end

function M.key(scope)
  if not scope then return nil end
  if scope.kind == "branch" then
    return storage.key(scope.git_root, nil, nil, scope.branch)
  end
  return storage.key(scope.git_root, scope.base_revision, scope.target_revision, nil)
end

local function registry_key(key)
  return storage.path(key) or key
end

function M.get(scope)
  local key = M.key(scope)
  if not key then
    return nil, "cannot derive a review workspace"
  end
  local rk = registry_key(key)
  if registry[rk] then
    return registry[rk]
  end
  local st = store.new()
  st.attach(key)
  local ws = {
    key = key,
    scope = vim.deepcopy(scope),
    store = st,
    sessions = setmetatable({}, { __mode = "k" }),
    migrations = {},
  }
  registry[rk] = ws
  return ws
end

local function migrate_legacy(entry, ws)
  local sess = entry.sess
  if ws.scope.kind ~= "branch" or not sess.base_revision
      or sess.target_revision ~= "WORKING" then
    return
  end
  -- Old session-owned stores used the session root verbatim. Preserve that
  -- spelling here because macOS temp paths commonly cross /var -> /private/var
  -- and canonicalizing before hashing would make the legacy file invisible.
  local legacy = storage.key(sess.git_root, sess.base_revision, "WORKING", nil)
  if legacy and ws.migrations[legacy] then return end
  if legacy then ws.migrations[legacy] = true end
  if not legacy or legacy == ws.key or vim.fn.filereadable(storage.path(legacy)) ~= 1 then
    return
  end
  local old = storage.load(legacy)
  if #old == 0 then return end
  if ws.store.count() == 0 then
    ws.store.replace(old)
    storage.save(ws.key, ws.store.get_all())
    return
  end
  vim.notify(("intent-diff: both branch and legacy review comments exist; using %s (legacy kept at %s)")
    :format(storage.path(ws.key), storage.path(legacy)), vim.log.levels.WARN)
end

function M.attach_session(entry)
  local scope, err = M.scope_for_session(entry and entry.sess)
  if not scope then return nil, err end
  local ws, get_err = M.get(scope)
  if not ws then return nil, get_err end
  migrate_legacy(entry, ws)
  ws.sessions[entry] = true
  entry.comment_workspace = ws
  entry.comment_store = ws.store -- compatibility for existing callers/tests
  M.touch(entry)
  return ws
end

function M.detach_session(entry)
  local ws = entry and entry.comment_workspace
  if not ws then return end
  ws.sessions[entry] = nil
  entry.comment_workspace = nil
  entry.comment_store = nil
end

function M.touch(entry)
  local ws = entry and entry.comment_workspace
  if not ws then return end
  focus_serial = focus_serial + 1
  entry.comment_focus = focus_serial
end

function M.model(ws, preferred)
  if preferred and preferred.model then
    return preferred.model, preferred.sess and preferred.sess.base_revision
  end
  local best
  for entry in pairs((ws and ws.sessions) or {}) do
    if entry.model and (not best or (entry.comment_focus or 0) > (best.comment_focus or 0)) then
      best = entry
    end
  end
  if best then
    return best.model, best.sess and best.sess.base_revision
  end
  return { groups = {} }, nil
end

local function normalized_source_path(path)
  path = vim.fs.normalize(path)
  local real = (vim.uv or vim.loop).fs_realpath(path)
  if real then return vim.fs.normalize(real) end
  local parent = vim.fs.dirname(path)
  local real_parent = parent and (vim.uv or vim.loop).fs_realpath(parent)
  if not real_parent then return path end
  return vim.fs.normalize(real_parent .. "/" .. vim.fs.basename(path))
end

function M.source_for_buffer(bufnr)
  bufnr = bufnr or vim.api.nvim_get_current_buf()
  if not vim.api.nvim_buf_is_valid(bufnr) or vim.bo[bufnr].buftype ~= "" then
    return nil, nil, "a normal source file is required"
  end
  local name = vim.api.nvim_buf_get_name(bufnr)
  if name == "" then
    return nil, nil, "a named source file is required"
  end
  local cached = source_paths[bufnr]
  local path, root, relative
  if cached and cached.name == name then
    path, root, relative = cached.path, cached.root, cached.relative
  else
    path = normalized_source_path(name)
    local start = vim.fs.dirname(path)
    root = start and git.first(start, "rev-parse", "--show-toplevel")
    if not root then
      return nil, nil, "source comments require a Git repository"
    end
    root = canonical_root(root)
    if path ~= root and path:sub(1, #root + 1) ~= root .. "/" then
      return nil, nil, "source file is outside the Git worktree"
    end
    relative = path:sub(#root + 2)
    source_paths[bufnr] = { name = name, path = path, root = root, relative = relative }
  end
  local branch = branch_of(root)
  if not branch then
    return nil, nil, "cannot determine the current branch"
  end
  local ws, err = M.get({ kind = "branch", git_root = root, branch = branch })
  if not ws then return nil, nil, err end
  return ws, relative
end

function M.invalidate_source(bufnr)
  source_paths[bufnr] = nil
end

function M.each_session(ws, fn)
  for entry in pairs((ws and ws.sessions) or {}) do
    fn(entry)
  end
end

function M.session_count(ws)
  local n = 0
  for _ in pairs((ws and ws.sessions) or {}) do n = n + 1 end
  return n
end

function M._reset()
  for _, ws in pairs(registry) do ws.store.detach() end
  registry = {}
  focus_serial = 0
  source_paths = {}
end

return M
