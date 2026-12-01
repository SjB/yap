-- mini.test entry point for the yap Lua suite.
--
--   tests/run.sh                                     -- Go tests + this
--   nvim --headless -u NONE -l tests/minitest.lua    -- Lua suite only
--   YAP_TEST_FILTER=winbar nvim --headless -u NONE -l tests/minitest.lua
--
-- Every case in tests/suite.lua runs its tests/<name>.lua script in a fresh
-- child Neovim with an isolated $HOME, so the suite reports one result per
-- test file, a failing case prints the assertion that failed plus the session
-- home it was looking at, and the run exits non-zero if any case fails.
--
-- mini.nvim is not vendored: point YAP_MINI_NVIM at a checkout (tests/run.sh
-- resolves one from nixpkgs) or install it on the runtimepath yourself.
local TESTS = vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":h")

local mini = vim.env.YAP_MINI_NVIM
if mini and mini ~= "" then
  vim.opt.rtp:prepend(mini)
end
local ok, MiniTest = pcall(require, "mini.test")
if not ok then
  error("mini.test is not on the runtimepath; set YAP_MINI_NVIM to a mini.nvim checkout", 0)
end
MiniTest.setup()

MiniTest.run({
  collect = {
    find_files = function()
      return { TESTS .. "/suite.lua" }
    end,
  },
  -- Each in-flight child gets its own result, even after an earlier failure.
  execute = { stop_on_error = false },
})
