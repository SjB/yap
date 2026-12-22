local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
assert(yap.config.icons.agent == nil, "subagent type glyph should be gone")
local session = require("harness.session")
local fm = require("harness.model.frontmatter")
local state = require("harness.state")

local parent = yap.new()
fm.update(parent, { description = "Parent" })
session.save(parent)
local parent_path = vim.b[parent].yap_path
local function child(fields, loaded_parent)
  local buf = yap.new({ agent = "scout", hidden = true, system = "Scout agent", tools = { "read" } })
  fm.update(buf, vim.tbl_extend("force", { description = "Child" }, fields or {}))
  vim.b[buf].yap_subagent_parent = loaded_parent
  session.save(buf)
  return buf, vim.b[buf].yap_path
end
local linked, linked_path = child({ subagent_parent = vim.fn.fnamemodify(parent_path, ":h") })
local orphan, orphan_path = child({ subagent_parent = vim.fn.fnamemodify(parent_path, ":h") .. "-missing" })
local loaded, loaded_path = child(nil, parent)
local standalone, standalone_path = child({ description = "Standalone scout" })
-- Parent metadata excludes a child even when it has no agent role.
local untyped = yap.new({ hidden = true })
fm.update(untyped, { description = "Untyped child", subagent_parent = vim.fn.fnamemodify(parent_path, ":h") })
session.save(untyped)
local untyped_path = vim.b[untyped].yap_path

local function check()
  local captured
  vim.ui.select = function(items, opts)
    captured = { items = items, format = opts.format_item }
  end
  yap.sessions()
  assert(captured, "archive did not open")
  local found = {}
  for _, item in ipairs(captured.items) do
    found[item.path] = item
    assert(item.depth == nil and item.rail == nil and item.agents == nil, "tree fields remain: " .. vim.inspect(item))
    assert(
      item.path ~= linked_path and item.path ~= orphan_path and item.path ~= loaded_path and item.path ~= untyped_path,
      "delegated child leaked: " .. vim.inspect(item)
    )
    local row = captured.format(item)
    assert(row:match(" %(.* ago%)$"), "age missing: " .. row)
    assert(not row:find("subagent", 1, true), "subagent badge remains: " .. row)
  end
  assert(found[parent_path], "parent missing")
  assert(found[standalone_path], "standalone agent role hidden")
  return found
end
check()
state.running[linked] = { started_at = vim.uv.now() }
state.awaiting[orphan] = true
check()
state.running[linked], state.awaiting[orphan] = nil, nil
vim.api.nvim_buf_delete(linked, { force = true })
vim.api.nvim_buf_delete(orphan, { force = true })
check()
vim.api.nvim_buf_delete(parent, { force = true })
check()
-- A stale/nonexistent loaded parent still marks a delegated buffer.
vim.b[loaded].yap_subagent_parent = 999999
check()
vim.api.nvim_buf_delete(standalone, { force = true })
check()
print("OK flat picker history")
