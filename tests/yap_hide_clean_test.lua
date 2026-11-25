-- Hiding a clean session must not rewrite its transcript. The hide-save
-- exists only to persist unsaved text (see yap_hide_save_test.lua); a clean
-- buffer used to be re-written anyway, which re-stamped `updated_at` and
-- bumped the file mtime — so merely opening or closing a session reordered
-- the picker. Pin the mtime and assert a clean hide leaves the file alone.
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
