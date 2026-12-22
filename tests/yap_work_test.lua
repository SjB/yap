local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
th.load()
local state = require("harness.state")
local work = require("harness.ui.work")
local fm = require("harness.model.frontmatter")

local function buffer(name, agent)
  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_name(buf, "/work-test/" .. name .. "/session.md")
  vim.b[buf].yap = true
  vim.b[buf].yap_agent = agent
  vim.api.nvim_buf_set_lines(
    buf,
    0,
    -1,
    false,
    { "---", "provider: mock", "model: m1", "description: " .. name, "---", "", "# @user", "task" }
  )
  state.sessions[buf] = true
  return buf
end
local function find(nodes, buf)
  for _, node in ipairs(nodes) do
    if node.kind == "session" and node.buf == buf then
      return node
    end
  end
end
local function text(node, key)
  for _, child in ipairs(node.children) do
    if child.key == node.key .. ":" .. key then
      return child.text
    end
  end
end

local parent = buffer("parent")
local child = buffer("child", "scout")
vim.b[child].yap_subagent_parent = parent
vim.b[child].yap_subagent_id = "request"
work.remember(child, parent)
state.auto_accept[parent] = true
state.auto_accept[child] = true
local rows = work.rows()
assert(#rows == 1 and rows[1].buf == parent)
local nested = assert(find(rows[1].children, child))
assert(nested.depth == 1 and nested.auto_accept == nil)
assert(rows[1].auto_accept == true)
assert(rows[1].key == "session:" .. parent)
assert(not work.refresh_needed())

state.running[child] = {}
state.live[child] = { name = "bash", since = os.time() - 3 }
state.subagent_phase[parent] = { request = "tool|bash" }
state.retrying[child] = { attempt = 2, of = 4 }
state.errors[child] = "failed\nrequest"
state.steer[child] = "steer"
state.clear_queued[child] = 0
state.compact_queued[child] = ""
local scratch = vim.api.nvim_create_buf(false, true)
vim.b[child].yap_scratch = scratch
vim.b[scratch].yap_queue_armed = true
vim.b[child].yap_session_usage = { cost = 1 }
state.live_usage[child] = { cost = 0.25, context_prompt = 50, context_window = 100 }
nested = find(work.rows()[1].children, child)
assert(text(nested, "tool"):match("bash · [34]s"))
assert(text(nested, "phase") == nil, "phase must not duplicate the live tool")
assert(text(nested, "retry") == "retry 2/4")
assert(text(nested, "error") == "failed request")
for _, marker in ipairs({ "steer", "queue", "clear", "compact" }) do
  assert(text(nested, marker) == marker .. " pending")
end
assert(text(nested, "usage") == nil, "work tree must not show usage accounting")
assert(work.refresh_needed())
state.pending_approvals[child] = {}
assert(find(work.rows()[1].children, child).status == "approval")
state.pending_approvals[child] = nil
state.running[child], state.live[child], state.errors[child] = nil, nil, nil
state.awaiting[child] = true
local done = find(work.rows()[1].children, child)
assert(done.status == "done")
assert(text(done, "phase") == nil, "finished child must not advertise stale live activity")
vim.api.nvim_buf_delete(child, { force = true, unload = true })
assert(find(work.rows()[1].children, child).status == "done", "unloaded child remains")
vim.api.nvim_buf_delete(child, { force = true })
state.sessions[child] = nil
nested = assert(find(work.rows()[1].children, child))
assert(nested.status == "done" and #nested.children == 0)
assert(nested.text == "scout")
assert(not work.refresh_needed())

local linked = buffer("frontmatter-linked", "scout")
fm.update(linked, { subagent_parent = "/work-test/parent" })
local linked_node = assert(find(work.rows()[1].children, linked), "frontmatter child must nest")
assert(linked_node.owner == parent)
vim.api.nvim_buf_delete(linked, { force = true, unload = true })
linked_node = assert(find(work.rows()[1].children, linked), "frontmatter-linked child disappeared after unload")
assert(linked_node.owner == parent and linked_node.depth == 1 and #linked_node.children == 0)
assert(linked_node.text == "scout", "retained child lost its label")
vim.api.nvim_buf_delete(linked, { force = true })
state.sessions[linked] = nil
assert(find(work.rows()[1].children, linked), "frontmatter-linked child disappeared after wipe")

local reopened = buffer("reopened", "scout")
fm.update(reopened, { subagent_parent = "/work-test/parent" })
assert(find(work.rows()[1].children, reopened), "frontmatter parent must nest")
state.sessions[parent] = nil
rows = work.rows()
assert(#rows == 1 and rows[1].buf == reopened, "loaded orphan becomes a root; retained child disappears")
state.sessions[parent] = true
work.forget(parent)
assert(not find(work.rows()[1].children, child))

local eval = buffer("eval")
vim.b[eval].yap_kind = "eval"
local ordinary = vim.api.nvim_create_buf(false, true)
state.sessions[ordinary] = true
assert(#work.rows() == 1, "ignore non-yap and eval buffers")
-- Parent cycles must still produce a finite tree containing both sessions.
vim.b[parent].yap_subagent_parent = reopened
rows = work.rows()
assert(#rows >= 1)
print("OK work tree")
