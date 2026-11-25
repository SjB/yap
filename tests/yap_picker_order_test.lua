-- The session picker orders rows with sessions awaiting a reply first, then
-- other open sessions, then by last activity (frontmatter `updated_at`),
-- never by the transcript's file mtime. Opening or hiding a session must not
-- move it; only a completed turn (session.touch) changes its position.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local session = require("harness.session")
local frontmatter = require("harness.model.frontmatter")
local paths = require("harness.path")
local state = require("harness.state")

-- Open sessions, distinguished by activity, plus one awaiting a reply. The
-- waiting session has the oldest activity of all three, so it can only sort
-- first because of its waiting state — not its age.
local open_old = yap.new()
local open_new = yap.new()
local open_waiting = yap.new()
frontmatter.update(open_old, { description = "open old", updated_at = "2025-01-01T00:00:00Z" })
frontmatter.update(open_new, { description = "open new", updated_at = "2025-02-01T00:00:00Z" })
frontmatter.update(open_waiting, { description = "open waiting", updated_at = "2024-12-01T00:00:00Z" })
state.awaiting[open_waiting] = true -- completed a turn, awaiting the next reply
session.save(open_old)
session.save(open_new)
session.save(open_waiting)

-- Two closed sessions written straight to disk. `closed_recent` has the
-- newest activity of all four but the oldest file mtime; `closed_stale` has
-- the oldest activity but the newest mtime — so an mtime-based sort would
-- put it first among the closed rows, not last.
local function write_closed(name, updated_at, mtime)
  local dir = paths.session_dir(vim.fn.getcwd()) .. "/" .. name
  vim.fn.mkdir(dir, "p")
  local file = dir .. "/session.md"
  vim.fn.writefile({
    "---",
    "description: " .. name,
    "model: mock",
    "provider: mock",
    "created_at: 2025-01-01T00:00:00Z",
    "updated_at: " .. updated_at,
    "---",
    "",
    "# @system",
    "",
    "sys",
  }, file)
  assert(vim.uv.fs_utime(file, 1000, mtime), "could not pin mtime for " .. name)
end
write_closed("closed recent", "2025-03-01T00:00:00Z", 1000)
write_closed("closed stale", "2025-01-15T00:00:00Z", 4000)

-- Expected: the waiting session first (despite the oldest activity), then
-- the remaining open rows by activity, then the closed rows by activity — so
-- closed "recent" (2025-03) beats closed "stale" (2025-01-15) even though the
-- stale file is the newest on disk.
do
  local shown = {}
  for _, item in ipairs(session.list()) do
    shown[#shown + 1] = item.text
  end
  assert(
    vim.deep_equal(shown, { "open waiting", "open new", "open old", "closed recent", "closed stale" }),
    "unexpected picker order: " .. vim.inspect(shown)
  )
end

-- touch() advances `updated_at`; a fresh session's first activity is its
-- creation time (set by frontmatter.sync), and a turn moves it forward.
local fresh = yap.new()
local dm = frontmatter.parse(vim.api.nvim_buf_get_lines(fresh, 0, -1, false))
assert(dm.updated_at == dm.created_at, "fresh updated_at should equal created_at: " .. vim.inspect(dm))
frontmatter.update(fresh, { updated_at = "2020-01-01T00:00:00Z" })
session.save(fresh)
session.touch(fresh)
session.save(fresh)
local dm2 = frontmatter.parse(vim.api.nvim_buf_get_lines(fresh, 0, -1, false))
assert(dm2.updated_at ~= "2020-01-01T00:00:00Z", "touch did not advance updated_at")

print("OK picker order")
