-- The symbol picker previews the transcript itself: the preview item is the
-- session buffer, positioned at the symbol's first line. Handing the picker a
-- copy or an excerpt would lose the folds, badges and context the pane is
-- there to show, and a picker with no preview hook of its own (mini.pick's
-- default) would dump the internal item table instead.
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
  "# @assistant",
  "",
  '<!-- yap:tool {"id":"t2","name":"bash","arguments":{}} -->',
  "boom",
  "<!-- /yap:tool -->",
})

-- The LSP outline is stubbed so the test does not need the server process.
lsp.symbols = function()
  return {
    { name = "assistant: boom", line = 13 },
    { name = "assistant: first answer line", line = 5 },
    { name = "user: first question", line = 1 },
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
assert(#captured.items == 3, "symbol count changed: " .. vim.inspect(captured.items))

local buffers_before = #vim.api.nvim_list_bufs()
for _, item in ipairs(captured.items) do
  local data = assert(captured.opts.preview_item(item), "preview_item returned nothing")
  assert(data.buf == buf, "preview must hand the picker the session buffer, not a copy")
  assert(data.pos[1] == item.line, ("preview must point at the symbol's line: %d ~= %d"):format(data.pos[1], item.line))
  assert(data.pos[2] == 0, "preview must start at the first column")
end
assert(#vim.api.nvim_list_bufs() == buffers_before, "previewing created a scratch buffer")
assert(
  vim.api.nvim_buf_get_lines(buf, captured.items[1].line - 1, -1, false)[1] == "# @assistant",
  "preview line does not land on the message heading"
)

print("OK symbol preview")
