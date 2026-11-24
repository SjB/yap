-- The symbol picker previews the message a symbol points at: its prose, in a
-- markdown buffer, with machine regions (tool calls, thinking) left out. A
-- picker with no preview hook of its own (mini.pick's default) would otherwise
-- dump the internal item table into the preview pane.
local ROOT = vim.env.YAP_ROOT or vim.fn.getcwd()
vim.opt.rtp:prepend(ROOT)
local yap = require("harness")
yap.setup({ bin = ROOT .. "/yap", model_groups = { agent = "mock/m1", flash = "" } })
local lsp = require("harness.client.lsp")

local buf = yap.new({ provider = "mock", model = "m1" })
vim.api.nvim_buf_set_lines(buf, 0, -1, false, {
  "# @user",
  "",
  "first question",
  "",
  "# @assistant",
  "",
  "first answer line",
  "",
  '<!-- yap:tool {"id":"t1","name":"bash","arguments":{}} -->',
  "tool output line",
  "<!-- /yap:tool -->",
  "",
  "more answer prose",
  "",
  "<!-- yap:thinking",
  "hidden thought",
  "-->",
  "",
  "# @user",
  "",
  "second question",
  "",
  "# @assistant",
  "",
  '<!-- yap:tool {"id":"t2","name":"bash","arguments":{}} -->',
  "boom",
  "<!-- /yap:tool -->",
})

-- The LSP outline is stubbed: the preview reads the server's range, not the
-- symbol name.
lsp.symbols = function()
  return {
    { name = "assistant: boom", line = 23, finish = 27 },
    { name = "user: second question", line = 19, finish = 22 },
    { name = "assistant: first answer line", line = 5, finish = 18 },
    { name = "user: first question", line = 1, finish = 4 },
  }
end

local captured
local orig_select = vim.ui.select
vim.ui.select = function(items, opts)
  captured = { items = items, opts = opts }
end
yap.symbols(buf)
vim.ui.select = orig_select

assert(type(captured.opts.preview_item) == "function", "symbols picker must offer a preview_item")

local function preview(item)
  local data = captured.opts.preview_item(item)
  assert(data.buf and vim.api.nvim_buf_is_valid(data.buf), "preview must return a buffer")
  assert(vim.bo[data.buf].filetype == "markdown", "preview buffer must be markdown")
  return table.concat(vim.api.nvim_buf_get_lines(data.buf, 0, -1, false), "\n")
end

local function item_at(line)
  for _, item in ipairs(captured.items) do
    if item.line == line then
      return item
    end
  end
end

-- Prose survives; tool output, thinking and yap markers do not.
local answer = preview(item_at(5))
assert(answer:find("first answer line", 1, true), "preview lost the answer: " .. answer)
assert(answer:find("more answer prose", 1, true), "preview lost later prose: " .. answer)
assert(answer:find("# @assistant", 1, true), "preview lost the heading: " .. answer)
for _, hidden in ipairs({ "tool output line", "hidden thought", "yap:tool", "yap:thinking" }) do
  assert(not answer:find(hidden, 1, true), "preview leaked machine region: " .. hidden)
end

-- A plain message previews as written.
local question = preview(item_at(19))
assert(question == "# @user\n\nsecond question\n", "user preview wrong: " .. vim.inspect(question))

-- A message with no prose at all falls back to its raw range instead of an
-- empty preview.
local failed = preview(item_at(23))
assert(failed:find("# @assistant", 1, true) and failed:find("boom", 1, true), "empty preview: " .. failed)

print("OK symbol preview")
