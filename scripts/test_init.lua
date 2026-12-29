local M = {}

function M.root(root)
  local f = debug.getinfo(1, "S").source:sub(2)
  return vim.fn.fnamemodify(f, ":p:h:h") .. "/" .. (root or "")
end

---Clone a plugin into the test packpath on first use.
---@param plugin string # GitHub `owner/repo`.
---@param kind? "start"|"opt" # `opt` keeps it off the runtimepath.
---@return string dir
function M.load(plugin, kind)
  local name = plugin:match(".*/(.*)")
  local package_root = M.root((".tests/site/pack/deps/%s/"):format(kind or "start"))
  if not vim.loop.fs_stat(package_root .. name) then
    print("Installing " .. plugin)
    vim.fn.mkdir(package_root, "p")
    vim.fn.system({
      "git",
      "clone",
      "--depth=1",
      "https://github.com/" .. plugin .. ".git",
      package_root .. "/" .. name,
    })
  end
  return package_root .. name
end

function M.setup()
  vim.g.loaded_netrw = 1
  vim.g.loaded_netrwPlugin = 1
  vim.cmd([[set runtimepath=$VIMRUNTIME]])
  -- Swap files serve no purpose in the headless runner and the lazy mkdir
  -- for `XDG_STATE_HOME` can race other state writes under parallel tests.
  vim.opt.swapfile = false
  vim.opt.shadafile = "NONE"
  vim.opt.runtimepath:append(M.root())
  vim.opt.packpath = { M.root(".tests/site") }
  M.load("nvim-lua/plenary.nvim")
  -- The specs stub most of diffview+, and load single modules from here.
  vim.g.diffview_plus_test_root = M.load("dlyongemallo/diffview-plus.nvim", "opt")
  vim.env.XDG_CONFIG_HOME = M.root(".tests/config")
  vim.env.XDG_DATA_HOME = M.root(".tests/data")
  vim.env.XDG_STATE_HOME = M.root(".tests/state")
  vim.env.XDG_CACHE_HOME = M.root(".tests/cache")
end

M.setup()
