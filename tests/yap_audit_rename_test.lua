-- yap-test: mock_write
-- Renaming a session means renaming its directory: the audit log and notes
-- move with the directory (they live inside it), while the display name comes
-- from the transcript filename (the title), not the directory name.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })

local buf = yap.new()
yap.send()
th.wait_until(function()
  return th.lines(buf):match("File written%.") ~= nil
end, "first send did not complete", 10000, 100)
vim.wait(300) -- let the turn-end save and description settle

local paths = require("harness.path")
local old = vim.b[buf].yap_path
local old_dir = vim.fn.fnamemodify(old, ":h")
assert(vim.fn.filereadable(paths.audit_path(buf)) == 1, "audit log not written")

-- Give the session a title by renaming its transcript (the filename is the
-- title).
vim.cmd("file my-titled-session.md")
require("harness.session").save(buf)

-- Close the buffer so no later save re-points it at the stale path.
vim.cmd("bwipeout!")

-- Rename the session directory; the title comes from the filename, not the
-- directory name.
local project = vim.fn.fnamemodify(old, ":h:h")
local new_dir = project .. "/renamed-session"
assert(vim.fn.rename(old_dir, new_dir) == 0, "directory rename failed")
local new = new_dir .. "/my-titled-session.md"
assert(vim.fn.filereadable(new) == 1, "renamed transcript missing after directory rename")

-- The audit log and notes move with the directory.
assert(vim.fn.filereadable(new_dir .. "/audit.jsonl") == 1, "audit log did not follow the directory")
assert(vim.fn.filereadable(old_dir .. "/audit.jsonl") == 0, "old audit log left behind")

-- History shows the session under its filename title, not the directory name.
local found
for _, item in ipairs(require("harness.session").list()) do
  if item.path == new then
    found = item
  end
end
assert(found and found.text == "my-titled-session", "titled session missing or mislabeled: " .. vim.inspect(found))

print("OK audit-rename")
