-- The symbol picker previews where a symbol sits in the session: its own lines
-- plus a margin of context, verbatim, headed by the line range. The items the
-- picker holds are unchanged; no marker column, gutter or dimming is drawn.
local ROOT = vim.env.YAP_ROOT or vim.fn.getcwd()
vim.opt.rtp:prepend(ROOT)
local yap = require("harness")
yap.setup({ bin = ROOT .. "/yap", model_groups = { agent = "mock/m1", flash = "" } })
local lsp = require("harness.client.lsp")

local buf = yap.new({ provider = "mock", model = "m1" })
local lines = {
  "---", -- 1
  "provider: mock", -- 2
  "model: m1", -- 3
  "---", -- 4
  "", -- 5
  "# @system", -- 6
  "", -- 7
  "be terse", -- 8
  "", -- 9
  "# @user", -- 10
  "", -- 11
  "first question", -- 12
  "", -- 13
  "# @assistant", -- 14
  "", -- 15
  "first answer line", -- 16
  "", -- 17
  '<!-- yap:tool {"id":"t1","name":"bash","arguments":{}} -->', -- 18
  "tool output line", -- 19
  "<!-- /yap:tool -->", -- 20
  "", -- 21
  "more answer prose", -- 22
  "", -- 23
  "# @user", -- 24
  "", -- 25
  "second question", -- 26
  "", -- 27
  "# @assistant", -- 28
  "", -- 29
  "<!-- yap:thinking", -- 30
  "hidden thought", -- 31
  "-->", -- 32
  "", -- 33
  "final answer prose", -- 34
}
vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
local count = #lines

-- The outline is stubbed: the preview reads the server's range, not the name.
lsp.symbols = function()
  return {
    { name = "assistant: final answer prose", line = 28, finish = 34 },
    { name = "user: second question", line = 24, finish = 27 },
    { name = "assistant: first answer line", line = 14, finish = 23 },
    { name = "user: first question", line = 10, finish = 13 },
    { name = "system: be terse", line = 6, finish = 9 },
    { name = "frontmatter", line = 1, finish = 4 },
    { name = "provider", line = 2, finish = 2 },
    { name = "model", line = 3, finish = 3 },
  }
end

local captured
local orig_select = vim.ui.select
vim.ui.select = function(items, opts)
  captured = { items = items, opts = opts }
end
yap.symbols(buf)
vim.ui.select = orig_select

-- The picker's items are exactly what they were: name, line and the range the
-- preview reads, nothing else.
assert(#captured.items == 8, "item count changed: " .. #captured.items)
assert(captured.items[1].name == "assistant: final answer prose", "first item is not the newest message")
assert(captured.items[1].line == 28, "item line wrong: " .. tostring(captured.items[1].line))
assert(captured.opts.prompt == "yap symbols", "prompt changed")

assert(type(captured.opts.preview_item) == "function", "symbols picker must offer a preview_item")

local function preview(item)
  local data = captured.opts.preview_item(item)
  assert(vim.tbl_count(data) == 2 and data.buf and data.pos, "preview must return { buf, pos }")
  assert(vim.api.nvim_buf_is_valid(data.buf), "preview returned an invalid buffer")
  assert(vim.bo[data.buf].filetype == "markdown", "preview buffer must be markdown")
  local out = vim.api.nvim_buf_get_lines(data.buf, 0, -1, false)
  return { header = out[1], lines = vim.list_slice(out, 2) }
end

local function item_at(line)
  for _, item in ipairs(captured.items) do
    if item.line == line then
      return item
    end
  end
end

-- The excerpt is the session's own lines: four above the symbol, four below,
-- with its own lines in between, unaltered.
local answer = preview(item_at(14))
assert(answer.header == ("lines 10-%d of %d"):format(27, count), "header wrong: " .. answer.header)
assert(
  vim.deep_equal(answer.lines, vim.list_slice(lines, 10, 27)),
  "excerpt is not the session's lines verbatim: " .. vim.inspect(answer.lines)
)
assert(answer.lines[1] == "# @user", "excerpt must start four lines above the symbol: " .. answer.lines[1])
assert(
  answer.lines[#answer.lines] == "",
  "excerpt must run four lines past the symbol: " .. vim.inspect(answer.lines[#answer.lines])
)
for _, raw in ipairs({ '<!-- yap:tool {"id":"t1","name":"bash","arguments":{}} -->', "tool output line" }) do
  assert(vim.tbl_contains(answer.lines, raw), "excerpt must hold the buffer's own line: " .. raw)
end

-- A single-line symbol (a frontmatter key) still gets its context.
local key = preview(item_at(2))
assert(key.header == ("lines 1-6 of %d"):format(count), "frontmatter key header wrong: " .. key.header)
assert(vim.deep_equal(key.lines, vim.list_slice(lines, 1, 6)), "frontmatter key excerpt wrong")

-- The window clamps at both ends of the buffer instead of erroring.
local head = captured.opts.preview_item({ line = 1, finish = 1 })
local head_lines = vim.api.nvim_buf_get_lines(head.buf, 0, -1, false)
assert(head_lines[1] == ("lines 1-5 of %d"):format(count), "head header wrong: " .. head_lines[1])
assert(head_lines[2] == lines[1], "head excerpt must start at line 1")
local tail = captured.opts.preview_item({ line = count, finish = count })
local tail_out = vim.api.nvim_buf_get_lines(tail.buf, 0, -1, false)
assert(tail_out[1] == ("lines %d-%d of %d"):format(count - 4, count, count), "tail header wrong: " .. tail_out[1])
assert(tail_out[#tail_out] == lines[count], "tail excerpt must end at the last line")

-- The session buffer is never the preview: each item gets its own throwaway
-- buffer, which the picker wipes when the pane moves on.
local first_preview = captured.opts.preview_item(item_at(14))
local second_preview = captured.opts.preview_item(item_at(14))
assert(first_preview.buf ~= buf, "preview handed out the session buffer")
assert(first_preview.buf ~= second_preview.buf, "preview reused a buffer across items")
assert(vim.bo[first_preview.buf].bufhidden == "wipe", "preview buffer must be wiped when the pane moves on")
assert(vim.api.nvim_buf_line_count(buf) == count, "preview modified the session buffer")

print("OK symbol preview")
