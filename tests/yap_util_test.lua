-- The shared cross-module helpers: blank-line trimming (the body readers all
-- trim the same way), the trailing-blank count the append paths separate
-- chunks with, the age ladder, and the one frontmatter block scan.
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local util = require("harness.util")
local frontmatter = require("harness.model.frontmatter")

-- 1. trim_blank trims whitespace-only lines at both ends, in place.
do
  local lines = { "", "  ", "a", "", "b", "\t", "" }
  local kept, first, last = util.trim_blank(lines)
  assert(kept == lines, "trim_blank must trim in place")
  assert(vim.deep_equal(lines, { "a", "", "b" }), vim.inspect(lines))
  assert(first == 3 and last == 5, ("kept range %s..%s"):format(first, last))
end

-- 2. A list of nothing but blanks empties, and reports an empty range.
do
  local lines = { "", "   " }
  local kept, first, last = util.trim_blank(lines)
  assert(#kept == 0, vim.inspect(kept))
  assert(first == 0 and last == 0, ("kept range %s..%s"):format(first, last))
  assert(#util.trim_blank({}) == 0, "the empty list stays empty")
end

-- 3. A body without surrounding blanks is left untouched.
do
  local lines = { "a", "", "b" }
  assert(vim.deep_equal((util.trim_blank(lines)), { "a", "", "b" }), vim.inspect(lines))
end

-- 4. ends_blank counts strictly empty trailing lines: a line of spaces is
-- content there, unlike in trim_blank.
do
  assert(util.ends_blank({}) == 0, "empty list")
  assert(util.ends_blank({ "a" }) == 0, "no blank tail")
  assert(util.ends_blank({ "a", "" }) == 1, "one blank tail")
  assert(util.ends_blank({ "", "", "" }) == 3, "all blank")
  assert(util.ends_blank({ "a", "", "  " }) == 0, "whitespace is not empty")
end

-- 5. since(): the s/m/h+d/d ladder the guard log and the picker share.
do
  assert(util.since(0) == "0s", util.since(0))
  assert(util.since(59) == "59s", util.since(59))
  assert(util.since(60) == "1m", util.since(60))
  assert(util.since(3599) == "59m", util.since(3599))
  assert(util.since(3600) == "1h0m", util.since(3600))
  assert(util.since(3600 + 5 * 60) == "1h5m", util.since(3900))
  assert(util.since(86400) == "1d", util.since(86400))
  -- The cache-age form :checkhealth uses: rounded thresholds, whole units.
  assert(util.since(89, { compact = true }) == "89s", util.since(89, { compact = true }))
  assert(util.since(90, { compact = true }) == "1m", util.since(90, { compact = true }))
  assert(util.since(5399, { compact = true }) == "89m", util.since(5399, { compact = true }))
  assert(util.since(5400, { compact = true }) == "1h", util.since(5400, { compact = true }))
  assert(util.since(172800, { compact = true }) == "2d", util.since(172800, { compact = true }))
  assert(util.since(-5, { compact = true }) == "0s", util.since(-5, { compact = true }))
end

-- 6. block_end/is_fence/split agree on where the block ends, for a list and
-- for a buffer.
do
  local lines = { "---", "model: m", "provider: p", "---", "", "body" }
  assert(frontmatter.block_end(lines) == 4, "closing fence")
  local block, body_start = frontmatter.split(lines)
  assert(vim.deep_equal(block, { "---", "model: m", "provider: p", "---" }), vim.inspect(block))
  assert(body_start == 5, "body starts after the fence")

  local buf = vim.api.nvim_create_buf(false, true)
  vim.api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  assert(frontmatter.block_end(buf) == 4, "buffer closing fence")
  assert(frontmatter.end_line(buf) == 4, "end_line is the 0-based exclusive end")
  vim.api.nvim_buf_delete(buf, { force = true })
end

-- 7. No block: nil and a body that starts at line 1, so a caller keeps every
-- line. An unterminated block is the same nil, which is why is_yap_shaped
-- asks is_fence separately.
do
  local block, body_start = frontmatter.split({ "# @user", "", "hi" })
  assert(block == nil and body_start == 1, "no frontmatter")
  assert(frontmatter.block_end({ "---", "model: m" }) == nil, "unterminated")
  assert(frontmatter.is_fence("---") and frontmatter.is_fence("---  "), "fence with trailing blanks")
  assert(not frontmatter.is_fence("----") and not frontmatter.is_fence(nil), "not a fence")
end

print("OK util")
