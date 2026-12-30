---Review threads on disk. They are kept outside the worktree, so that neither
---`git clean` nor removing the worktree loses them.
local uv = vim.uv

local M = {}

local VERSION = 1
local LOCK_WAIT_MS = 2000
local ID_CHARS = "abcdefghijkmnpqrstuvwxyz23456789"

---@class DiffviewPlusAgents.Message
---@field id? string # Set by the store.
---@field author string # `user`, or the name of the agent.
---@field body string
---@field type? "question"|"change" # What a user message asks for.
---@field state? "draft"|"sent" # Of a user message.
---@field reply_to? string # The message that an agent answers.
---@field status? "answered"|"addressed"|"declined" # As reported by the agent.

---@class DiffviewPlusAgents.Thread
---@field version? integer # Set by the store, as is `id`.
---@field id? string
---@field range? DiffviewPlusAgents.Range
---@field anchor? DiffviewPlusAgents.Anchor # `nil` for a comment on the whole review.
---@field session? string
---@field resolved boolean
---@field messages DiffviewPlusAgents.Message[]
---@field last_message? integer # Number of the newest message ever, so that no id is reused.

---@class DiffviewPlusAgents.Store
---@field dir string
local Store = {}
Store.__index = Store

---@param path string
---@return string? data
---@return string? err
local function read_file(path)
  local fd, err = io.open(path, "rb")
  if not fd then
    return nil, err
  end
  local data, read_err = fd:read("*a")
  fd:close()
  return data, read_err
end

---Replace `path` as a whole, so that no reader sees part of the data.
---@param path string
---@param data string
---@return boolean? ok
---@return string? err
local function write_file(path, data)
  local made, mkdir_err = pcall(vim.fn.mkdir, vim.fs.dirname(path), "p", tonumber("700", 8))
  if not made then
    return nil, tostring(mkdir_err)
  end
  local tmp = ("%s.%d-%d.tmp"):format(path, uv.os_getpid(), uv.hrtime())
  local fd, err = uv.fs_open(tmp, "wx", tonumber("600", 8))
  if not fd then
    return nil, err
  end
  local written, ok = 0, true
  while ok and written < #data do
    local n
    n, err = uv.fs_write(fd, data:sub(written + 1), -1)
    ok = n ~= nil
    written = written + (n or 0)
  end
  if ok then
    ok, err = uv.fs_fsync(fd)
  end
  local closed, close_err = uv.fs_close(fd)
  if ok and not closed then
    ok, err = nil, close_err
  end
  if ok then
    ok, err = uv.fs_rename(tmp, path)
  end
  if not ok then
    uv.fs_unlink(tmp)
    return nil, err
  end
  return true
end

---@param text string
---@return string
local function digest(text)
  -- Neovim 0.11 and older cannot hash a string which has a NUL.
  return vim.fn.sha256(vim.base64.encode(text))
end

local has_flock, ffi = pcall(function()
  local ffi = require("ffi")
  ffi.cdef("int flock(int fd, int operation);")
  return ffi.C.flock and ffi
end)

---Lock an open file until it is closed, which the system also does in a crash.
---@param fd integer
---@return "locked"|"busy"|"unsupported"
local function try_flock(fd)
  if not has_flock then
    return "unsupported"
  end
  local LOCK_EX_NB = 2 + 4
  if ffi.C.flock(fd, LOCK_EX_NB) == 0 then
    return "locked"
  end
  local _, name = uv.translate_sys_error(ffi.errno())
  return (name == "EAGAIN" or name == "EINTR") and "busy" or "unsupported"
end

---@return string
local function random_id()
  return (
    uv.random(4):gsub(".", function(c)
      local i = c:byte() % #ID_CHARS + 1
      return ID_CHARS:sub(i, i)
    end)
  )
end

---A readable directory name which is unique to `path`.
---@param path string
---@return string
local function dir_name(path)
  path = vim.fs.normalize(uv.fs_realpath(path) or path)
  local name = vim.fs.basename(path)
  if name:sub(1, 1) == "." then
    -- Such as `.git`, which says nothing about the repository.
    name = vim.fs.basename(vim.fs.dirname(path))
  end
  return ("%s-%s"):format(name:gsub("[^%w._-]", "_"), digest(path):sub(1, 12))
end

---The directory that all worktrees of a repository share.
---@param dir string
---@return string
local function common_dir(dir)
  local common = read_file(dir .. "/commondir")
  common = common and vim.trim(common) or ""
  if common == "" then
    return dir
  end
  local absolute = common:sub(1, 1) == "/" or common:match("^%a:[/\\]")
  return absolute and common or (dir .. "/" .. common)
end

---@param hash any
---@return boolean
local function is_digest(hash)
  return type(hash) == "string" and #hash == 64 and hash:match("^%x+$") ~= nil
end

---@param anchor any
---@return boolean
local function is_anchor(anchor)
  if
    type(anchor) ~= "table"
    or type(anchor.path) ~= "string"
    or not (anchor.side == "old" or anchor.side == "new")
    or not is_digest(anchor.snapshot)
  then
    return false
  end
  local lines = anchor.lines
  return lines == nil
    or (
      type(lines) == "table"
      and type(lines[1]) == "number"
      and type(lines[2]) == "number"
      and 1 <= lines[1]
      and lines[1] <= lines[2]
    )
end

---@param message any
---@return boolean
local function is_message(message)
  return type(message) == "table"
    and type(message.id) == "string"
    and type(message.author) == "string"
    and type(message.body) == "string"
end

---@param thread any
---@param id string
---@return string? err
local function check(thread, id)
  if type(thread) ~= "table" or type(thread.version) ~= "number" then
    return "not a review thread"
  elseif thread.version > VERSION then
    return "written by a newer version of diffview-plus-agents.nvim"
  elseif
    thread.id ~= id
    or type(thread.last_message) ~= "number"
    or not vim.islist(thread.messages)
    or not vim.iter(thread.messages):all(is_message)
    or not (thread.anchor == nil or is_anchor(thread.anchor))
  then
    return "not a valid review thread"
  end
end

---The threads of one worktree.
---@param ctx { toplevel: string, dir?: string } # As in a diffview adapter's `ctx`.
---@param root? string
---@return DiffviewPlusAgents.Store
function M.open(ctx, root)
  root = root or (vim.fn.stdpath("data") .. "/diffview-plus-agents")
  local repo = common_dir(ctx.dir or ctx.toplevel)
  return setmetatable({
    dir = table.concat({ root, dir_name(repo), dir_name(ctx.toplevel) }, "/"),
  }, Store)
end

---@param id string
---@return string
function Store:_thread_path(id)
  assert(id:match("^%w+$"), "invalid thread id")
  return ("%s/threads/%s.json"):format(self.dir, id)
end

---@param hash string
---@return string
function Store:_snapshot_path(hash)
  assert(is_digest(hash), "invalid snapshot name")
  return ("%s/snapshots/%s"):format(self.dir, hash)
end

---Run `fn` while no other Neovim changes this store. Where files cannot be
---locked, e.g., on Windows and some network drives, run it all the same.
---@generic T
---@param fn fun(locked: boolean): T?, string?
---@return T? result
---@return string? err
function Store:_locked(fn)
  local made, mkdir_err = pcall(vim.fn.mkdir, self.dir, "p", tonumber("700", 8))
  if not made then
    return nil, tostring(mkdir_err)
  end
  local fd, open_err = uv.fs_open(self.dir .. "/lock", "a", tonumber("600", 8))
  if not fd then
    return nil, open_err
  end
  local deadline = uv.hrtime() + LOCK_WAIT_MS * 1e6
  local lock = try_flock(fd)
  while lock == "busy" do
    if uv.hrtime() > deadline then
      uv.fs_close(fd)
      return nil, "The review threads are in use by another Neovim."
    end
    uv.sleep(5)
    lock = try_flock(fd)
  end
  local ok, result, err = pcall(fn, lock == "locked")
  uv.fs_close(fd)
  if not ok then
    error(result, 0)
  end
  return result, err
end

---@param id string
---@param thread DiffviewPlusAgents.Thread
---@param snapshot? string # To save along with a new thread.
---@return DiffviewPlusAgents.Thread? thread
---@return string? err
function Store:_write(id, thread, snapshot)
  local path = self:_thread_path(id)
  local invalid = check(thread, id)
  if invalid then
    return nil, ("%s: %s"):format(path, invalid)
  end
  if snapshot then
    local snapshot_path = self:_snapshot_path(thread.anchor.snapshot)
    -- Threads on the same text share a snapshot.
    if not uv.fs_stat(snapshot_path) then
      local ok, err = write_file(snapshot_path, snapshot)
      if not ok then
        return nil, err
      end
    end
  end
  local ok, err = write_file(path, vim.json.encode(thread))
  if not ok then
    return nil, err
  end
  return thread
end

---@param id string
---@return DiffviewPlusAgents.Thread? thread
---@return string? err
function Store:get(id)
  local path = self:_thread_path(id)
  local data, err = read_file(path)
  if not data then
    return nil, err
  end
  local ok, thread = pcall(vim.json.decode, data, { luanil = { object = true } })
  err = not ok and "not valid JSON" or check(thread, id)
  if err then
    return nil, ("%s: %s"):format(path, err)
  end
  return thread
end

---@return DiffviewPlusAgents.Thread[] threads # In order of their id.
---@return string[] errors # Empty only if `threads` has every thread.
function Store:list()
  local threads, errors = {}, {}
  local dir = self.dir .. "/threads"
  -- `vim.fs.dir()` would hide an error.
  local scan, scan_err, scan_code = uv.fs_scandir(dir)
  if not scan then
    return threads, scan_code ~= "ENOENT" and { scan_err } or errors
  end
  for name in uv.fs_scandir_next, scan do
    local id = name:match("^(%w+)%.json$")
    if id then
      local thread, err = self:get(id)
      if thread then
        threads[#threads + 1] = thread
      else
        local _, _, code = uv.fs_stat(dir .. "/" .. name)
        -- Another Neovim may have deleted it meanwhile.
        if code ~= "ENOENT" then
          errors[#errors + 1] = err
        end
      end
    elseif name:match("%.json$") then
      errors[#errors + 1] = ("%s/%s: not named as a review thread"):format(dir, name)
    end
  end
  table.sort(threads, function(a, b)
    return a.id < b.id
  end)
  return threads, errors
end

---Save a new thread.
---@param thread DiffviewPlusAgents.Thread
---@param snapshot? string # The text that `thread.anchor` refers to.
---@return DiffviewPlusAgents.Thread? thread # A copy with its ids filled in.
---@return string? err
function Store:create(thread, snapshot)
  thread = vim.deepcopy(thread)
  thread.version = VERSION
  thread.last_message = #thread.messages
  for i, message in ipairs(thread.messages) do
    message.id = "m" .. i
  end
  if thread.anchor then
    assert(snapshot, "an anchor needs a snapshot")
    thread.anchor.snapshot = digest(snapshot)
  end
  return self:_locked(function()
    repeat
      thread.id = random_id()
    until not uv.fs_stat(self:_thread_path(thread.id))
    return self:_write(thread.id, thread, thread.anchor and snapshot)
  end)
end

---Change a thread as it is on disk now, which another Neovim may have changed.
---@param id string
---@param change fun(thread: DiffviewPlusAgents.Thread) # Must not use the store.
---@return DiffviewPlusAgents.Thread? thread
---@return string? err
function Store:update(id, change)
  return self:_locked(function()
    local thread, err = self:get(id)
    if not thread then
      return nil, err
    end
    change(thread)
    return self:_write(id, thread)
  end)
end

---@param id string
---@param message DiffviewPlusAgents.Message
---@return DiffviewPlusAgents.Thread? thread
---@return string? err
function Store:add_message(id, message)
  return self:update(id, function(thread)
    thread.last_message = thread.last_message + 1
    message = vim.deepcopy(message)
    message.id = "m" .. thread.last_message
    table.insert(thread.messages, message)
  end)
end

---@param id string
---@return boolean? ok
---@return string? err
function Store:delete(id)
  return self:_locked(function(locked)
    local ok, err = uv.fs_unlink(self:_thread_path(id))
    if not ok then
      return nil, err
    end
    if locked then
      -- Otherwise, a thread that another Neovim is saving could lose its snapshot.
      self:_prune_snapshots()
    end
    return true
  end)
end

---The text that a thread was made on.
---@param thread DiffviewPlusAgents.Thread
---@return string? text
---@return string? err
function Store:snapshot(thread)
  if not thread.anchor then
    return nil, "This thread is not about a file."
  end
  return read_file(self:_snapshot_path(thread.anchor.snapshot))
end

---Remove the snapshots that no thread refers to. The store must be locked.
function Store:_prune_snapshots()
  local threads, errors = self:list()
  if #errors > 0 then
    -- What these refer to is not known.
    return
  end
  local used = {}
  for _, thread in ipairs(threads) do
    if thread.anchor then
      used[thread.anchor.snapshot] = true
    end
  end
  for name in vim.fs.dir(self.dir .. "/snapshots") do
    if not used[name] then
      uv.fs_unlink(self.dir .. "/snapshots/" .. name)
    end
  end
end

return M
