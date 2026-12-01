-- yap-test: mock_fast
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })
local costguard = require("harness.client.costguard")
local document = require("harness.model.document")

local function markers(buf)
  local out = {}
  for i, line in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    local json = line:match("^<!%-%- yap:event (.*) %-%->$")
    if json then
      local marker = vim.json.decode(json)
      assert(marker.ts:match("^%d%d%d%d%-%d%d%-%d%dT%d%d:%d%d:%d%dZ$"), line)
      marker.line = i
      -- The turn reading is one marker per finished turn; every other event
      -- belongs to a single place in the transcript.
      if marker.type ~= "turn_reading" then
        assert(not out[marker.type], "duplicate " .. marker.type)
      end
      out[marker.type] = marker
    end
  end
  return out
end

-- Markers that a refocus, an open or a declined cost warning must not add.
-- The per-turn reading is left out: it is history, not a side effect.
local function traces(buf)
  local out = markers(buf)
  out.turn_reading = nil
  return out
end

local function prompt(buf, text)
  vim.api.nvim_buf_set_lines(buf, -1, -1, false, { text })
end

local function wait_turn(buf)
  assert(yap.is_running(buf), "turn did not start")
  assert(
    vim.wait(10000, function()
      return not yap.is_running(buf)
    end),
    "turn did not finish"
  )
  assert(not require("harness.state").errors[buf], "turn failed")
end

local buf = yap.new()
local path = vim.b[buf].yap_path
local first_cwd = vim.fn.getcwd()
prompt(buf, "first prompt")
yap.send(buf)
wait_turn(buf)
yap.open(path)
assert(not next(traces(buf)), "refocusing a loaded session left a trace")

vim.cmd("enew")
vim.api.nvim_buf_delete(buf, { force = true })
yap.open(path)
buf = vim.api.nvim_get_current_buf()
assert(not next(traces(buf)), "opening a saved session left a trace")
yap.change_model("mock/m2")
yap.change_model("mock/m3")
local cwd = vim.fn.tempname()
vim.fn.mkdir(cwd, "p")
vim.cmd.lcd(cwd)
prompt(buf, "second prompt")

local original_select = vim.ui.select
vim.ui.select = function(_, _, answer)
  answer("Cancel")
end
costguard.ask(buf, "mock/m3", 100, 1.25)
assert(not next(traces(buf)) and not yap.is_running(buf), "declining a cost warning left a trace")
vim.ui.select = function(_, _, answer)
  answer("Send anyway")
end
costguard.ask(buf, "mock/m3", 100, 1.25)
vim.ui.select = original_select
wait_turn(buf)

local events = markers(buf)
local prelude = assert(events.session_prelude, "no grouped prelude marker")
assert(prelude.resumed == true, vim.inspect(prelude))
assert(prelude.model.from == "mock/m1" and prelude.model.to == "mock/m3", vim.inspect(prelude.model))
assert(prelude.cwd.from == first_cwd and prelude.cwd.to == cwd, vim.inspect(prelude.cwd))
assert(prelude.cost.combo == "mock/m3" and prelude.cost.estimate_usd == 1.25, vim.inspect(prelude.cost))
assert(vim.api.nvim_buf_get_lines(buf, prelude.line + 1, prelude.line + 2, false)[1] == "# @assistant")
for _, message in ipairs(assert(document.messages(buf))) do
  assert(not message.content:find("yap:event", 1, true), "event leaked into conversation")
end

-- The grouped marker expands back into individual events for the badge
-- resolver: resume and cost override attach to the reply that follows.
local structure = require("harness.model.structure")
local parsed = structure.parse(buf)
local by_kind = {}
for _, d in ipairs(parsed.events) do
  by_kind[d.kind] = by_kind[d.kind] or {}
  by_kind[d.kind][#by_kind[d.kind] + 1] = d
end
assert(#by_kind.session_resumed == 1 and by_kind.session_resumed[1].assistant, "resume not expanded")
assert(#by_kind.cost_override == 1 and by_kind.cost_override[1].assistant, "cost override not expanded")
assert(#by_kind.model_change == 1 and #by_kind.cwd_change == 1, "model/cwd not expanded")

-- The prelude is a foldable display region: closed in the collapsed views
-- (1 and 2), open in view 3, and labelled with the recorded summary rather
-- than the generic "yap: event".
local fold = require("harness.ui.fold")
local preludes = {}
for _, u in ipairs(structure.units(parsed)) do
  if u.kind == "region:prelude" then
    preludes[#preludes + 1] = u
  end
end
assert(#preludes == 1, "prelude is not its own region: " .. vim.inspect(structure.units(parsed)))
assert(preludes[1].start == prelude.line and preludes[1].finish == prelude.line, "prelude region span")
assert(vim.fn.foldclosed(prelude.line) == prelude.line, "prelude not folded at view 2")
local label = vim.fn.foldtextresult(prelude.line)
assert(label:find("session resumed", 1, true), "prelude label: " .. label)
assert(not label:find("yap: event", 1, true), "prelude label is generic: " .. label)
fold.set_view_level(3)
assert(vim.fn.foldclosed(prelude.line) == -1, "prelude folded at view 3")
fold.set_view_level(1)
assert(vim.fn.foldclosed(prelude.line) == prelude.line, "prelude not folded at view 1")
fold.set_view_level(2)

-- The prelude also badges the sign column, muted like the other informational
-- badges, so the collapsed line carries both a gutter mark and its summary.
local badge = require("harness.ui.badge")
local sgn = badge.sign(buf, prelude.line, prelude.line)
assert(sgn and sgn.text == "󰋽" and sgn.hl == "YapBadgeComment", vim.inspect(sgn))
-- Plain mode swaps the mark for its fallback glyph.
yap.config.nerd_font = false
local plain_sgn = badge.sign(buf, prelude.line, prelude.line)
assert(plain_sgn and plain_sgn.text == "ⓘ" and plain_sgn.hl == "YapBadgeComment", vim.inspect(plain_sgn))
yap.config.nerd_font = true

prompt(buf, "third prompt")
yap.send(buf)
wait_turn(buf)
markers(buf) -- no duplicate resume, cwd, model, or cost event
print("OK session events")
