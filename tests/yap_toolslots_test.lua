local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local slots = require("harness.client.toolslots")
local state = require("harness.state")
local document = require("harness.model.document")
local buf = yap.new()
vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "# @assistant", "" })
local turn = { buf = buf }
state.running[buf] = turn
local function create(id)
  local text = '<!-- yap:tool\n{\n  "id": "reused",\n  "name": "subagent",\n  "arguments": {"system":"Scout", "task":"Investigate '
    .. id
    .. '", "tools":["read"]}\n}\n-->\n<!-- /yap:tool -->\n\n'
  slots.create(turn, { slot = id, text = text })
end
local function text()
  return table.concat(vim.api.nvim_buf_get_lines(buf, 0, -1, false), "\n")
end
local function regions()
  return require("harness.model.structure").parse(buf).regions
end
create("a")
create("b")
assert(text():find("Investigate a", 1, true) and text():find("Investigate b", 1, true), text())
local r = regions()
assert(#r == 2 and r[1].finish < r[2].start, vim.inspect(r))
assert(slots.status(buf, r[1].start) == "queued")
slots.running(turn, "a")
assert(slots.status(buf, r[1].start) == "running")
local function foldtext(region)
  local chunks = require("harness.ui.fold").text(region.start, region.finish)
  if type(chunks) == "string" then
    return chunks
  end
  return table.concat(vim.tbl_map(function(chunk)
    return chunk[1]
  end, chunks))
end
assert(foldtext(r[1]):find("running", 1, true))
assert(foldtext(r[2]):find("queued", 1, true))
-- A result above the tail must preserve model order, even after user edits.
vim.api.nvim_buf_set_lines(buf, 0, 0, false, { "User edit above" })
slots.result(turn, "b", "B finished\n")
assert(text():find("B finished", 1, true) and not text():find("A finished", 1, true), text())
r = regions()
assert(slots.status(buf, r[1].start) == "running")
assert(slots.status(buf, r[2].start) == nil)
assert(not foldtext(r[2]):find("queued", 1, true))
slots.result(turn, "a", "A finished\n")
assert(text():find("A finished", 1, true) < text():find("Investigate b", 1, true), text())
assert(next(turn.tool_slots) == nil)
-- Ordinary streaming resumes after the last tool without duplicated regions.
document.append_text(buf, "Final answer\n")
assert(#regions() == 2, text())

create("deleted")
r = regions()
local deleted = r[#r]
vim.api.nvim_buf_set_lines(buf, deleted.start - 1, deleted.finish, false, {})
local before = text()
slots.result(turn, "deleted", "Must not resurrect\n")
assert(text() == before, text())

-- Editing a header or deleting just the closer must not route into its neighbor.
create("edited")
r = regions()
local edited = r[#r]
vim.api.nvim_buf_set_lines(buf, edited.start - 1, edited.start, false, { "Changed header" })
before = text()
slots.result(turn, "edited", "Must not overwrite edits\n")
assert(text() == before, text())
create("closer")
r = regions()
local closer = r[#r]
vim.api.nvim_buf_set_lines(buf, closer.finish - 1, closer.finish, false, {})
before = text()
slots.result(turn, "closer", "Must not use another closer\n")
assert(text() == before, text())

create("cancelled")
slots.running(turn, "cancelled")
slots.finish(turn, true)
assert(text():find("Tool cancelled before a result was received.", 1, true), text())
assert(next(turn.tool_slots) == nil)
local marks = vim.api.nvim_buf_get_extmarks(buf, vim.api.nvim_create_namespace("yap_tool_slots"), 0, -1, {})
assert(#marks == 0, vim.inspect(marks))
state.running[buf] = nil
print("OK tool slots")
