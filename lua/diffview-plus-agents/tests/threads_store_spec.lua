local store = require("diffview-plus-agents.threads.store")

describe("diffview-plus-agents.threads.store", function()
  local root, threads

  local function write(path, text)
    vim.fn.mkdir(vim.fs.dirname(path), "p")
    local fd = assert(io.open(path, "wb"))
    fd:write(text)
    fd:close()
  end

  local function thread(extra)
    return vim.tbl_extend("force", {
      resolved = false,
      messages = { { author = "user", type = "question", state = "sent", body = "Why?" } },
    }, extra or {})
  end

  local function anchored()
    return thread({ anchor = { path = "a.lua", side = "new", lines = { 1, 2 } } })
  end

  local function snapshots()
    return vim.fn.glob(threads.dir .. "/snapshots/*", true, true)
  end

  before_each(function()
    root = vim.fn.tempname()
    threads = store.open({ toplevel = "/src/foo", dir = "/src/foo/.git" }, root)
  end)

  after_each(function()
    vim.fn.delete(root, "rf")
  end)

  it("saves a thread with its snapshot", function()
    local text = "one\n\0two\n"
    local saved = assert(threads:create(anchored(), text))
    assert.equals("m1", saved.messages[1].id)
    local read = assert(threads:get(saved.id))
    assert.same(saved, read)
    assert.equals(text, threads:snapshot(read))
  end)

  it("saves a thread without an anchor, or any messages", function()
    local saved = assert(threads:create(thread({ messages = {} })))
    assert.equals(
      "m1",
      assert(threads:add_message(saved.id, { author = "user", body = "Hi" })).messages[1].id
    )
    assert.is_nil(threads:get(saved.id).anchor)
  end)

  it("keeps its files private", function()
    local saved = assert(threads:create(anchored(), "one\n"))
    for _, path in ipairs({ threads:_thread_path(saved.id), snapshots()[1] }) do
      assert.equals("rw-------", vim.fn.getfperm(path))
    end
    assert.equals("rwx------", vim.fn.getfperm(threads.dir))
  end)

  it("keeps the fields that it does not know", function()
    local saved = assert(threads:create(thread({ future = { 1, 2 } })))
    threads:update(saved.id, function(t)
      t.resolved = true
    end)
    local read = threads:get(saved.id)
    assert.is_true(read.resolved)
    assert.same({ 1, 2 }, read.future)
  end)

  it("does not reuse the id of a message", function()
    local saved = assert(threads:create(thread()))
    threads:add_message(saved.id, { author = "claude", reply_to = "m1", body = "Because." })
    threads:update(saved.id, function(t)
      t.messages = {}
    end)
    local updated = assert(threads:add_message(saved.id, { author = "user", body = "Thanks." }))
    assert.equals("m3", updated.messages[1].id)
  end)

  it("lists the threads, and the errors of those it cannot read", function()
    assert.same({ {}, {} }, { threads:list() })
    local saved = assert(threads:create(thread()))
    write(threads.dir .. "/threads/bad.json", "{")
    write(threads.dir .. "/threads/list.json", "[]")
    write(threads.dir .. "/threads/x.json.1-2.tmp", "{")
    write(threads.dir .. "/threads/new.json", '{"version":2,"id":"new","messages":[]}')
    local found, errors = threads:list()
    assert.same({ saved }, found)
    assert.equals(3, #errors)
  end)

  it("reports a thread with malformed parts", function()
    local saved = assert(threads:create(anchored(), "one\n"))
    local path = threads:_thread_path(saved.id)
    for _, break_it in ipairs({
      function(t)
        t.messages[1].id = nil
      end,
      function(t)
        t.anchor.snapshot = nil
      end,
      function(t)
        t.anchor.snapshot = "../x"
      end,
      function(t)
        t.anchor.lines = { 2, 1 }
      end,
      function(t)
        t.last_message = nil
      end,
    }) do
      local broken = vim.deepcopy(saved)
      break_it(broken)
      write(path, vim.json.encode(broken))
      local got, err = threads:get(saved.id)
      assert.is_nil(got)
      assert.truthy(err:find("not a valid", 1, true))
    end
  end)

  it("does not save a thread that it could not read back", function()
    local bad = anchored()
    bad.anchor.lines = { 2, 1 }
    local created, create_err = threads:create(bad, "one\n")
    assert.is_nil(created)
    assert.truthy(create_err:find("not a valid", 1, true))
    assert.equals(0, #snapshots())

    local saved = assert(threads:create(thread()))
    local updated, update_err = threads:update(saved.id, function(t)
      t.id = "other"
    end)
    assert.is_nil(updated)
    assert.truthy(update_err:find("not a valid", 1, true))
    assert.same({ { saved }, {} }, { threads:list() })
  end)

  it("does not report a thread that is deleted while listing", function()
    local saved = assert(threads:create(thread()))
    local get = threads.get
    threads.get = function(self, id)
      vim.uv.fs_unlink(self:_thread_path(id))
      return get(self, id)
    end
    local found, errors = threads:list()
    threads.get = nil
    assert.same({ {}, {} }, { found, errors })
    assert.is_nil(threads:get(saved.id))
  end)

  it("has no snapshot for a thread without an anchor", function()
    local text, err = threads:snapshot(assert(threads:create(thread())))
    assert.is_nil(text)
    assert.is_string(err)
  end)

  it("keeps every message that several Neovims add at once", function()
    local saved = assert(threads:create(thread({ messages = {} })))
    local script = root .. "/add.lua"
    write(
      script,
      ([[
        vim.opt.runtimepath:append(%q)
        local threads = require("diffview-plus-agents.threads.store").open(
          { toplevel = "/src/foo", dir = "/src/foo/.git" }, %q)
        for i = 1, 20 do
          assert(threads:add_message(%q, { author = "user", body = tostring(i) }))
        end
      ]]):format(vim.fn.getcwd(), root, saved.id)
    )
    local jobs = {}
    for i = 1, 4 do
      jobs[i] = vim.system({ vim.v.progpath, "--clean", "--headless", "-l", script })
    end
    for _, job in ipairs(jobs) do
      local result = job:wait(20000)
      assert.equals(0, result.code, result.stderr)
    end
    local ids = {}
    for _, message in ipairs(assert(threads:get(saved.id)).messages) do
      ids[message.id] = true
    end
    assert.equals(80, vim.tbl_count(ids))
  end)

  it("releases its lock on an error", function()
    local saved = assert(threads:create(thread()))
    assert.has_error(function()
      threads:update(saved.id, function()
        error("oops")
      end)
    end)
    assert(threads:add_message(saved.id, { author = "user", body = "Hi" }))
  end)

  it("gives up while another Neovim holds the lock, but not once that is killed", function()
    local saved = assert(threads:create(thread()))
    local script, ready = root .. "/hold.lua", root .. "/ready"
    write(
      script,
      ([[
        vim.opt.runtimepath:append(%q)
        local threads = require("diffview-plus-agents.threads.store").open(
          { toplevel = "/src/foo", dir = "/src/foo/.git" }, %q)
        threads:_locked(function()
          vim.fn.writefile({}, %q)
          vim.uv.sleep(30000)
        end)
      ]]):format(vim.fn.getcwd(), root, ready)
    )
    local job = vim.system({ vim.v.progpath, "--clean", "--headless", "-l", script })
    local held = vim.wait(10000, function()
      return vim.uv.fs_stat(ready) ~= nil
    end)
    local updated, err = threads:add_message(saved.id, { author = "user", body = "Hi" })
    job:kill("sigkill")
    job:wait()
    assert.is_true(held)
    assert.is_nil(updated)
    assert.truthy(err:find("in use", 1, true))
    assert(threads:add_message(saved.id, { author = "user", body = "Hi" }))
  end)

  it("keeps a snapshot with a NUL apart from its encoded form", function()
    local text = "\0one\n"
    local one = assert(threads:create(anchored(), text))
    local two = assert(threads:create(anchored(), vim.base64.encode(text)))
    assert.equals(text, threads:snapshot(one))
    assert.equals(vim.base64.encode(text), threads:snapshot(two))
  end)

  it("leaves a thread of a newer version as it is", function()
    local path = threads.dir .. "/threads/new.json"
    local data = '{"version":2,"id":"new","messages":[]}'
    write(path, data)
    local updated, err = threads:add_message("new", { author = "user", body = "Hi" })
    assert.is_nil(updated)
    assert.truthy(err:find("newer version", 1, true))
    assert.equals(data, table.concat(vim.fn.readfile(path), "\n"))
  end)

  it("removes a snapshot once it is unused", function()
    local one = assert(threads:create(anchored(), "one\n"))
    local two = assert(threads:create(anchored(), "one\n"))
    assert.equals(1, #snapshots())
    assert(threads:delete(one.id))
    assert.equals(1, #snapshots())
    assert(threads:delete(two.id))
    assert.equals(0, #snapshots())
  end)

  it("removes no snapshots while a thread is unreadable", function()
    local saved = assert(threads:create(anchored(), "one\n"))
    write(threads.dir .. "/threads/bad.json", "{")
    assert(threads:delete(saved.id))
    assert.equals(1, #snapshots())
  end)

  it("removes no snapshots while the threads cannot be listed", function()
    local one = assert(threads:create(anchored(), "one\n"))
    assert(threads:create(anchored(), "two\n"))
    local scandir = vim.uv.fs_scandir
    vim.uv.fs_scandir = function(path)
      if vim.endswith(path, "/threads") then
        return nil, "EACCES: permission denied: " .. path, "EACCES"
      end
      return scandir(path)
    end
    local ok, err = pcall(function()
      assert(threads:delete(one.id))
      assert.equals(1, #select(2, threads:list()))
    end)
    vim.uv.fs_scandir = scandir
    assert(ok, err)
    assert.equals(2, #snapshots())
  end)

  it("removes no snapshots while a thread has an unknown kind of name", function()
    local saved = assert(threads:create(anchored(), "one\n"))
    write(threads.dir .. "/threads/a-b.json", "{}")
    assert(threads:delete(saved.id))
    assert.equals(1, #snapshots())
  end)

  it("works without a lock where there is none, but removes no snapshots", function()
    local fs_open = vim.uv.fs_open
    vim.uv.fs_open = function(path, ...)
      -- Locking a file that is not open fails at once.
      return vim.endswith(path, "/lock") and 999999 or fs_open(path, ...)
    end
    local start = vim.uv.hrtime()
    local ok, err = pcall(function()
      local saved = assert(threads:create(anchored(), "one\n"))
      assert(threads:add_message(saved.id, { author = "user", body = "Hi" }))
      assert(threads:delete(saved.id))
    end)
    vim.uv.fs_open = fs_open
    assert(ok, err)
    assert.is_true(vim.uv.hrtime() - start < 1e9)
    assert.equals(1, #snapshots())
  end)

  it("reports a failure to write, leaving nothing behind", function()
    write(root, "in the way")
    local saved, err = threads:create(thread())
    assert.is_nil(saved)
    assert.is_string(err)
  end)

  it("rejects an id that is a path", function()
    assert.has_error(function()
      threads:get("../x")
    end)
  end)

  it("puts the worktrees of a repository together, apart from each other", function()
    local git = root .. "/repo/.git"
    write(git .. "/worktrees/wt/commondir", "../..\n")
    vim.fn.mkdir(root .. "/wt", "p")
    local main = store.open({ toplevel = root .. "/repo", dir = git }, root)
    local linked = store.open({ toplevel = root .. "/wt", dir = git .. "/worktrees/wt" }, root)
    assert.equals(vim.fs.dirname(main.dir), vim.fs.dirname(linked.dir))
    assert.are_not.equal(main.dir, linked.dir)
    assert.truthy(vim.fs.basename(vim.fs.dirname(main.dir)):find("^repo%-%x+$"))
  end)
end)
