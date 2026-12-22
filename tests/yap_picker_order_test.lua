local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local session = require("harness.session")
local frontmatter = require("harness.model.frontmatter")
local paths = require("harness.path")
local state = require("harness.state")

-- Loaded, waiting and closed sessions share one activity ordering.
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

-- Equal activity uses the path, not load state, insertion order or mtime.
write_closed("tie-z", "2025-02-01T00:00:00Z", 9000)
write_closed("tie-a", "2025-02-01T00:00:00Z", 500)
local function snapshot()
  local rows = session.list()
  assert(#rows == 7, "history lost or duplicated rows: " .. vim.inspect(rows))
  local result = {}
  for i, item in ipairs(rows) do
    result[i] = item.path
    assert(item.depth == nil and item.rail == nil and item.agents == nil, vim.inspect(item))
    if i > 1 then
      local previous = rows[i - 1]
      assert(previous.activity >= item.activity, "activity order: " .. vim.inspect(rows))
      if previous.activity == item.activity then
        assert(previous.path < item.path, "path tie-break: " .. vim.inspect(rows))
      end
    end
  end
  assert(rows[1].text == "closed recent", "closed recent must lead: " .. vim.inspect(rows))
  assert(rows[#rows].text == "open waiting", "waiting must not jump the queue: " .. vim.inspect(rows))
  return result
end
local expected = snapshot()
state.running[open_old] = { started_at = vim.uv.now() }
state.pending_approvals[open_new] = {}
state.awaiting[open_waiting] = nil
assert(vim.deep_equal(snapshot(), expected), "status changes reordered history")
state.running[open_old], state.pending_approvals[open_new] = nil, nil
local old_path = vim.b[open_old].yap_path
vim.api.nvim_buf_delete(open_old, { force = true })
assert(vim.deep_equal(snapshot(), expected), "closing reordered history")
yap.open(old_path)
assert(vim.deep_equal(snapshot(), expected), "reopening reordered history")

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
