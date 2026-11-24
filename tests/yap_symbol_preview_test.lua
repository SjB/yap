-- The symbol picker previews where a symbol sits in the session: the session's
-- own lines around the text the symbol is named after, verbatim, headed by the
-- line range. An assistant answer follows the tool calls that produced it, so
-- the excerpt anchors on that prose instead of on the `# @assistant` heading.
-- The items the picker holds are unchanged; nothing is drawn around the lines.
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

-- The outline is stubbed: the preview reads the server's range, not the name.
lsp.symbols = function()
  return {
    { name = "assistant: command failed: boom", line = 36, finish = 44 },
    { name = "assistant: final answer prose", line = 28, finish = 34 },
    { name = "user: second question", line = 24, finish = 27 },
    { name = "assistant: first answer line", line = 14, finish = 23 },
    { name = "user: first question", line = 10, finish = 13 },
    { name = "system: be terse", line = 6, finish = 9 },
    { name = "frontmatter", line = 1, finish = 4 },
    { name = "provider", line = 2, finish = 2 },
    { name = "model", line = 3, finish = 3 },
    { name = "scout · scan the tree", line = 38, finish = 40 },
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
assert(#captured.items == 10, "item count changed: " .. #captured.items)
assert(captured.items[1].name == "assistant: command failed: boom", "first item is not the newest message")
assert(captured.items[1].line == 36, "item line wrong: " .. tostring(captured.items[1].line))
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

local function same(excerpt, first, last)
  return vim.deep_equal(excerpt.lines, vim.list_slice(lines, first, last))
end

-- The answer sits below the message heading: the excerpt starts at the answer,
-- four lines above it, not at the heading the range starts on.
local answer = preview(item_at(14))
assert(answer.header == ("lines 12-20 of %d"):format(count), "header wrong: " .. answer.header)
assert(same(answer, 12, 20), "excerpt is not the session's lines verbatim: " .. vim.inspect(answer.lines))
assert(answer.lines[5] == "first answer line", "answer must be in view: " .. vim.inspect(answer.lines))
assert(answer.lines[1] ~= "# @assistant", "preview must not lead with the heading")

-- An answer after a thinking region anchors on the answer, so the pane opens
-- on the reply instead of on the fold machinery above it.
local final = preview(item_at(28))
assert(final.header == ("lines 30-38 of %d"):format(count), "thinking header wrong: " .. final.header)
assert(same(final, 30, 38), "thinking excerpt wrong: " .. vim.inspect(final.lines))
assert(final.lines[5] == "final answer prose", "answer must be in view: " .. vim.inspect(final.lines))

-- A turn that only ran tools and failed names itself by its error, so the
-- error body anchors the excerpt.
local failed = preview(item_at(36))
assert(same(failed, 39, 44), "error excerpt wrong: " .. vim.inspect(failed.lines))
assert(failed.lines[5] == "command failed: boom", "error text must be in view: " .. vim.inspect(failed.lines))

-- A symbol that starts inside a machine region (a subagent call) anchors on
-- its own line, not on the prose after the region.
local sub = preview(item_at(38))
assert(same(sub, 34, 42), "subagent excerpt wrong: " .. vim.inspect(sub.lines))
assert(sub.lines[5] ~= nil and sub.lines[5]:find("yap:tool", 1, true), "subagent call must be in view")

-- A plain message previews from its heading's prose, and a single-line symbol
-- keeps its context.
local question = preview(item_at(10))
assert(same(question, 8, 16), "user excerpt wrong: " .. vim.inspect(question.lines))
local key = preview(item_at(2))
assert(key.header == ("lines 1-6 of %d"):format(count), "frontmatter key header wrong: " .. key.header)
assert(same(key, 1, 6), "frontmatter key excerpt wrong")

-- The window clamps at both ends of the buffer instead of erroring.
local head = preview({ line = 1, finish = 1 })
assert(head.header == ("lines 1-5 of %d"):format(count), "head header wrong: " .. head.header)
assert(head.lines[1] == lines[1], "head excerpt must start at line 1")
local tail = preview({ line = count, finish = count })
assert(tail.header == ("lines %d-%d of %d"):format(count - 4, count, count), "tail header wrong: " .. tail.header)
assert(tail.lines[#tail.lines] == lines[count], "tail excerpt must end at the last line")

-- The session buffer is never the preview: each item gets its own throwaway
-- buffer, which the picker wipes when the pane moves on.
local first_preview = captured.opts.preview_item(item_at(14))
local second_preview = captured.opts.preview_item(item_at(14))
assert(first_preview.buf ~= buf, "preview handed out the session buffer")
assert(first_preview.buf ~= second_preview.buf, "preview reused a buffer across items")
assert(vim.bo[first_preview.buf].bufhidden == "wipe", "preview buffer must be wiped when the pane moves on")
assert(vim.api.nvim_buf_line_count(buf) == count, "preview modified the session buffer")

print("OK symbol preview")
