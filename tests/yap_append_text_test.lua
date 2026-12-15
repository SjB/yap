local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local document = require("harness.model.document")

-- String-valued buffer writes must preserve empty chunks, trailing newlines,
-- and partial UTF-8 bytes exactly as the former split-and-write path did.
for _, text in ipairs({ "", "x", "x\n", "x\n\n", "\n", "é\ntext", "\xc3", "\xa9" }) do
  local actual = vim.api.nvim_create_buf(false, true)
  local expected = vim.api.nvim_create_buf(false, true)
  for _, buf in ipairs({ actual, expected }) do
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, { "head", "tail" })
  end
  document.append_text(actual, text)
  vim.api.nvim_buf_set_text(expected, 1, 4, 1, 4, vim.split(text, "\n", { plain = true }))
  assert(
    vim.deep_equal(vim.api.nvim_buf_get_lines(actual, 0, -1, false), vim.api.nvim_buf_get_lines(expected, 0, -1, false)),
    "streaming append changed bytes for " .. vim.inspect(text)
  )
  vim.api.nvim_buf_delete(actual, { force = true })
  vim.api.nvim_buf_delete(expected, { force = true })
end

print("OK streaming string writes")
