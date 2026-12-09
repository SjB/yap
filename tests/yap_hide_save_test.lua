local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })

local buf = yap.new()
local path = vim.b[buf].yap_path
assert(path and vim.fn.filereadable(path) == 1, "session not saved")

vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "typed text" })
vim.bo[buf].modified = false -- simulate text that diverges from the file on disk

vim.cmd("enew") -- the session leaves its last window: BufHidden must save it
local disk = vim.fn.readfile(path)
assert(vim.tbl_contains(disk, "typed text"), "hiding the session did not persist its text")

vim.api.nvim_set_current_buf(buf)
local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
assert(vim.tbl_contains(lines, "typed text"), "re-entering the session lost the typed text")

print("OK hide save")
