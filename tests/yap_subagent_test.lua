local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local parent = yap.new()
local parent_path = vim.b[parent].yap_path
local name = require("harness.path").session_name(parent_path) .. "-abc123"
local child_path = vim.fn.fnamemodify(parent_path, ":h:h") .. "/" .. name .. "/session.md"
local child = yap.new({ hidden = true, path = child_path, agent = "scout", system = "Scout agent", tools = { "read" } })
assert(vim.api.nvim_get_current_buf() == parent, "child stole the parent window")
assert(vim.fn.filereadable(child_path) == 1, "child not saved as markdown")
assert(vim.b[child].yap_tools[1] == "read", "role tool allowlist missing")
local lines = vim.fn.readfile(child_path)
assert(table.concat(lines, "\n"):find("Scout agent", 1, true), "role prompt not saved")
-- A subagent records its parent as a directory link; the single session
-- picker nests it under that parent (never as a top-level row).
require("harness.model.frontmatter").update(child, { subagent_parent = vim.fn.fnamemodify(parent_path, ":h") })
require("harness.session").save(child)
local captured
vim.ui.select = function(items)
  captured = items
end
yap.sessions()
local open_agent = false
for _, item in ipairs(captured or {}) do
  if item.path == child_path then
    open_agent = item.depth > 0
  end
end
assert(open_agent, "subagent missing from the session picker under its parent")
yap.open(child_path)
assert(vim.b[vim.api.nvim_get_current_buf()].yap, "child not reopenable")
assert(vim.b[vim.api.nvim_get_current_buf()].yap_tools[1] == "read", "role permissions lost on reopen")
-- A hidden subagent is created without a window, and a buffer switch resets
-- the window-local 'winbar' to its global default; opening the child must
-- re-apply the session bar on the now-visible window.
assert(
  vim.wo.winbar == "%!v:lua.require'harness'.winbar()",
  "opened subagent has no yap winbar: " .. tostring(vim.wo.winbar)
)
local child_about = require("harness.client.system").about(child)
assert(
  child_about:find(vim.fn.fnamemodify(parent_path, ":h"), 1, true),
  "subagent system prompt must name the parent data dir"
)

-- A subagent's parked approval flags the parent's own winbar with the guard
-- shield: the parent is what is blocked on the decision, even though the
-- approval entry lives on the child buffer.
local state = require("harness.state")
local icons = require("harness").config.icons
state.subagent_children[parent] = { child = child }
state.pending_approvals[child] = { id = "1", tool = "read", reason = "review" }
state.running[parent] = {}
local parent_bar = yap.winbar(parent):gsub("%%#.-#", ""):gsub("%%%*", "")
assert(parent_bar:find(icons.approval, 1, true), "subagent approval missing from parent winbar: " .. parent_bar)
state.running[parent] = nil
state.pending_approvals[child] = nil
state.subagent_children[parent] = nil
print("OK subagent session")
