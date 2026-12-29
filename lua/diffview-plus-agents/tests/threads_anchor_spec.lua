local anchor = require("diffview-plus-agents.threads.anchor")

local LOCAL, COMMIT, STAGE = 1, 2, 3

describe("diffview-plus-agents.threads.anchor", function()
  local original_rev = package.loaded["diffview.vcs.rev"]
  local original_api = package.loaded["diffview.api"]

  before_each(function()
    package.loaded["diffview.vcs.rev"] = {
      RevType = { "LOCAL", "COMMIT", "STAGE", LOCAL = LOCAL, COMMIT = COMMIT, STAGE = STAGE },
    }
    package.loaded["diffview.api"] = {
      line_map = dofile(vim.g.diffview_plus_test_root .. "/lua/diffview/line_map.lua"),
    }
  end)

  after_each(function()
    package.loaded["diffview.vcs.rev"] = original_rev
    package.loaded["diffview.api"] = original_api
  end)

  describe("capture", function()
    local git_dir

    ---@param opts { layout?: string, symbol?: string, rev?: table, revs?: table, toplevel?: string|false, nulled?: boolean, kind?: string, substituted?: boolean }
    local function view_of(opts)
      local rev = opts.rev or { type = LOCAL }
      local symbol = opts.symbol or "b"
      local win = {
        id = vim.api.nvim_get_current_win(),
        file = { rev = rev, kind = opts.kind or "working", adapter = { ctx = { dir = git_dir } } },
        is_nulled = function()
          return opts.nulled or false
        end,
        diff_buf_ctx = function()
          return {
            symbol = symbol,
            layout_name = opts.layout or "diff2_horizontal",
            rev = { type = ({ "LOCAL", "COMMIT", "STAGE" })[rev.type] },
            path = symbol == "a" and "old.lua" or "new.lua",
            toplevel = opts.toplevel == nil and "/repo" or opts.toplevel or nil,
          }
        end,
      }
      return {
        cur_layout = {
          symbols = { symbol },
          [symbol] = win,
          _b_substituted = opts.substituted or false,
        },
        cur_entry = { revs = opts.revs or { a = { type = COMMIT, commit = "abc" }, b = rev } },
      }
    end

    local function capture(opts, ...)
      return anchor.capture(view_of(opts), vim.api.nvim_get_current_win(), ...)
    end

    before_each(function()
      git_dir = vim.fn.tempname()
      vim.fn.mkdir(git_dir)
      vim.fn.writefile({ "ref: refs/heads/my/feature" }, git_dir .. "/HEAD")
      vim.cmd.enew()
      vim.api.nvim_buf_set_lines(0, 0, -1, false, { "one", "t\0wo", "three" })
    end)

    after_each(function()
      vim.cmd("bwipeout!")
      vim.fn.delete(git_dir, "rf")
    end)

    it("takes the lines, the sides, and the whole text of the buffer", function()
      assert.same({
        anchor = { path = "new.lua", side = "new", lines = { 2, 3 } },
        range = { left = "abc", right = "worktree", branch = "my/feature" },
        snapshot = "one\nt\0wo\nthree\n",
      }, capture({}, 2, 3))
    end)

    it("takes the path of the old side", function()
      local index = { type = STAGE, stage = 0 }
      local got = assert(
        capture({ symbol = "a", rev = index, revs = { a = index, b = { type = LOCAL } } }, 1)
      )
      assert.same({ path = "old.lua", side = "old", lines = { 1, 1 } }, got.anchor)
      assert.equals("index", got.range.left)
      assert.equals("worktree", got.range.right)
    end)

    it("knows the old side of a layout that does not show it", function()
      local got = assert(capture({ layout = "diff1_inline" }))
      assert.equals("new", got.anchor.side)
      assert.is_nil(got.anchor.lines)
      assert.equals("abc", got.range.left)
    end)

    it("takes the old side of a deleted file shown on its own", function()
      local parent = { type = COMMIT, commit = "abc" }
      local got = assert(capture({
        layout = "diff1_raw",
        substituted = true,
        rev = parent,
        revs = { a = parent, b = { type = LOCAL } },
      }, 1))
      assert.equals("old", got.anchor.side)
      assert.equals("abc", got.range.left)
      assert.equals("worktree", got.range.right)
    end)

    it("has no branch on a detached `HEAD`", function()
      vim.fn.writefile({ ("ab"):rep(20) }, git_dir .. "/HEAD")
      assert.is_nil(assert(capture({}, 1)).range.branch)
    end)

    it("takes only the working tree in a merge", function()
      for _, layout in ipairs({ "diff3_mixed", "diff1_plain" }) do
        local got = assert(capture({ layout = layout, kind = "conflicting" }, 1))
        assert.equals("new", got.anchor.side)
        assert.is_nil(got.range.left)
        assert.equals("worktree", got.range.right)
      end
      local stage = { type = STAGE, stage = 2 }
      local got, err =
        capture({ layout = "diff3_mixed", kind = "conflicting", symbol = "a", rev = stage }, 1)
      assert.is_nil(got)
      assert.is_string(err)
    end)

    it("refuses lines that are not there", function()
      for _, lines in ipairs({ { 3, 2 }, { 0, 1 }, { 3, 4 }, { 4 }, { nil, 2 } }) do
        local got, err = capture({}, lines[1], lines[2])
        assert.is_nil(got)
        assert.is_string(err)
      end
    end)

    it("refuses where there is no code or repository", function()
      for _, opts in ipairs({ { nulled = true }, { toplevel = false } }) do
        local got, err = capture(opts, 1)
        assert.is_nil(got)
        assert.is_string(err)
      end
      assert.is_nil((anchor.capture(nil, vim.api.nvim_get_current_win(), 1)))
    end)
  end)

  describe("locate", function()
    local BASE = { "a", "local x = foo(1)", "b", "c", "d", "e" }

    local function locate(first, last, to, from)
      local snapshot = table.concat(from or BASE, "\n") .. "\n"
      local lines = first and { first, last }
      local found = anchor.locate({ path = "p", side = "new", lines = lines }, snapshot, to)
      return found.state, found.lines
    end

    local function check(state, lines, ...)
      assert.same({ state, lines }, { locate(...) })
    end

    it("stays put when nothing changed", function()
      check("current", { 2, 3 }, 2, 3, BASE)
      check("current", nil, nil, nil, BASE)
    end)

    it("moves with changes elsewhere", function()
      check("current", { 4, 5 }, 2, 3, { "0", "1", "a", BASE[2], "b", "c", "d", "e" })
      check("current", { 3, 4 }, 4, 5, { "a", BASE[2], "c", "d", "e" })
      check("current", { 2, 3 }, 2, 3, { "a", BASE[2], "b", "new", "c", "d" })
      check("current", { 2, 3 }, 1, 2, { "new", "a", BASE[2], "b", "c", "d", "e" })
    end)

    it("stays at rewritten lines", function()
      check("changed", { 3, 3 }, 2, 2, { "a", "new", "local x = foo(2)", "b", "c", "d", "e" })
      check("changed", { 2, 4 }, 2, 3, { "a", BASE[2], "new", "b", "c", "d", "e" })
      check("changed", { 2, 2 }, 2, 3, { "a", BASE[2], "c", "d", "e" })
      check("changed", { 2, 2 }, 2, 3, { "a", "b", "c", "d", "e" })
      check("changed", { 1, 1 }, 1, 6, { "z" })
    end)

    it("settles for what replaced the hunk when a line has no counterpart", function()
      check("changed", { 2, 2 }, 3, 3, { "a", "q", "b" }, { "a", "x", "y", "z", "b" })
    end)

    it("stays next to deleted lines, within the file", function()
      check("changed", { 1, 1 }, 2, 3, { "a", "c", "d", "e" })
      check("changed", { 1, 1 }, 1, 2, { "b", "c", "d", "e" })
      check("changed", { 4, 4 }, 5, 6, { "a", BASE[2], "b", "c" })
      check("changed", { 1, 1 }, 2, 3, {})
    end)

    it("is current again when the change is undone", function()
      local text = vim.deepcopy(BASE)
      text[2] = "rewritten"
      assert.equals("changed", (locate(2, 2, text)))
      check("current", { 2, 2 }, 2, 2, BASE)
    end)

    it("compares a whole file by its text", function()
      check("changed", nil, nil, nil, { "a" })
    end)

    it("takes an empty file for a blank line", function()
      check("current", { 1, 1 }, 1, 1, {}, { "" })
      check("current", { 1, 1 }, 1, 1, { "" }, {})
      check("changed", { 1, 1 }, 1, 1, { "a" }, {})
    end)

    it("is lost with its file", function()
      check("lost", nil, 2, 3, nil)
    end)

    it("agrees with following each line that is left", function()
      math.randomseed(1)
      for _ = 1, 500 do
        -- Lines are unique, so where each one went is known.
        local from, to, where = {}, {}, {}
        for i = 1, 12 do
          from[i] = ("line %d %s"):format(i, vim.fn.sha256(tostring(i)))
          local dice = math.random(8)
          if dice == 1 then
            to[#to + 1] = "added " .. math.random(1e6)
          end
          if dice ~= 2 then
            to[#to + 1] = from[i]
            where[i] = #to
          end
        end
        local first = math.random(12)
        local last = math.random(first, 12)
        local state, lines = locate(first, last, to, from)
        local intact = where[first] ~= nil
        for i = first + 1, last do
          intact = intact and where[i] == where[i - 1] + 1
        end
        assert.equals(intact and "current" or "changed", state)
        if where[first] then
          assert.equals(where[first], lines[1])
        end
        if where[last] then
          assert.equals(where[last], lines[2])
        end
        assert.is_true(1 <= lines[1] and lines[1] <= lines[2] and lines[2] <= #to)
      end
    end)
  end)
end)
