local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })

local buf = yap.new()
local path = vim.b[buf].yap_path
assert(path and vim.fn.filereadable(path) == 1, "session not saved")

local before = vim.fn.readfile(path)
assert(vim.uv.fs_utime(path, 1000, 2000), "could not pin the file mtime")

vim.cmd("enew") -- the clean session leaves its last window

local st = vim.uv.fs_stat(path)
assert(st and st.mtime.sec == 2000, "clean hide rewrote the file: mtime " .. tostring(st and st.mtime.sec))
assert(vim.deep_equal(before, vim.fn.readfile(path)), "clean hide changed the file contents")

print("OK hide clean")
