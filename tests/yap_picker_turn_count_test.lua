-- A session awaiting its next reply shows its completed turn count in the
-- picker, so an open-but-idle conversation reads its size at a glance. A
-- running session shows elapsed time instead; other open rows show neither.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local frontmatter = require("harness.model.frontmatter")
local state = require("harness.state")

-- Create both sessions before touching frontmatter: hiding the first by
-- opening the second would trigger the hide-save, which re-stamps `turns`
-- from the assistant headings (none here) and would clobber the fixture.
local waiting = yap.new()
local idle = yap.new()
frontmatter.update(waiting, { turns = 3 })
frontmatter.update(idle, { turns = 5 })
state.awaiting[waiting] = true

local captured
local function capture()
  vim.ui.select = function(items, opts)
    captured = { items = items, format = opts.format_item }
  end
  yap.sessions()
end
local function row(buf)
  for _, item in ipairs(captured.items) do
    if item.path == vim.b[buf].yap_path then
      return captured.format(item)
    end
  end
end

capture()
local waiting_row = row(waiting)
assert(waiting_row and waiting_row:find("3 turns", 1, true), "waiting row missing turn count: " .. tostring(waiting_row))
local idle_row = row(idle)
assert(idle_row and not idle_row:find("5 turns", 1, true), "idle open row showed a turn count: " .. tostring(idle_row))

-- A running session reports elapsed time, not its turn count.
state.running[idle] = { started_at = vim.uv.now() - 5000 }
capture()
local running_row = row(idle)
assert(running_row and running_row:find(" running", 1, true), "running row missing elapsed time: " .. tostring(running_row))
assert(running_row and not running_row:find("5 turns", 1, true), "running row showed a turn count: " .. tostring(running_row))

print("OK picker turn count")
