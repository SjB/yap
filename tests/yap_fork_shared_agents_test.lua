local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local session = require("harness.session")
local fm = require("harness.model.frontmatter")

local function title(buf, text)
  local dir = vim.fn.fnamemodify(vim.b[buf].yap_path, ":h")
  vim.api.nvim_buf_set_name(buf, dir .. "/" .. text .. ".md")
  session.save(buf)
end

local function agent(parent, text)
  local child = yap.new({ agent = "audit", hidden = true })
  title(child, text)
  fm.update(child, { subagent_parent = vim.fn.fnamemodify(vim.b[parent].yap_path, ":h") })
  session.save(child)
  return child, vim.b[child].yap_path
end

local select = vim.ui.select
local function capture(call)
  local captured
  vim.ui.select = function(items, opts, callback)
    captured = { items = items, opts = opts, callback = callback }
  end
  call()
  vim.ui.select = select
  return captured and captured.items or {}
end

-- Original -> fork -> leaf, with agents on three branches.
local root = yap.new()
title(root, "Original")
local early, early_path = agent(root, "Early review")
local root_path = vim.b[root].yap_path
vim.api.nvim_set_current_buf(root)
local fork_path = assert(yap.fork("refactor-audit"))
local fork = vim.api.nvim_get_current_buf()
title(fork, "Refactor audit")
session.save(fork)
fork_path = vim.b[fork].yap_path
local later, later_path = agent(fork, "Go safety")
local root_only, root_only_path = agent(root, "Fix review")
vim.api.nvim_set_current_buf(fork)
local leaf_path = assert(yap.fork("follow-up"))
local leaf = vim.api.nvim_get_current_buf()
title(leaf, "Follow-up")
session.save(leaf)
leaf_path = vim.b[leaf].yap_path
local leaf_only, leaf_only_path = agent(leaf, "Lua UI review")

local function check(rows, label)
  local found = {}
  for _, row in ipairs(rows) do
    found[row.path] = row
    assert(row.depth == nil and row.rail == nil and row.agents == nil, label .. ": tree fields remain")
    assert(
      row.path ~= early_path and row.path ~= later_path and row.path ~= root_only_path and row.path ~= leaf_only_path,
      label .. ": delegated child leaked: " .. row.path
    )
    assert(not row.text:find("[shared:", 1, true), label .. ": shared label remains")
  end
  assert(found[root_path] and found[fork_path] and found[leaf_path], label .. ": independent branch missing")
  assert(
    found[fork_path].icon == yap.config.icons.fork and found[leaf_path].icon == yap.config.icons.fork,
    label .. ": fork icon missing"
  )
end

check(
  capture(function()
    yap.sessions()
  end),
  "picker"
)

check(session.list(), "saved")

-- Selecting an independent fork row opens its session.
local captured
vim.ui.select = function(items, opts, callback)
  captured = { items = items, opts = opts, callback = callback }
end
yap.sessions()
vim.ui.select = select
local fork_row
for _, row in ipairs(captured.items) do
  if vim.fs.normalize(row.path) == vim.fs.normalize(fork_path) then
    fork_row = row
  end
end
assert(fork_row, "fork row missing")
captured.callback(fork_row)
assert(vim.api.nvim_get_current_buf() == fork, "selecting a fork row must open its session")

-- Closing a child preserves the same flat branch list.
vim.api.nvim_buf_delete(early, { force = true })
check(session.list(), "saved-after-agent-close")

-- Closing a parent does not hide forks or reveal delegated children.
vim.api.nvim_buf_delete(root, { force = true })
check(session.list(), "saved-after-parent-close")
vim.api.nvim_buf_delete(fork, { force = true })
vim.api.nvim_buf_delete(leaf, { force = true })
check(session.list(), "saved-after-forks-close")
print("OK fork_shared_agents")
