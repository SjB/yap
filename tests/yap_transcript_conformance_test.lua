local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local structure = require("harness.model.structure")
local cases = vim.json.decode(table.concat(vim.fn.readfile(th.ROOT .. "/tests/transcript_cases.json"), "\n"))
local buf = vim.api.nvim_create_buf(false, true)
local function norm(p)
  local out = { headings = {}, regions = {}, frontmatter = p.frontmatter or 0 }
  for _, h in ipairs(p.headings) do
    out.headings[#out.headings + 1] = { role = h.role, line = h.line }
  end
  for _, r in ipairs(p.regions) do
    out.regions[#out.regions + 1] = {
      kind = r.kind,
      start = r.start,
      finish = r.finish,
      header_finish = r.header_finish,
      metadata_start = r.metadata_start,
      ui_start = r.ui_start,
      ui_finish = r.ui_finish,
      unclosed = r.unclosed,
    }
  end
  return out
end
for _, c in ipairs(cases) do
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(c.text, "\n", { plain = true }))
  local got = norm(structure.parse(buf))
  for _, key in ipairs({ "headings", "regions", "frontmatter" }) do
    assert(vim.deep_equal(got[key], c[key]), c.name .. " differs at " .. key .. ": " .. vim.inspect(got[key]))
  end
  if c.prose then
    local text = "# @assistant\n"
    vim.api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(text, "\n", { plain = true }))
    structure.clear(buf)
    structure.parse(buf)
    local body = c.text:sub(#text + 1)
    for i = 1, #body do
      text = text .. body:sub(i, i)
      local first = vim.api.nvim_buf_line_count(buf) - 1
      local lines = vim.split(text, "\n", { plain = true })
      vim.api.nvim_buf_set_lines(buf, first, -1, false, vim.list_slice(lines, first + 1))
      structure.mark_changed(buf, first)
      local streamed = norm(structure.extend(buf))
      local cold = norm(structure.scan_lines(lines))
      assert(vim.deep_equal(streamed, cold), c.name .. " incremental parse differs at byte " .. i)
      assert(vim.deep_equal(streamed.headings, c.headings), c.name .. " gained a heading at byte " .. i)
      assert(#streamed.regions == 0, c.name .. " gained a region at byte " .. i)
    end
  end
end
vim.api.nvim_buf_delete(buf, { force = true })
print("OK transcript conformance")
