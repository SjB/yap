-- The message overview picker walks the local structural parse (not the LSP):
-- one row per `# @role` message, newest first, jumping to the message's first
-- content line — for an assistant reply that is the answer after the tool
-- calls and thinking, not the heading. The preview anchors on that same line,
-- verbatim, headed by the line range. Nothing is drawn around the excerpt.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = th.MOCK })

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
  "", -- 35
  "# @assistant", -- 36
  "", -- 37
  '<!-- yap:tool {"id":"t2","name":"bash","arguments":{}} -->', -- 38
  "boom output", -- 39
  "<!-- /yap:tool -->", -- 40
  "", -- 41
  "<!-- yap:error", -- 42
  "command failed: boom", -- 43
  "-->", -- 44
}
vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
local count = #lines

local captured
local orig_select = vim.ui.select
vim.ui.select = function(items, opts)
  captured = { items = items, opts = opts }
end
yap.symbols(buf)
vim.ui.select = orig_select

assert(captured ~= nil, "symbols() did not open a picker")
assert(#captured.items == 6, "item count changed: " .. #captured.items)
assert(captured.opts.prompt == "yap messages", "prompt changed")
assert(captured.opts.format_item(captured.items[1]) == captured.items[1].name, "picker row must be the name, not the raw item table")

local function item_at(line)
  for _, item in ipairs(captured.items) do
    if item.line == line then
      return item
    end
  end
end

-- Newest first, one row per message, role-prefixed, and each row jumps to the
-- message's prose — not to the heading or the tool/thinking machinery above an
-- assistant answer.
assert(captured.items[1].name == "assistant: command failed: boom", "first item is not the newest message")
assert(captured.items[1].line == 43, "errored turn must jump to its error body")
assert(captured.items[2].name == "assistant: final answer prose" and captured.items[2].line == 34, "answer after thinking")
assert(captured.items[3].name == "user: second question" and captured.items[3].line == 26, "user message")
assert(captured.items[4].name == "assistant: first answer line" and captured.items[4].line == 16, "answer after a tool call")
assert(captured.items[5].name == "user: first question" and captured.items[5].line == 12, "user message")
assert(captured.items[6].name == "system: be terse" and captured.items[6].line == 8, "system message")

assert(type(captured.opts.preview_item) == "function", "picker must offer a preview_item")

local function preview(item)
  local data = captured.opts.preview_item(item)
  assert(vim.tbl_count(data) == 2 and data.buf and data.pos, "preview must return { buf, pos }")
  assert(vim.api.nvim_buf_is_valid(data.buf), "preview returned an invalid buffer")
  assert(vim.bo[data.buf].filetype == "markdown", "preview buffer must be markdown")
  local out = vim.api.nvim_buf_get_lines(data.buf, 0, -1, false)
  return { header = out[1], lines = vim.list_slice(out, 2) }
end

local function same(excerpt, first, last)
  return vim.deep_equal(excerpt.lines, vim.list_slice(lines, first, last))
end

-- The answer sits below the message heading: the excerpt anchors at the answer,
-- four lines above it, not at the heading the row jumps from.
local answer = preview(item_at(16))
assert(answer.header == ("lines 12-20 of %d"):format(count), "header wrong: " .. answer.header)
assert(same(answer, 12, 20), "excerpt is not the session's lines verbatim: " .. vim.inspect(answer.lines))
assert(answer.lines[5] == "first answer line", "answer must be in view: " .. vim.inspect(answer.lines))
assert(answer.lines[1] ~= "# @assistant", "preview must not lead with the heading")

-- An answer after a thinking region anchors on the answer, not the fold
-- machinery above it.
local final = preview(item_at(34))
assert(final.header == ("lines 30-38 of %d"):format(count), "thinking header wrong: " .. final.header)
assert(same(final, 30, 38), "thinking excerpt wrong: " .. vim.inspect(final.lines))
assert(final.lines[5] == "final answer prose", "answer must be in view: " .. vim.inspect(final.lines))

-- A turn that only ran tools and failed names itself by its error, so the
-- error body anchors the excerpt.
local failed = preview(item_at(43))
assert(same(failed, 39, 44), "error excerpt wrong: " .. vim.inspect(failed.lines))
assert(failed.lines[5] == "command failed: boom", "error text must be in view: " .. vim.inspect(failed.lines))

-- A plain user message previews from its first content line.
local question = preview(item_at(12))
assert(same(question, 8, 16), "user excerpt wrong: " .. vim.inspect(question.lines))

-- The window clamps at both ends of the buffer instead of erroring.
local head = preview({ line = 1 })
assert(head.header == ("lines 1-5 of %d"):format(count), "head header wrong: " .. head.header)
assert(head.lines[1] == lines[1], "head excerpt must start at line 1")
local tail = preview({ line = count })
assert(tail.header == ("lines %d-%d of %d"):format(count - 4, count, count), "tail header wrong: " .. tail.header)
assert(tail.lines[#tail.lines] == lines[count], "tail excerpt must end at the last line")

-- The session buffer is never the preview: each item gets its own throwaway
-- buffer, which the picker wipes when the pane moves on.
local first_preview = captured.opts.preview_item(item_at(16))
local second_preview = captured.opts.preview_item(item_at(16))
assert(first_preview.buf ~= buf, "preview handed out the session buffer")
assert(first_preview.buf ~= second_preview.buf, "preview reused a buffer across items")
assert(vim.bo[first_preview.buf].bufhidden == "wipe", "preview buffer must be wiped when the pane moves on")
assert(vim.api.nvim_buf_line_count(buf) == count, "preview modified the session buffer")

print("OK message overview")
