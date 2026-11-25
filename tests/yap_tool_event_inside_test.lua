-- Tool events (guard decision, duration, outcome) now sit inside the tool
-- region, between the result and the closer, so they fold with the region.
-- The parser keys them to the open tool's start line and the clear body
-- excludes them. Pure state, no provider traffic.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local structure = require("harness.model.structure")
local badge = require("harness.ui.badge")
local fold = require("harness.ui.fold")

local buf = vim.api.nvim_create_buf(false, true)
vim.api.nvim_set_current_buf(buf)
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# @assistant",
  "",
  '<!-- yap:tool {"id":"o","name":"bash","arguments":{"command":"x"}} -->',
  "out",
  '<!-- yap:event {"type":"tool_outcome","outcome":"exit","code":7} -->',
  "<!-- /yap:tool -->",
  "",
  '<!-- yap:tool {"id":"d","name":"bash","arguments":{"command":"y"}} -->',
  "ok",
  '<!-- yap:event {"type":"tool_duration","name":"bash","ms":42000} -->',
  "<!-- /yap:tool -->",
  "",
  '<!-- yap:tool {"id":"g","name":"bash","arguments":{"command":"z"}} -->',
  "denied",
  '<!-- yap:event {"type":"guard_decision","outcome":"denied"} -->',
  "<!-- /yap:tool -->",
  "",
})

local p = structure.parse(buf)

local function region_by_id(id)
  for _, r in ipairs(p.regions) do
    local line = vim.api.nvim_buf_get_lines(buf, r.start - 1, r.start, false)[1] or ""
    if line:match('"id":%s*"([^"]+)"') == id then
      return r
    end
  end
  return nil
end

local o = assert(region_by_id("o"))
local d = assert(region_by_id("d"))
local g = assert(region_by_id("g"))

-- Inside events key to the open tool's start line, not a trailing closer.
assert(#p.tool_outcomes == 1 and p.tool_outcomes[1].tool_start == o.start, vim.inspect(p.tool_outcomes))
assert(p.tool_outcomes[1].outcome == "exit" and p.tool_outcomes[1].code == 7)
assert(#p.tool_durations == 1 and p.tool_durations[1].tool_start == d.start, vim.inspect(p.tool_durations))
assert(p.tool_durations[1].ms == 42000)
assert(#p.guard_decisions == 1 and p.guard_decisions[1].tool_start == g.start, vim.inspect(p.guard_decisions))
assert(p.guard_decisions[1].outcome == "denied")

-- The region's own closer already covers the events: no fold_finish extension.
assert(o.finish == 6 and o.fold_finish == 6, vim.inspect(o))
assert(d.finish == 11 and d.fold_finish == 11, vim.inspect(d))
assert(g.finish == 16 and g.fold_finish == 16, vim.inspect(g))

-- Badges resolve from the inside events.
local os = badge.sign(buf, o.start, o.finish)
assert(os and os.text == "󰀨" and os.hl == "YapBadgeWarn", vim.inspect(os))
local gs = badge.sign(buf, g.start, g.finish)
assert(gs and gs.text == "󰻌" and gs.hl == "YapBadgeError", vim.inspect(gs))

-- The duration still renders in the closed tool fold's label.
local function flat(label)
  if type(label) == "string" then
    return label
  end
  local out = {}
  for _, c in ipairs(label) do
    out[#out + 1] = c[1]
  end
  return table.concat(out)
end
assert(flat(fold.text(d.start, d.finish)) == "▸ tool: bash · 42s", vim.inspect(fold.text(d.start, d.finish)))

-- The clear body excludes the inside events: they are display-only, not
-- result text, so :YapClear keeps them.
local regions = structure.tool_regions(buf)
assert(regions[1].body_start == 4 and regions[1].body_finish == 4, vim.inspect(regions[1]))
assert(regions[2].body_start == 9 and regions[2].body_finish == 9, vim.inspect(regions[2]))
assert(regions[3].body_start == 14 and regions[3].body_finish == 14, vim.inspect(regions[3]))

print("OK tool event inside")
