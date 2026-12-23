local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local root = vim.fn.tempname()
local yap = th.boot({ plugin = true, sessions_dir = root, model_groups = th.MOCK, bin = "/nonexistent-yap" })
local state = require("harness.state")
local work = require("harness.ui.work")
local paths = require("harness.path")
local buffers = require("harness.session.buffers")
local session = require("harness.session")
local project = paths.session_dir(vim.fn.getcwd())
local parent_path = project .. "/25-01/01-001/session.md"
local child_path = project .. "/25-01/01-001-child/saved-child.md"
local nested_path = project .. "/25-01/01-001-nested/session.md"
local unrelated = project .. "/25-01/unrelated/session.md"
local function save(path, parent, agent)
  vim.fn.mkdir(vim.fn.fnamemodify(path, ":h"), "p")
  local lines = { "---", "provider: mock", "model: m1", "turns: 1", "description: saved answer" }
  if parent then
    lines[#lines + 1] = "subagent_parent: " .. vim.fn.fnamemodify(parent, ":h")
    lines[#lines + 1] = "agent: " .. agent
  end
  vim.list_extend(lines, { "---", "", "# @user", "task", "", "# @assistant", "done" })
  vim.fn.writefile(lines, path)
end
save(parent_path)
save(child_path, parent_path, "scout")
save(nested_path, child_path, "nested")
save(unrelated)
-- Instrument discovery, not redraw; a second open of a managed buffer is cheap.
local original, scans = paths.session_dirs, 0
paths.session_dirs = function(...)
  scans = scans + 1
  return original(...)
end
local parent = assert(buffers.open(parent_path))
assert(scans == 1, "parent opening must discover once")
local function tree()
  local rows = work.rows()
  assert(#rows == 1 and rows[1].buf == parent)
  return rows[1]
end
local node = tree()
local child = assert(node.children[1])
assert(#node.children == 1 and child.text == "scout")
assert(child.buf == nil and child.path == child_path and child.status == "done")
assert(child.owner == parent and child.auto_accept == nil and child.depth == 1)
assert(child.activity == "" and child.elapsed == "")
assert(child.earlier == true and child.children[1].earlier == true, "saved descendants default to earlier")
assert(node.earlier == false, "roots are never earlier")
assert(child.children[1].text == "nested" and child.children[1].depth == 2)
assert(child.children[1].owner == parent)
assert(vim.fn.bufnr(child_path) == -1 and vim.fn.bufnr(nested_path) == -1, "discovery allocated child buffers")
assert(not work.refresh_needed())
assert(next(state.running) == nil and next(state.subagent_children) == nil)
assert(next(state.auto_accept) == nil and next(state.pending_approvals) == nil)
buffers.open(parent_path)
local readfile = vim.fn.readfile
vim.fn.readfile = function()
  error("work redraw must not read saved transcripts")
end
for _ = 1, 3 do
  tree()
end
vim.fn.readfile = readfile
assert(scans == 1, "refresh/open rescanned the saved tree")
paths.session_dirs = original
local guard = require("harness.ui.guard")
guard.toggle(parent)
local board = assert(guard.buf(parent))
local function select_child()
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find("scout", 1, true) then
      vim.api.nvim_win_set_cursor(0, { i, 0 })
      return
    end
  end
  error("missing saved child in Guard")
end
local function key(keys)
  vim.api.nvim_feedkeys(vim.keycode(keys), "mtx", false)
end
local function expand_earlier()
  for i, line in ipairs(vim.api.nvim_buf_get_lines(board, 0, -1, false)) do
    if line:find("Earlier subagents", 1, true) then
      vim.api.nvim_win_set_cursor(0, { i, 0 })
      key("<Tab>")
      return
    end
  end
end
expand_earlier()
select_child()
local reveal, inspected = yap.reveal_call, nil
yap.reveal_call = function(path)
  inspected = path
end
key("i")
assert(inspected == child_path, "inspect must use the child's transcript")
yap.reveal_call = reveal
assert(not guard.statusline():find("output", 1, true), "metadata child must not offer a live tail")
key("t")
assert(vim.fn.bufnr(child_path) == -1, "tail must not load a metadata child")
key("a")
assert(state.auto_accept[parent] == true and vim.tbl_count(state.auto_accept) == 1)
key("a")
assert(next(state.auto_accept) == nil)
guard.toggle(parent)
local list = session.list("cwd")
assert(#list == 2, "flat picker must exclude both saved children")
-- A loaded grandchild can nest through an unloaded metadata parent.
local grandchild = assert(buffers.open(nested_path))
assert(tree().children[1].buf == nil and tree().children[1].children[1].buf == grandchild)
assert(tree().children[1].earlier == true, "loading a descendant must not promote its never-loaded ancestor")
assert(tree().children[1].children[1].earlier == false, "loaded grandchild was not promoted")
for _, status in ipairs({ "running", "approval", "error" }) do
  state.running[grandchild] = status == "running" and {} or nil
  state.pending_approvals[grandchild] = status == "approval" and { tool = "bash" } or nil
  state.errors[grandchild] = status == "error" and "failed" or nil
  local ancestor = tree().children[1]
  assert(ancestor.buf == nil and ancestor.earlier == false, "saved ancestor hid descendant needing " .. status)
  assert(ancestor.children[1].earlier == false, "attention-needed descendant entered Earlier")
end
state.running[grandchild], state.pending_approvals[grandchild], state.errors[grandchild] = nil, nil, nil
assert(tree().children[1].earlier == true, "settled descendant must return never-loaded ancestor to Earlier")
vim.api.nvim_buf_delete(grandchild, { force = true })
assert(tree().children[1].children[1].earlier == true, "wiped descendant must return to Earlier")
-- Opening a discovered child replaces metadata, not an additional row.
state.running[parent] = { started_at = vim.uv.now() }
local live_child = assert(buffers.open(child_path))
node = tree()
assert(node.children[1].earlier == false, "opening a saved child must promote it to the main tree")
assert(#node.children == 1 and node.children[1].buf == live_child)
assert(node.children[1].owner == parent and node.children[1].children[1].path == nested_path)
assert(node.children[1].children[1].buf == nil)
state.running[parent] = nil
assert(tree().children[1].earlier == false, "parent completion lost saved-child promotion")
state.running[parent] = { started_at = vim.uv.now() + 1 }
assert(tree().children[1].earlier == false, "next parent turn aged a promoted child")
state.running[parent] = nil
-- A loaded saved child and an unloaded metadata grandchild must render together.
guard.toggle(parent)
board = assert(guard.buf(parent))
expand_earlier()
local rendered = table.concat(vim.api.nvim_buf_get_lines(board, 0, -1, false), "\n")
assert(
  rendered:find("scout", 1, true) and rendered:find("nested", 1, true),
  "Guard lost mixed loaded/saved descendants:\n" .. rendered
)
select_child()
guard.touch(parent)
assert(vim.api.nvim_get_current_buf() == board, "mixed child refresh changed buffers")
guard.toggle(parent)

-- Unloading and reopening an alias of the same normalized path preserves promotion.
vim.api.nvim_buf_delete(live_child, { force = true, unload = true })
assert(tree().children[1].earlier == true, "unloaded child must return to Earlier")
local alias = vim.fn.fnamemodify(child_path, ":h")
  .. "/../"
  .. vim.fn.fnamemodify(child_path, ":h:t")
  .. "/saved-child.md"
live_child = assert(buffers.open(alias))
assert(#tree().children == 1 and tree().children[1].buf == live_child, "normalized reopen duplicated a child")
assert(tree().children[1].earlier == false, "normalized reopen lost promotion")
-- Reloading a previously loaded child must also replace its retained identity.
vim.api.nvim_buf_delete(live_child, { force = true })
live_child = assert(buffers.open(child_path))
assert(#tree().children == 1 and tree().children[1].buf == live_child)
assert(tree().children[1].earlier == false, "reopening a child lost promotion")
-- Loading the grandchild replaces only its own metadata row.
local nested = assert(buffers.open(nested_path))
assert(tree().children[1].children[1].buf == nested)
-- Closed children retain their metadata under Earlier.
vim.api.nvim_buf_delete(nested, { force = true })
vim.api.nvim_buf_delete(live_child, { force = true })
node = tree()
assert(#node.children == 1 and node.children[1].path == child_path)
assert(
  node.children[1].earlier == true and node.children[1].children[1].earlier == true,
  "closed children must return to Earlier"
)
guard.toggle(parent)
board = assert(guard.buf(parent))
if not th.lines(board):find("scout", 1, true) then
  expand_earlier()
end
assert(table.concat(vim.api.nvim_buf_get_lines(board, 0, -1, false), "\n"):find("scout", 1, true))
-- Closing the parent releases metadata; reopening rediscovers it.
vim.api.nvim_buf_delete(parent, { force = true })
assert(#work.rows() == 0)
parent = assert(buffers.open(parent_path))
assert(tree().children[1].path == child_path)
assert(tree().children[1].earlier == true, "reopened parent must group closed children")
assert(tree().children[1].children[1].earlier == true, "rediscovered closed descendant must be Earlier")
-- A child already loaded before its parent reopens must not get a saved duplicate.
live_child = assert(buffers.open(child_path))
vim.api.nvim_buf_delete(parent, { force = true })
assert(vim.api.nvim_buf_is_loaded(live_child))
parent = assert(buffers.open(parent_path))
assert(#tree().children == 1 and tree().children[1].buf == live_child)
guard.toggle(parent)
board = assert(guard.buf(parent))
expand_earlier()
select_child()
guard.touch(parent)
assert(vim.api.nvim_get_current_buf() == board, "reopened loaded child Guard refresh changed buffers")
guard.toggle(parent)
vim.fn.delete(root, "rf")
print("OK reopened work tree")
