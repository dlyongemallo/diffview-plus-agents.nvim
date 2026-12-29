local M = {}

local STAGES = { [0] = "index", "common ancestor", "ours", "theirs" }

---@param ctx DiffviewDiffBufCtx
---@return string?
local function describe_rev(ctx)
  local rev = ctx.rev
  if rev.type == "LOCAL" then
    return "working tree"
  elseif rev.type == "STAGE" then
    return STAGES[rev.stage]
  elseif rev.type == "COMMIT" and rev.commit then
    -- Not every VCS has hexadecimal commit names, e.g., Perforce's `#head`.
    local hash = rev.commit:match("^%x+$")
    return "commit " .. (hash and hash:sub(1, 12) or rev.commit)
  end
end

---The diffview window that `winid` is, if any.
---@param view table?
---@param winid integer
---@return table?
local function diff_window(view, winid)
  local layout = view and view.cur_layout
  for _, symbol in ipairs(layout and layout.symbols or {}) do
    local win = layout[symbol]
    if win and win.id == winid and win.file then
      return win
    end
  end
end

---@param ctx DiffviewDiffBufCtx
---@param first integer
---@param last integer
---@param modified boolean
---@return string
local function describe_location(ctx, first, last, modified)
  local details = {}
  -- Only here do the symbols always stand for these sides.
  if ctx.layout_name:find("^diff2") then
    details[#details + 1] = ctx.symbol == "a" and "old side" or "new side"
  end
  details[#details + 1] = describe_rev(ctx)
  if modified then
    details[#details + 1] = "with unsaved changes"
  end
  local lines = first == last and tostring(first) or ("%d-%d"):format(first, last)
  local suffix = #details > 0 and (" (%s)"):format(table.concat(details, ", ")) or ""
  return ("%s:%s%s"):format(ctx.path, lines, suffix)
end

---Quote `lines` as Markdown, in a fence that nothing inside can close.
---@param lines string[]
---@param filetype string
---@return string[]
local function fence(lines, filetype)
  local longest = 2
  for _, line in ipairs(lines) do
    for run in line:gmatch("`+") do
      longest = math.max(longest, #run)
    end
  end
  local marks = ("`"):rep(longest + 1)
  local out = { marks .. filetype }
  vim.list_extend(out, lines)
  out[#out + 1] = marks
  return out
end

---The text of line `lnum` from virtual column `left` through the end.
---@param lnum integer
---@param left integer
---@return string
local function rest_of_row(lnum, left)
  local text = vim.fn.getline(lnum)
  if vim.fn.strdisplaywidth(text) < left then
    return ""
  end
  local col = vim.fn.virtcol2col(0, lnum, left)
  local cells = vim.fn.virtcol({ lnum, col }, true)
  if cells[1] == left then
    return text:sub(col)
  end
  -- The block starts inside a wide character, such as a tab: like `getregion()`,
  -- stand in for its selected cells with spaces.
  local next_col = vim.str_utf_end(text, col) + col + 1
  return (" "):rep(cells[2] - left + 1) .. text:sub(next_col)
end

---The active visual selection as message lines, headed by where it is when it
---is in a diff window. Must be called in visual mode.
---@param view table? # The current diffview view.
---@return string[]? # `nil` when the window stands in for content that is not shown.
function M.message(view)
  local from, to = vim.fn.getpos("v"), vim.fn.getpos(".")
  local mode = vim.fn.mode()
  local lines = vim.fn.getregion(from, to, { type = mode })
  -- A selection never leaves out its first line, though an exclusive one can
  -- leave out its last.
  local first = math.min(from[2], to[2])
  local last = first + #lines - 1
  -- `getpos()` drops that a block made with `$` reaches the end of every line.
  if mode == "\22" and vim.fn.winsaveview().curswant == vim.v.maxcol then
    local left = math.min(
      vim.fn.virtcol({ from[2], from[3], from[4] }, true)[1],
      vim.fn.virtcol({ to[2], to[3], to[4] }, true)[1]
    )
    lines = {}
    for lnum = first, last do
      lines[#lines + 1] = rest_of_row(lnum, left)
    end
  end
  local win = diff_window(view, vim.api.nvim_get_current_win())
  if not win then
    return lines
  end
  if win:is_nulled() then
    return nil
  end

  local message = { describe_location(win:diff_buf_ctx(), first, last, vim.bo.modified) }
  return vim.list_extend(message, fence(lines, vim.bo.filetype))
end

return M
