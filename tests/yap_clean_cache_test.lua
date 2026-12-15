local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.load()
local paths = require("harness.path")
local state = require("harness.state")
local cleaner = require("harness.session.cache")
local uv = vim.uv
local tmp = vim.fn.tempname()
vim.fn.mkdir(tmp, "p")
vim.env.XDG_CACHE_HOME = tmp .. "/cache"
yap.setup({ sessions_dir = tmp .. "/sessions", model_groups = th.MOCK })
vim.cmd("runtime plugin/yap.lua")
local old = os.time() - 31 * 86400
local function exists(path)
  return uv.fs_lstat(path) ~= nil
end
local function age(path)
  local st = assert(uv.fs_lstat(path))
  if st.type == "directory" then
    for name in vim.fs.dir(path) do
      age(path .. "/" .. name)
    end
  end
  assert(uv.fs_utime(path, old, old))
end
local function fixture(rel, marker)
  local data = paths.sessions_root() .. "/" .. rel
  local cache = paths.cache_dir_for(data)
  vim.fn.mkdir(data .. "/assets", "p")
  vim.fn.writefile({ "retained" }, data .. "/assets/keep")
  vim.fn.writefile({ "session" }, data .. "/" .. (marker or "session.md"))
  vim.fn.mkdir(cache .. "/tmp/nested", "p")
  vim.fn.writefile({ "scratch" }, cache .. "/tmp/nested/file")
  age(cache)
  return cache, data
end
local expired, data = fixture("project/25-01/01-001")
local named = fixture("project/named", "renamed.md")
local portable = fixture("project/25-01/01-002", "audit.jsonl")
local recent = fixture("project/25-01/01-003")
assert(uv.fs_utime(recent .. "/tmp/nested/file", os.time(), os.time()))
local recent_dir = fixture("project/25-01/01-004")
assert(uv.fs_utime(recent_dir .. "/tmp/nested", os.time(), os.time()))
local boundary = fixture("project/boundary")
assert(uv.fs_utime(boundary, os.time() - 30 * 86400 + 60, os.time()))
local orphan = tmp .. "/cache/yap/sessions/orphan"
vim.fn.mkdir(orphan, "p")
age(orphan)
local notes = fixture("project/notes-only", "notes.md")
local open, open_data = fixture("project/open")
local buf = vim.api.nvim_create_buf(false, true)
vim.b[buf].yap = true
vim.b[buf].yap_data_dir = open_data
vim.b[buf].yap_path = open_data .. "/session.md"
-- Hidden buffers count, not just visible windows.
state.sessions[buf] = true
local running, running_data = fixture("project/running")
local runbuf = vim.api.nvim_create_buf(false, true)
vim.b[runbuf].yap_data_dir = running_data
vim.b[runbuf].yap_path = running_data .. "/session.md"
state.running[runbuf] = {}
local edited, edited_data = fixture("project/edited")
local editbuf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_buf_set_name(editbuf, edited_data .. "/session.md")
local linked = fixture("project/linked")
assert(uv.fs_symlink(data .. "/assets", linked .. "/link"))
assert(uv.fs_utime(linked, old, old)) -- don't let a recent root hide the symlink check
local data_link, linked_data = fixture("project/data-link")
assert(uv.fs_rename(linked_data, tmp .. "/linked-data"))
assert(uv.fs_symlink(tmp .. "/linked-data", linked_data))
-- Root links and links in intermediate cache directories are not followed.
local rootlink = paths.cache_dir_for(paths.sessions_root() .. "/project/rootlink")
assert(uv.fs_symlink(data .. "/assets", rootlink))
local other = tmp .. "/outside"
vim.fn.mkdir(other, "p")
vim.fn.writefile({ "untouched" }, other .. "/keep")
assert(uv.fs_symlink(other, tmp .. "/cache/yap/sessions/alias"))
local messages = {}
local notify = vim.notify
vim.notify = function(msg)
  messages[#messages + 1] = msg
end
vim.cmd("YapCleanCache")
assert(messages[1]:find("dry run", 1, true))
assert(messages[1]:find(expired, 1, true) and messages[1]:find(named, 1, true))
assert(exists(expired) and exists(named) and exists(portable), "dry run deleted cache")
local result = assert(cleaner.clean())
assert(#result.paths == 3, vim.inspect(result))
vim.cmd("YapCleanCache!")
vim.notify = notify
assert(not exists(expired) and not exists(named) and not exists(portable))
for _, cache in ipairs({
  recent,
  recent_dir,
  boundary,
  orphan,
  notes,
  open,
  running,
  linked,
  rootlink,
  data_link,
  edited,
}) do
  assert(exists(cache), "unsafe/recent/active cache removed: " .. cache)
end
assert(exists(data .. "/session.md") and exists(data .. "/assets/keep"), "session data changed")
assert(exists(other .. "/keep"), "followed cache symlink")
assert(#assert(cleaner.clean(true)).deleted == 0, "cleanup not idempotent")
state.sessions[buf] = nil
state.running[runbuf] = nil
vim.api.nvim_buf_delete(buf, { force = true })
vim.api.nvim_buf_delete(runbuf, { force = true })
vim.api.nvim_buf_delete(editbuf, { force = true })
-- Refuse overlapping configured data/cache roots, even if they look valid.
local original_root = paths.dirs.sessions_dir
paths.dirs.sessions_dir = tmp .. "/cache/yap/sessions"
local ok, err = cleaner.clean(true)
assert(not ok and err:find("overlap"))
paths.dirs.sessions_dir = original_root
-- Refuse a symlinked root, not merely symlinked session entries.
assert(uv.fs_rename(tmp .. "/cache/yap/sessions", tmp .. "/moved"))
assert(uv.fs_symlink(tmp .. "/moved", tmp .. "/cache/yap/sessions"))
ok, err = cleaner.clean(true)
assert(not ok and err:find("symlink"))
assert(exists(open), "root symlink cleanup changed cache")
assert(vim.fn.delete(tmp, "rf") == 0)
print("OK yap clean cache")
