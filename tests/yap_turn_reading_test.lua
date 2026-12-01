-- yap-test: mock_fast
-- A finished turn keeps its own reading: the fill of the model's context
-- window, the model and the turn's cost land at the end of the answer it
-- produced, so the transcript keeps them after the winbar moves on. The
-- answer's heading shows the fill in the sign column and its fold summary
-- carries all three; the marker survives a save/reopen and is never sent.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = { agent = "mock/gpt-4o", flash = "" } })
local structure = require("harness.model.structure")
local badge = require("harness.ui.badge")
local fold = require("harness.ui.fold")
local document = require("harness.model.document")

local function assistant_heading(buf)
  local p = structure.parse(buf)
  for h = #p.headings, 1, -1 do
    if p.headings[h].role == "assistant" then
      return p.headings[h].line
    end
  end
end

local function reading_line(buf)
  local p = structure.parse(buf)
  for _, d in ipairs(p.events) do
    if d.kind == "turn_reading" then
      return d, p
    end
  end
end

local function flat_fold(start, finish)
  local text = fold.text(start, finish)
  if type(text) == "string" then
    return text
  end
  return table.concat(vim.tbl_map(function(c)
    return c[1]
  end, text), "")
end

local buf = yap.new({ provider = "mock", model = "gpt-4o" })
vim.api.nvim_buf_set_lines(buf, -1, -1, false, { "hello" })
yap.send()
th.wait_until(function()
  local l = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  return l[#l - 1] == "# @user"
end, "send did not complete", 10000, 100)
vim.wait(300)

-- The marker landed inside the answer's block and carries a real reading.
local reading, p = reading_line(buf)
assert(reading, "no turn_reading marker in the transcript")
local assistant = assistant_heading(buf)
assert(reading.assistant == assistant, "reading not attached to the answer: " .. vim.inspect(reading))
assert(reading.model == "gpt-4o", "reading model: " .. vim.inspect(reading))
assert(reading.context_window == 128000, "reading window: " .. vim.inspect(reading))
assert(reading.context_prompt > 0, "reading prompt: " .. vim.inspect(reading))
assert(reading.cost > 0, "reading cost: " .. vim.inspect(reading))

-- The heading badges the fill; the fold summary carries fill, model and cost.
local sign = badge.sign(buf, assistant, vim.api.nvim_buf_line_count(buf))
local pct = math.min(math.floor(reading.context_prompt / reading.context_window * 100 + 0.5), 100)
assert(sign and sign.text == tostring(math.min(pct, 99)), "fill badge: " .. vim.inspect(sign) .. " pct=" .. pct)
local summary = flat_fold(assistant, reading.line)
assert(summary:find("%d+%%"), "fold summary has no fill: " .. summary)
assert(summary:find("gpt%-4o"), "fold summary has no model: " .. summary)
assert(summary:find("%$%d"), "fold summary has no cost: " .. summary)

-- Display-only: the request never carries the marker back to the provider.
local messages = document.messages(buf)
assert(messages and #messages > 0, "no request messages")
for _, m in ipairs(messages) do
  local body = vim.json.encode(m)
  assert(not body:find("turn_reading", 1, true), "marker reached the request: " .. body)
end
assert(#p.events > 0, "parse lost the events")

-- Durable: the reading is part of the transcript file, so a reopened session
-- still shows the same answer's fill without a new turn.
local path = vim.b[buf].yap_path
vim.cmd("bwipeout!")
local reopened = yap.open(path)
local kept = reading_line(reopened)
assert(kept and kept.context_window == reading.context_window, "reopen lost the reading: " .. vim.inspect(kept))
local reopen_sign = badge.sign(reopened, assistant_heading(reopened), vim.api.nvim_buf_line_count(reopened))
assert(reopen_sign and reopen_sign.text == sign.text, "reopen lost the badge: " .. vim.inspect(reopen_sign))

print("OK turn_reading")
