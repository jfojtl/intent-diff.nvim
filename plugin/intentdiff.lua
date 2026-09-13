if vim.g.loaded_intentdiff then
  return
end
vim.g.loaded_intentdiff = true

vim.api.nvim_create_user_command("IntentDiff", function(cmd)
  require("intentdiff").open(cmd.args)
end, { nargs = "*", desc = "Grouped-by-reason diff review" })

vim.api.nvim_create_user_command("IntentDiffLog", function()
  require("intentdiff").show_log()
end, { desc = "Show the intent-diff diagnostics log" })

vim.api.nvim_create_user_command("IntentDiffToggleAll", function()
  require("intentdiff").toggle_all()
end, { desc = "Collapse or expand every intent in the sidebar" })

vim.api.nvim_create_user_command("IntentDiffSidebar", function()
  require("intentdiff").toggle_sidebar()
end, { desc = "Show or hide the intent-diff sidebar" })

-- Registered unconditionally. Registering a command creates no dependency —
-- its body never runs unless called — and gating it on a startup probe for
-- telescope.nvim would hide it from lazy.nvim users whose telescope is
-- installed but not yet on the runtimepath.
vim.api.nvim_create_user_command("IntentDiffFind", function()
  require("intentdiff").find()
end, { desc = "intent-diff: fuzzy-find an intent, directory or file" })

--- Review-comment commands. Registered unconditionally — this file runs long
--- before setup() decides whether comments are enabled — but each one refuses
--- to do anything while `comments.enabled = false`, so the feature really is
--- inert when it is turned off.
local function comments_off()
  if not require("intentdiff.config").comments_enabled() then
    vim.notify("intent-diff: review comments are disabled", vim.log.levels.WARN)
    return true
  end
  return false
end

vim.api.nvim_create_user_command("IntentDiffComment", function(opts)
  if comments_off() then return end
  local location = {}
  if opts.range > 0 then
    location.line = opts.line1
    location.line_end = opts.line2
  end
  require("intentdiff.comments").add(nil, opts.args ~= "" and opts.args or nil, location)
end, {
  nargs = "?",
  range = true,
  desc = "intent-diff: add a comment at the source cursor or range",
})

vim.api.nvim_create_user_command("IntentDiffCommentFile", function(opts)
  if comments_off() then return end
  require("intentdiff.comments").add_file(nil, opts.args ~= "" and opts.args or nil)
end, { nargs = "?", desc = "intent-diff: add a source file comment" })

vim.api.nvim_create_user_command("IntentDiffCommentsYank", function()
  if comments_off() then
    return
  end
  require("intentdiff.comments").export_clipboard()
end, { desc = "intent-diff: copy review comments as Markdown" })

vim.api.nvim_create_user_command("IntentDiffCommentsWrite", function(opts)
  if comments_off() then
    return
  end
  require("intentdiff.comments").export_file(nil, opts.args)
end, { nargs = "?", complete = "file", desc = "intent-diff: write review comments to a file" })

vim.api.nvim_create_user_command("IntentDiffCommentsList", function()
  if comments_off() then
    return
  end
  require("intentdiff.comments").list()
end, { desc = "intent-diff: list review comments" })

vim.api.nvim_create_user_command("IntentDiffCommentsClear", function()
  if comments_off() then
    return
  end
  require("intentdiff.comments").clear()
end, { desc = "intent-diff: delete every review comment" })

vim.api.nvim_create_user_command("IntentDiffCommentsSubmit", function()
  if comments_off() then
    return
  end
  require("intentdiff.comments").submit()
end, { desc = "intent-diff: submit the review to the pull request" })

vim.api.nvim_create_user_command("IntentDiffCommentsOpen", function()
  if comments_off() then return end
  require("intentdiff").open("")
end, { desc = "intent-diff: open the current branch review" })
