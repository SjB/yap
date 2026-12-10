-- yap-test: mock_fast
local th = dofile((vim.env.YAP_ROOT or vim.fn.getcwd()) .. "/tests/helpers.lua")
local yap = th.boot({ model_groups = { agent = "mock/gpt-4o", flash = "" } })
local src = vim.fn.tempname() .. ".md"
local data_dir = vim.fn.tempname()
vim.fn.mkdir(data_dir, "p")
vim.fn.writefile({
  "---",
  "provider: mock",
  "model: gpt-4o",
  "data_dir: " .. data_dir,
  "---",
  "# @system",
  "",
  "You are helpful.",
  "",
  "# @user",
  "",
  "Question one.",
  "",
  "# @assistant",
  "",
  "Answer one.",
  "",
  "# @user",
  "",
}, src)
local buf = yap.open(src)
local fold = require("harness.ui.fold")
fold.set_view_level(1) -- fold all agent output for this test
local function heading(role, n)
  n = n or 1
  for i, l in ipairs(vim.api.nvim_buf_get_lines(buf, 0, -1, false)) do
    if l == "# @" .. role then
      n = n - 1
      if n == 0 then
        return i
      end
    end
  end
end
local user1, asst1 = heading("user", 1), heading("assistant", 1)
-- user setup: open an assistant fold that defaults to folded, type a prompt
vim.cmd(asst1 .. "foldopen")
assert(vim.fn.foldclosed(asst1) == -1, "precondition: assistant fold not opened")
local last_user = heading("user", 2)
vim.api.nvim_buf_set_lines(buf, last_user, last_user + 1, false, { "follow up question" })
local n_before = vim.api.nvim_buf_line_count(buf)
local pre = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
yap.send()
th.wait_until(function()
  local l = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
  if l[#l - 1] ~= "# @user" then
    return false
  end
  -- The turn reading marker sits between the answer and the next heading.
  local i = #l - 2
  while i > 0 and (l[i] == "" or l[i]:match("^<!%-%- yap:event")) do
    i = i - 1
  end
  return (l[i] or ""):match("slow answer") ~= nil
end, "turn did not complete cleanly", 8000, 100)
vim.wait(300)
-- 1. a send preserves manual fold state: the user's open of asst1 is kept
-- (a send no longer snaps folds back to the view); the new assistant stays
-- folded in view 1.
assert(vim.fn.foldclosed(asst1) == -1, "send discarded the user's open: " .. vim.fn.foldclosed(asst1))
local live = heading("assistant", 2) -- the reply that just streamed in
assert(vim.fn.foldclosed(live) == live, "new assistant not folded in view 1")
-- 2. every pre-send body line is byte-identical (sends only append there).
local frontmatter = require("harness.model.frontmatter")
local pre_body = frontmatter.block_end(pre) + 1
local post_all = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
local post_body = frontmatter.block_end(post_all) + 1
for i = pre_body, n_before do
  local actual = post_all[post_body + i - pre_body]
  assert(actual == pre[i], ("body line %d changed: %q -> %q"):format(i, pre[i], actual))
end
-- 3. spacing invariants without any normalize pass
local lines = vim.api.nvim_buf_get_lines(buf, 0, -1, false)
local joined = table.concat(lines, "\n")
assert(not joined:match("\n\n\n"), "triple newline: " .. joined:sub(-80))
assert(
  joined:match("arrives in parts%.\n\n<!%-%- yap:event [^\n]-%-%->\n\n# @user\n$"),
  "bad turn ending: " .. joined:sub(-120)
)
-- 4. the body starts at the first heading; usage lives in buffer state.
assert(lines[post_body] == "# @system", "body should start with a heading: " .. lines[post_body])
assert(not joined:match("yap:usage"), "usage marker left behind")
local u = vim.b[buf].yap_usage
assert(u and u.prompt == 1500 and u.completion == 42, "usage: " .. vim.inspect(u))
assert(math.abs(u.cost - 0.00417) < 1e-9, "cost: " .. tostring(u.cost))
print("OK static")
