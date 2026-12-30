---What a review thread is about, and where that is once the code has changed.
local selection = require("diffview-plus-agents.selection")

-- Neovim 0.12 added `vim.text.diff`, but `vim.diff` still works.
---@diagnostic disable-next-line: deprecated
local diff = vim.diff

local M = {}

---@class DiffviewPlusAgents.Range
---@field left? string # A commit, `index`, or `worktree`.
---@field right? string
---@field branch? string

---@class DiffviewPlusAgents.Anchor
---@field path string # On the side of the anchor, relative to the worktree.
---@field side "old"|"new"
---@field lines? integer[] # First and last line, or `nil` for the whole file.
---@field snapshot? string # Names the text the lines are of. Set by the store.

---@class DiffviewPlusAgents.Location
---@field state "current"|"changed"|"lost"
---@field lines? integer[] # `nil` for the whole file, or when lost.

---The text of an empty file is a blank line, as it is in a buffer.
---@param lines string[]
---@return string
local function to_text(lines)
  return table.concat(lines, "\n") .. "\n"
end

---@param rev table?
---@return string?
local function rev_name(rev)
  if not rev then
    return nil
  end
  local type = require("diffview.vcs.rev").RevType[rev.type]
  if type == "LOCAL" then
    return "worktree"
  elseif type == "STAGE" then
    return "index"
  end
  return rev.commit
end

---@param dir string?
---@return string?
local function current_branch(dir)
  local fd = dir and io.open(dir .. "/HEAD")
  if not fd then
    return nil
  end
  local head = fd:read("*l")
  fd:close()
  local branch = head and head:match("^ref: refs/heads/(.+)$")
  -- A repository in the reftable format has this in place of the branch.
  return branch ~= ".invalid" and branch or nil
end

---Anchor a thread to lines shown in a diff window.
---@param view table? # The current diffview view.
---@param winid integer
---@param first? integer # Omit both for the whole file.
---@param last? integer
---@return { anchor: DiffviewPlusAgents.Anchor, range: DiffviewPlusAgents.Range, snapshot: string }?
---@return string? err
function M.capture(view, winid, first, last)
  local win = selection.diff_window(view, winid)
  if not (view and win) then
    return nil, "Not in a diff window."
  elseif win:is_nulled() then
    return nil, "There is no code on this side."
  end
  local ctx = win:diff_buf_ctx()
  if not ctx.toplevel then
    return nil, "Not in a repository."
  end

  local lines = vim.api.nvim_buf_get_lines(vim.api.nvim_win_get_buf(winid), 0, -1, false)
  last = last or first
  if last and not (first and 1 <= first and first <= last and last <= #lines) then
    return nil, "There are no such lines."
  end

  local range = { branch = current_branch(win.file.adapter.ctx.dir) }
  local side = "new"
  if win.file.kind ~= "conflicting" then
    local layout, revs = view.cur_layout, view.cur_entry.revs
    -- `diff1_raw` shows the old side of a deleted file in its only window.
    local substituted = layout._b_substituted
    side = (ctx.symbol == "a" or substituted) and "old" or "new"
    -- The window can show another revision than the entry's, e.g., a pinned one.
    local right = not substituted and layout.b and layout.b.file and layout.b.file.rev
    range.left, range.right = rev_name(revs.a), rev_name(right or revs.b)
  elseif ctx.rev.type == "LOCAL" then
    range.right = "worktree"
  else
    return nil, "In a merge, only the working tree can be commented on."
  end

  return {
    anchor = {
      path = ctx.path,
      side = side,
      lines = first and { first, last } or nil,
    },
    range = range,
    snapshot = to_text(lines),
  }
end

---@param hunks integer[][] # As returned by `vim.diff()`, i.e., ascending.
---@param first integer
---@param last integer
---@return integer first
---@return integer last # Before `first` when nothing is left of the lines.
---@return boolean changed
local function follow(hunks, first, last)
  local new_first, new_last, changed = first, last, false
  for _, hunk in ipairs(hunks) do
    local start_a, count_a, start_b, count_b = unpack(hunk)
    -- With a count of 0, the start is the line before the hunk.
    local from_a = count_a == 0 and start_a + 1 or start_a
    local from_b = count_b == 0 and start_b + 1 or start_b
    local after_a, after_b = from_a + count_a, from_b + count_b
    if from_a > last then
      break
    end
    if first >= after_a then
      new_first = first + after_b - after_a
    else
      changed = true
      if first >= from_a then
        new_first = from_b
      end
    end
    new_last = last >= after_a and last + after_b - after_a or after_b - 1
  end
  return new_first, new_last, changed
end

---Find where an anchor is in the text that its side has now.
---@param anchor DiffviewPlusAgents.Anchor
---@param snapshot string
---@param lines string[]? # `nil` when the file is gone.
---@return DiffviewPlusAgents.Location
function M.locate(anchor, snapshot, lines)
  if not lines then
    return { state = "lost" }
  end
  local text = to_text(lines)
  if text == snapshot then
    return { state = "current", lines = anchor.lines and vim.deepcopy(anchor.lines) }
  elseif not anchor.lines then
    return { state = "changed" }
  end

  local first, last = unpack(anchor.lines)
  -- `linematch` pairs up similar lines, for a tighter fit than a whole hunk.
  local new_first, new_last, changed =
    follow(diff(snapshot, text, { result_type = "indices", linematch = 60 }), first, last)
  if new_last < new_first then
    -- The lines have no counterpart, so settle for what replaced their hunk.
    new_first, new_last = follow(diff(snapshot, text, { result_type = "indices" }), first, last)
  end
  if new_last < new_first then
    new_first = math.max(1, math.min(new_last, #lines))
    new_last = new_first
  end
  return { state = changed and "changed" or "current", lines = { new_first, new_last } }
end

return M
