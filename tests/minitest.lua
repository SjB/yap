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
